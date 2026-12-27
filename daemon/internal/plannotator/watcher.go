package plannotator

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultActivePollInterval    = 1 * time.Second
	defaultIdlePollInterval      = 5 * time.Second
	defaultDiscoverTimeout       = 3 * time.Second
	defaultBridgeProbeTimeout    = 3 * time.Second
	defaultBridgeDisconnectGrace = 10 * time.Second
	maxDiscoverOutputBytes       = 4 * 1024 * 1024 // 4MB 上限防止异常输出导致 OOM
	maxProbeResponseBytes        = 4 * 1024 * 1024
	watcherEventBufferSize       = 64

	// PlannotatorServerHeader 为 Plannotator 内置服务端在每个响应上设置的专属特征头。
	PlannotatorServerHeader = "X-Plannotator-Server"

	reviewSourceCLI    = "cli"
	reviewSourceBridge = "bridge"
)

var (
	safeReviewIDPattern    = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	localhostSubdomainExpr = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.localhost$`)
)

// DiscoverFunc 枚举本机活跃的 Plannotator 会话列表（默认调用 `<binary> sessions --json`）。
type DiscoverFunc func(ctx context.Context) ([]SessionEntry, error)

// BridgeProbeResult 表示注册 Bridge 审阅前对本地 127.0.0.1:/api/plan 探活校验后提取的元信息。
type BridgeProbeResult struct {
	Mode        string
	Title       string
	Target      string
	ProjectName string
}

// BridgeProbeFunc 在将 Bridge 上报的审阅加入白名单前验证本地 127.0.0.1 服务确为 Plannotator 实例。
type BridgeProbeFunc func(ctx context.Context, baseURL string) (BridgeProbeResult, error)

// SessionMatcher 尝试将本机 Plannotator 条目关联到 pipid 托管的活跃会话。
// 返回 nil 表示该审批由外部进程独立触发（如终端原生 pi / Claude Code / OpenCode）。
type SessionMatcher func(entry SessionEntry) *string

// WatcherOptions 配置 Plannotator 生命周期监听器的轮询策略、发现函数、探活函数与回调。
type WatcherOptions struct {
	Binary                string
	ActiveInterval        time.Duration
	IdleInterval          time.Duration
	BridgeDisconnectGrace time.Duration
	Discover              DiscoverFunc
	BridgeProbe           BridgeProbeFunc
	ProbeHTTPClient       *http.Client
	IsBusy                func() bool
	MatchSession          SessionMatcher
	Now                   func() time.Time
	Logger                *slog.Logger
}

// Watcher 维护 CLI 轮询与 Pi Extension Bridge 双源 Plannotator 活跃白名单（并发安全，严格防 SSRF）。
type Watcher struct {
	binary                string
	activeInterval        time.Duration
	idleInterval          time.Duration
	bridgeDisconnectGrace time.Duration
	discover              DiscoverFunc
	bridgeProbe           BridgeProbeFunc
	probeClient           *http.Client
	isBusy                func() bool
	matchSession          SessionMatcher
	now                   func() time.Time
	logger                *slog.Logger

	mu               sync.RWMutex
	cliActive        map[string]ActiveReview
	bridgeActive     map[string]ActiveReview
	active           map[string]ActiveReview
	disconnectTimers map[string]*time.Timer
	closed           bool

	events   chan WatcherEvent
	wakeCh   chan struct{}
	closeCh  chan struct{}
	closeOne sync.Once
}

// NewWatcher 创建 Plannotator 双源生命周期监听器。
func NewWatcher(opts WatcherOptions) *Watcher {
	if opts.ActiveInterval <= 0 {
		opts.ActiveInterval = defaultActivePollInterval
	}
	if opts.IdleInterval <= 0 {
		opts.IdleInterval = defaultIdlePollInterval
	}
	if opts.BridgeDisconnectGrace <= 0 {
		opts.BridgeDisconnectGrace = defaultBridgeDisconnectGrace
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	probeClient := opts.ProbeHTTPClient
	if probeClient == nil {
		probeClient = newLoopbackOnlyHTTPClient(defaultBridgeProbeTimeout)
	} else {
		cloned := *probeClient
		cloned.CheckRedirect = denyRedirectPolicy
		probeClient = &cloned
	}

	w := &Watcher{
		binary:                strings.TrimSpace(opts.Binary),
		activeInterval:        opts.ActiveInterval,
		idleInterval:          opts.IdleInterval,
		bridgeDisconnectGrace: opts.BridgeDisconnectGrace,
		probeClient:           probeClient,
		isBusy:                opts.IsBusy,
		matchSession:          opts.MatchSession,
		now:                   opts.Now,
		logger:                opts.Logger,
		cliActive:             make(map[string]ActiveReview),
		bridgeActive:          make(map[string]ActiveReview),
		active:                make(map[string]ActiveReview),
		disconnectTimers:      make(map[string]*time.Timer),
		events:                make(chan WatcherEvent, watcherEventBufferSize),
		wakeCh:                make(chan struct{}, 1),
		closeCh:               make(chan struct{}),
	}
	if opts.Discover != nil {
		w.discover = opts.Discover
	} else {
		w.discover = w.discoverViaCLI
	}
	if opts.BridgeProbe != nil {
		w.bridgeProbe = opts.BridgeProbe
	} else {
		w.bridgeProbe = w.probeLocalPlannotator
	}
	return w
}

// Events 返回 Plannotator 实例上线/关闭的只读事件通道。
func (w *Watcher) Events() <-chan WatcherEvent {
	return w.events
}

// NotifyBusy 提示监听器当前状态切换为繁忙，立即唤醒以切换到高频（1s）轮询。
func (w *Watcher) NotifyBusy() {
	select {
	case w.wakeCh <- struct{}{}:
	default:
	}
}

// Run 启动 CLI 自适应轮询循环，直到 ctx 取消或调用 Close（仅当存在独立 CLI 时需要运行）。
func (w *Watcher) Run(ctx context.Context) error {
	if err := w.PollOnce(ctx); err != nil && !errors.Is(err, context.Canceled) {
		w.logger.Warn("initial plannotator poll failed", "err", err)
	}

	timer := time.NewTimer(w.currentInterval())
	defer timer.Stop()

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-w.closeCh:
			return nil
		case <-w.wakeCh:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			if err := w.PollOnce(ctx); err != nil && !errors.Is(err, context.Canceled) {
				w.logger.Warn("plannotator poll on wake failed", "err", err)
			}
			timer.Reset(w.currentInterval())
		case <-timer.C:
			if err := w.PollOnce(ctx); err != nil && !errors.Is(err, context.Canceled) {
				w.logger.Warn("plannotator periodic poll failed", "err", err)
			}
			timer.Reset(w.currentInterval())
		}
	}
}

// Close 停止监听器、取消所有待执行的断连清理定时器并关闭内部信号通道（幂等）。
func (w *Watcher) Close() {
	w.closeOne.Do(func() {
		w.mu.Lock()
		w.closed = true
		for ownerID, t := range w.disconnectTimers {
			t.Stop()
			delete(w.disconnectTimers, ownerID)
		}
		w.mu.Unlock()
		close(w.closeCh)
	})
}

// PollOnce 执行单次 CLI 活跃实例发现与双源白名单差量比对（不影响 bridgeActive 条目）。
func (w *Watcher) PollOnce(ctx context.Context) error {
	entries, err := w.discover(ctx)
	if err != nil {
		return err
	}

	nowMs := w.now().UnixMilli()
	seenCLI := make(map[string]ActiveReview, len(entries))

	for _, entry := range entries {
		review, normErr := w.normalizeEntry(entry, nowMs)
		if normErr != nil {
			w.logger.Warn("ignored unsafe or invalid plannotator session entry",
				"pid", entry.PID,
				"port", entry.Port,
				"err", normErr,
			)
			continue
		}
		review.Source = reviewSourceCLI
		seenCLI[review.ReviewID] = review
	}

	w.mu.Lock()
	w.cliActive = seenCLI
	opened, closed := w.reconcileLocked(nowMs)
	w.mu.Unlock()

	w.emitLifecycleEvents(opened, closed, nowMs)
	return nil
}

// RegisterBridgeReview 注册或刷新一条由 Pi Extension 经本机 Bridge 上报的审阅实例。
//
// 安全边界：
//   - 仅接受 plan-review / annotate / annotate-last（静默忽略 code-review）；
//   - 严格校验 reviewId 字符集与回环 URL（兼容 *.localhost 并强制重写为 http://127.0.0.1:<port>）；
//   - 注册前必须通过本地 127.0.0.1:/api/plan 探活校验 Plannotator 服务特征并提取真实标题。
func (w *Watcher) RegisterBridgeReview(ctx context.Context, reg BridgeReviewRegistration) error {
	mappedMode, supported := mapBridgePlannotatorAction(reg.Action)
	if !supported {
		// 如 code-review 走 /api/diff，由 Pipi 原生 Git Diff Review 承接，此处静默忽略。
		return nil
	}

	baseURL, port, err := ValidateLoopbackURL(reg.URL, 0)
	if err != nil {
		return err
	}

	reviewID := strings.TrimSpace(reg.ReviewID)
	if reviewID == "" {
		reviewID, err = DeriveReviewID(SessionEntry{PID: reg.PID, Port: port}, port)
		if err != nil {
			return err
		}
	} else if !safeReviewIDPattern.MatchString(reviewID) {
		return fmt.Errorf("%w: unsafe reviewId %q", ErrInvalidReviewInput, reviewID)
	}

	probeRes, err := w.bridgeProbe(ctx, baseURL)
	if err != nil {
		return err
	}

	nowMs := w.now().UnixMilli()
	openedAt := reg.OpenedAt
	if openedAt <= 0 {
		openedAt = nowMs
	}

	mode := mappedMode
	if norm := normalizeMode(probeRes.Mode); norm != "unknown" {
		mode = norm
	}

	target := strings.TrimSpace(probeRes.Target)
	if target == "" {
		target = strings.TrimSpace(reg.Cwd)
	}

	project := strings.TrimSpace(probeRes.ProjectName)
	if project == "" {
		project = strings.TrimSpace(reg.Project)
	}
	if project == "" && strings.TrimSpace(reg.Cwd) != "" {
		project = filepath.Base(filepath.Clean(strings.TrimSpace(reg.Cwd)))
	}
	if project == "" && target != "" {
		project = filepath.Base(filepath.Dir(target))
	}
	if project == "" || project == "." || project == "/" {
		project = "Standalone"
	}

	title := strings.TrimSpace(probeRes.Title)
	if title == "" {
		title = strings.TrimSpace(reg.Title)
	}
	if title == "" && target != "" {
		title = filepath.Base(target)
	}
	if title == "" {
		title = "Plannotator " + mode
	}

	var sessionID *string
	if reg.SessionID != nil && strings.TrimSpace(*reg.SessionID) != "" {
		v := strings.TrimSpace(*reg.SessionID)
		sessionID = &v
	} else if w.matchSession != nil {
		matched := w.matchSession(SessionEntry{
			ReviewID: reviewID,
			Mode:     mode,
			Target:   target,
			Project:  project,
			URL:      baseURL,
			Port:     port,
			PID:      reg.PID,
		})
		if matched != nil && strings.TrimSpace(*matched) != "" {
			v := strings.TrimSpace(*matched)
			sessionID = &v
		}
	}

	candidate := ActiveReview{
		ReviewID:    reviewID,
		Mode:        mode,
		Title:       title,
		Target:      target,
		ProjectName: project,
		BaseURL:     baseURL,
		Port:        port,
		PID:         reg.PID,
		SessionID:   sessionID,
		OpenedAt:    openedAt,
		Source:      reviewSourceBridge,
		OwnerID:     strings.TrimSpace(reg.OwnerID),
	}

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return nil
	}
	if existing, ok := w.bridgeActive[reviewID]; ok {
		// 幂等重连/补同步：保留原始 OpenedAt 与既有 SessionID（若新上报未提供）。
		if existing.OpenedAt > 0 {
			candidate.OpenedAt = existing.OpenedAt
		}
		if candidate.SessionID == nil && existing.SessionID != nil {
			v := *existing.SessionID
			candidate.SessionID = &v
		}
	}
	w.bridgeActive[reviewID] = candidate
	opened, closed := w.reconcileLocked(nowMs)
	w.mu.Unlock()

	w.emitLifecycleEvents(opened, closed, nowMs)
	return nil
}

// UnregisterBridgeReview 移除由 Pi Extension 主动宣告关闭的审阅实例并广播 closed。
func (w *Watcher) UnregisterBridgeReview(reviewID string) {
	trimmed := strings.TrimSpace(reviewID)
	if trimmed == "" {
		return
	}
	nowMs := w.now().UnixMilli()

	w.mu.Lock()
	if _, ok := w.bridgeActive[trimmed]; !ok {
		w.mu.Unlock()
		return
	}
	delete(w.bridgeActive, trimmed)
	opened, closed := w.reconcileLocked(nowMs)
	w.mu.Unlock()

	w.emitLifecycleEvents(opened, closed, nowMs)
}

// ScheduleOwnerDisconnect 当某条 Bridge WebSocket 断开时启动宽限清理定时器，防止 Pi 崩溃遗留僵尸审阅。
// 若宽限期内客户端重连并补同步，审阅的 OwnerID 会切换为新连接 ID，旧定时器触发时不会误删。
func (w *Watcher) ScheduleOwnerDisconnect(ownerID string, grace time.Duration) {
	trimmed := strings.TrimSpace(ownerID)
	if trimmed == "" {
		return
	}
	if grace <= 0 {
		grace = w.bridgeDisconnectGrace
	}

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	hasOwned := false
	for _, r := range w.bridgeActive {
		if r.OwnerID == trimmed {
			hasOwned = true
			break
		}
	}
	if !hasOwned {
		w.mu.Unlock()
		return
	}
	if existing, ok := w.disconnectTimers[trimmed]; ok {
		existing.Stop()
	}
	w.disconnectTimers[trimmed] = time.AfterFunc(grace, func() {
		w.evictByOwner(trimmed)
	})
	w.mu.Unlock()
}

// EvictReview 在本地 HTTP 适配层检测到端口连接拒绝（ECONNREFUSED）时立即摘除僵尸审阅。
func (w *Watcher) EvictReview(reviewID string) {
	trimmed := strings.TrimSpace(reviewID)
	if trimmed == "" {
		return
	}
	nowMs := w.now().UnixMilli()

	w.mu.Lock()
	_, inBridge := w.bridgeActive[trimmed]
	_, inCLI := w.cliActive[trimmed]
	if !inBridge && !inCLI {
		w.mu.Unlock()
		return
	}
	delete(w.bridgeActive, trimmed)
	delete(w.cliActive, trimmed)
	opened, closed := w.reconcileLocked(nowMs)
	w.mu.Unlock()

	w.emitLifecycleEvents(opened, closed, nowMs)
}

func (w *Watcher) evictByOwner(ownerID string) {
	nowMs := w.now().UnixMilli()

	w.mu.Lock()
	delete(w.disconnectTimers, ownerID)
	if w.closed {
		w.mu.Unlock()
		return
	}
	removed := false
	for id, r := range w.bridgeActive {
		if r.OwnerID == ownerID {
			delete(w.bridgeActive, id)
			removed = true
		}
	}
	if !removed {
		w.mu.Unlock()
		return
	}
	opened, closed := w.reconcileLocked(nowMs)
	w.mu.Unlock()

	w.emitLifecycleEvents(opened, closed, nowMs)
}

func (w *Watcher) reconcileLocked(_ int64) (opened, closed []ActiveReview) {
	merged := make(map[string]ActiveReview, len(w.cliActive)+len(w.bridgeActive))
	for id, r := range w.cliActive {
		merged[id] = r
	}
	// Bridge 来源优先级高于 CLI（持有精确 sessionId 与实时生命周期）。
	for id, r := range w.bridgeActive {
		merged[id] = r
	}

	for id, candidate := range merged {
		existing, exists := w.active[id]
		if !exists {
			w.active[id] = candidate
			opened = append(opened, candidate)
			continue
		}
		// 仅更新可变展示信息与归属，保留已绑定的 OpenedAt（以及已有的 SessionID，除非新条目补全了它）。
		updated := existing
		updated.BaseURL = candidate.BaseURL
		updated.Port = candidate.Port
		updated.Title = candidate.Title
		updated.Mode = candidate.Mode
		updated.Target = candidate.Target
		updated.ProjectName = candidate.ProjectName
		updated.Source = candidate.Source
		updated.OwnerID = candidate.OwnerID
		if updated.SessionID == nil && candidate.SessionID != nil {
			v := *candidate.SessionID
			updated.SessionID = &v
		}
		w.active[id] = updated
	}

	for id, existing := range w.active {
		if _, stillActive := merged[id]; !stillActive {
			delete(w.active, id)
			closed = append(closed, existing)
		}
	}

	sort.Slice(opened, func(i, j int) bool { return opened[i].ReviewID < opened[j].ReviewID })
	sort.Slice(closed, func(i, j int) bool { return closed[i].ReviewID < closed[j].ReviewID })
	return opened, closed
}

func (w *Watcher) emitLifecycleEvents(opened, closed []ActiveReview, nowMs int64) {
	for _, r := range opened {
		w.logger.Info("plannotator review opened",
			"reviewId", r.ReviewID,
			"source", r.Source,
			"mode", r.Mode,
			"project", r.ProjectName,
			"standalone", r.SessionID == nil,
		)
		w.emit(WatcherEvent{
			Kind:   WatcherEventOpened,
			Review: r,
		})
	}
	for _, r := range closed {
		w.logger.Info("plannotator review closed",
			"reviewId", r.ReviewID,
			"source", r.Source,
			"standalone", r.SessionID == nil,
		)
		w.emit(WatcherEvent{
			Kind:     WatcherEventClosed,
			Review:   r,
			ClosedAt: nowMs,
		})
	}
}

func (w *Watcher) probeLocalPlannotator(ctx context.Context, baseURL string) (BridgeProbeResult, error) {
	canonicalURL, _, err := ValidateLoopbackURL(baseURL, 0)
	if err != nil {
		return BridgeProbeResult{}, err
	}

	probeCtx, cancel := context.WithTimeout(ctx, defaultBridgeProbeTimeout)
	defer cancel()

	// #nosec G704 -- canonicalURL 经 ValidateLoopbackURL 强制重写为 http://127.0.0.1:<port>，且 probeClient 锁死 loopback Dial。
	req, err := http.NewRequestWithContext(probeCtx, http.MethodGet, canonicalURL+"/api/plan", nil)
	if err != nil {
		return BridgeProbeResult{}, fmt.Errorf("%w: build probe request: %w", ErrAdapterFailed, err)
	}

	// #nosec G704 -- 本地 127.0.0.1 Plannotator 探活请求，已禁重定向与代理。
	resp, err := w.probeClient.Do(req)
	if err != nil {
		if errors.Is(err, ErrSSRFBlocked) {
			return BridgeProbeResult{}, err
		}
		return BridgeProbeResult{}, fmt.Errorf("%w: probe local plannotator failed: %w", ErrAdapterFailed, err)
	}
	defer func() {
		if closeErr := resp.Body.Close(); closeErr != nil {
			return
		}
	}()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return BridgeProbeResult{}, fmt.Errorf("%w: local plannotator probe returned HTTP %d", ErrAdapterFailed, resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxProbeResponseBytes+1))
	if err != nil {
		return BridgeProbeResult{}, fmt.Errorf("%w: read probe response: %w", ErrAdapterFailed, err)
	}
	if int64(len(raw)) > maxProbeResponseBytes {
		return BridgeProbeResult{}, fmt.Errorf("%w: probe response exceeds %d bytes", ErrAdapterFailed, maxProbeResponseBytes)
	}

	var planResp upstreamPlanResponse
	if err := json.Unmarshal(raw, &planResp); err != nil {
		return BridgeProbeResult{}, fmt.Errorf("%w: decode probe /api/plan response: %w", ErrAdapterFailed, err)
	}

	hasMarker := strings.TrimSpace(resp.Header.Get(PlannotatorServerHeader)) != ""
	hasServerSession := strings.TrimSpace(planResp.ServerSession) != ""
	if !hasMarker && !hasServerSession {
		return BridgeProbeResult{}, fmt.Errorf("%w: local server at %s lacks %s header and serverSession marker", ErrSSRFBlocked, canonicalURL, PlannotatorServerHeader)
	}

	target := strings.TrimSpace(planResp.FilePath)
	if target == "" {
		target = strings.TrimSpace(planResp.PlanPath)
	}
	if target == "" {
		target = strings.TrimSpace(planResp.ProjectRoot)
	}

	project := ""
	if root := strings.TrimSpace(planResp.ProjectRoot); root != "" {
		project = filepath.Base(filepath.Clean(root))
	} else if planResp.RepoInfo != nil && strings.TrimSpace(planResp.RepoInfo.Display) != "" {
		project = strings.TrimSpace(planResp.RepoInfo.Display)
	}

	title := strings.TrimSpace(planResp.Title)
	if title == "" {
		title = extractMarkdownHeading(planResp.Plan)
	}

	return BridgeProbeResult{
		Mode:        normalizeMode(planResp.Mode),
		Title:       title,
		Target:      target,
		ProjectName: project,
	}, nil
}

// Lookup 查询活跃白名单中的审阅记录（若不存在或已关闭则返回 false）。
func (w *Watcher) Lookup(reviewID string) (ActiveReview, bool) {
	w.mu.RLock()
	defer w.mu.RUnlock()
	r, ok := w.active[reviewID]
	if !ok {
		return ActiveReview{}, false
	}
	return cloneActiveReview(r), true
}

// ListActive 按 OpenedAt 升序返回当前所有活跃的审阅实例（含关联会话与独立跨 Agent 审批）。
func (w *Watcher) ListActive() []ActiveReview {
	w.mu.RLock()
	out := make([]ActiveReview, 0, len(w.active))
	for _, r := range w.active {
		out = append(out, cloneActiveReview(r))
	}
	w.mu.RUnlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].OpenedAt != out[j].OpenedAt {
			return out[i].OpenedAt < out[j].OpenedAt
		}
		return out[i].ReviewID < out[j].ReviewID
	})
	return out
}

// ActiveCount 返回当前处于待审状态的 Plannotator 实例总数（供防休眠控制器计数）。
func (w *Watcher) ActiveCount() int {
	w.mu.RLock()
	defer w.mu.RUnlock()
	return len(w.active)
}

// DeriveReviewID 按 docs/spike-findings.md §3.1 稳定派生 reviewId：
// 优先使用条目自带且符合安全字符集的 reviewId，否则回退为 `pn-<pid>-<port>`。
func DeriveReviewID(entry SessionEntry, port int) (string, error) {
	if candidate := strings.TrimSpace(entry.ReviewID); candidate != "" {
		if !safeReviewIDPattern.MatchString(candidate) {
			return "", fmt.Errorf("%w: unsafe reviewId %q", ErrInvalidReviewInput, candidate)
		}
		return candidate, nil
	}
	if entry.PID <= 0 || port <= 0 || port > 65535 {
		return "", fmt.Errorf("%w: cannot derive reviewId without positive pid(%d) and valid port(%d)", ErrInvalidReviewInput, entry.PID, port)
	}
	return fmt.Sprintf("pn-%d-%d", entry.PID, port), nil
}

// ValidateLoopbackURL 强制校验目标地址仅指向本机回环 HTTP 服务，并返回规范化后的 http://127.0.0.1:<port> 与端口号。
// 任何非 http scheme、非本机 Host、userinfo 欺骗、非法端口或路径穿越均会被直接拒绝（ErrSSRFBlocked）。
func ValidateLoopbackURL(rawURL string, fallbackPort int) (string, int, error) {
	trimmed := strings.TrimSpace(rawURL)
	if trimmed == "" {
		if fallbackPort <= 0 || fallbackPort > 65535 {
			return "", 0, fmt.Errorf("%w: empty url and invalid port %d", ErrSSRFBlocked, fallbackPort)
		}
		return fmt.Sprintf("http://127.0.0.1:%d", fallbackPort), fallbackPort, nil
	}

	u, err := url.Parse(trimmed)
	if err != nil {
		return "", 0, fmt.Errorf("%w: parse url failed: %w", ErrSSRFBlocked, err)
	}
	if u.Scheme != "http" {
		return "", 0, fmt.Errorf("%w: only http scheme is allowed, got %q", ErrSSRFBlocked, u.Scheme)
	}
	if u.User != nil {
		return "", 0, fmt.Errorf("%w: url userinfo is forbidden", ErrSSRFBlocked)
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return "", 0, fmt.Errorf("%w: url query or fragment is forbidden", ErrSSRFBlocked)
	}
	if u.Path != "" && u.Path != "/" {
		return "", 0, fmt.Errorf("%w: unexpected non-root url path %q", ErrSSRFBlocked, u.Path)
	}

	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if !isLoopbackHostname(host) {
		return "", 0, fmt.Errorf("%w: non-loopback host %q rejected", ErrSSRFBlocked, host)
	}

	portStr := u.Port()
	if portStr == "" {
		if fallbackPort <= 0 || fallbackPort > 65535 {
			return "", 0, fmt.Errorf("%w: port is required for loopback plannotator service", ErrSSRFBlocked)
		}
		portStr = strconv.Itoa(fallbackPort)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port <= 0 || port > 65535 {
		return "", 0, fmt.Errorf("%w: invalid port %q", ErrSSRFBlocked, portStr)
	}

	// 统一重写为显式 IPv4 127.0.0.1，避免 localhost / *.localhost DNS Rebinding 或 IPv6 双栈分歧。
	return fmt.Sprintf("http://127.0.0.1:%d", port), port, nil
}

func isLoopbackHostname(host string) bool {
	if host == "localhost" || host == "127.0.0.1" || host == "::1" {
		return true
	}
	if localhostSubdomainExpr.MatchString(host) {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func mapBridgePlannotatorAction(action string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "plan-review", "plan":
		return "plan", true
	case "annotate", "annotate-last":
		return "annotate", true
	default:
		return "", false
	}
}

func extractMarkdownHeading(md string) string {
	for _, line := range strings.Split(md, "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "# ") {
			heading := strings.TrimSpace(strings.TrimPrefix(trimmed, "# "))
			if heading != "" {
				return heading
			}
		}
	}
	return ""
}

func (w *Watcher) normalizeEntry(entry SessionEntry, nowMs int64) (ActiveReview, error) {
	baseURL, port, err := ValidateLoopbackURL(entry.URL, entry.Port)
	if err != nil {
		return ActiveReview{}, err
	}
	reviewID, err := DeriveReviewID(entry, port)
	if err != nil {
		return ActiveReview{}, err
	}

	mode := normalizeMode(entry.Mode)
	project := strings.TrimSpace(entry.Project)
	if project == "" && strings.TrimSpace(entry.Target) != "" {
		project = filepath.Base(filepath.Dir(strings.TrimSpace(entry.Target)))
	}
	if project == "" || project == "." || project == "/" {
		project = "Standalone"
	}

	title := strings.TrimSpace(entry.Label)
	if title == "" && strings.TrimSpace(entry.Target) != "" {
		title = filepath.Base(strings.TrimSpace(entry.Target))
	}
	if title == "" {
		title = "Plannotator " + mode
	}

	openedAt := nowMs
	if ts := strings.TrimSpace(entry.StartedAt); ts != "" {
		if parsed, parseErr := time.Parse(time.RFC3339Nano, ts); parseErr == nil {
			openedAt = parsed.UnixMilli()
		}
	}

	var sessionID *string
	if w.matchSession != nil {
		if matched := w.matchSession(entry); matched != nil && strings.TrimSpace(*matched) != "" {
			v := strings.TrimSpace(*matched)
			sessionID = &v
		}
	}

	return ActiveReview{
		ReviewID:    reviewID,
		Mode:        mode,
		Title:       title,
		Target:      strings.TrimSpace(entry.Target),
		ProjectName: project,
		BaseURL:     baseURL,
		Port:        port,
		PID:         entry.PID,
		SessionID:   sessionID,
		OpenedAt:    openedAt,
	}, nil
}

func normalizeMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "plan":
		return "plan"
	case "annotate":
		return "annotate"
	case "review":
		return "review"
	default:
		return "unknown"
	}
}

func (w *Watcher) currentInterval() time.Duration {
	if w.ActiveCount() > 0 {
		return w.activeInterval
	}
	if w.isBusy != nil && w.isBusy() {
		return w.activeInterval
	}
	return w.idleInterval
}

func (w *Watcher) emit(ev WatcherEvent) {
	select {
	case w.events <- ev:
	default:
		w.logger.Warn("plannotator watcher event queue full; dropping event",
			"kind", ev.Kind,
			"reviewId", ev.Review.ReviewID,
		)
	}
}

func (w *Watcher) discoverViaCLI(ctx context.Context) ([]SessionEntry, error) {
	if w.binary == "" {
		return nil, errors.New("plannotator binary path is not configured")
	}

	callCtx, cancel := context.WithTimeout(ctx, defaultDiscoverTimeout)
	defer cancel()

	// #nosec G204 -- 二进制路径来自经过 0600 权限校验的 pipid 配置文件，参数固定为只读子命令 sessions --json。
	cmd := exec.CommandContext(callCtx, w.binary, "sessions", "--json")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &limitedWriter{buf: &stdout, limit: maxDiscoverOutputBytes}
	cmd.Stderr = &limitedWriter{buf: &stderr, limit: 16 * 1024}

	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("run plannotator sessions --json: %w (stderr=%q)", err, strings.TrimSpace(stderr.String()))
	}

	raw := bytes.TrimSpace(stdout.Bytes())
	if len(raw) == 0 {
		return nil, nil
	}

	var entries []SessionEntry
	if err := json.Unmarshal(raw, &entries); err != nil {
		return nil, fmt.Errorf("parse plannotator sessions --json: %w", err)
	}
	return entries, nil
}

func cloneActiveReview(r ActiveReview) ActiveReview {
	if r.SessionID != nil {
		v := *r.SessionID
		r.SessionID = &v
	}
	return r
}

type limitedWriter struct {
	buf   *bytes.Buffer
	limit int
}

func (l *limitedWriter) Write(p []byte) (int, error) {
	remaining := l.limit - l.buf.Len()
	if remaining <= 0 {
		return 0, fmt.Errorf("output exceeded %d bytes limit", l.limit)
	}
	if len(p) > remaining {
		if _, wErr := l.buf.Write(p[:remaining]); wErr != nil {
			return 0, wErr
		}
		return 0, fmt.Errorf("output exceeded %d bytes limit", l.limit)
	}
	return l.buf.Write(p)
}
