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
	defaultActivePollInterval = 1 * time.Second
	defaultIdlePollInterval   = 5 * time.Second
	defaultDiscoverTimeout    = 3 * time.Second
	maxDiscoverOutputBytes    = 4 * 1024 * 1024 // 4MB 上限防止异常输出导致 OOM
	watcherEventBufferSize    = 64
)

var safeReviewIDPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)

// DiscoverFunc 枚举本机活跃的 Plannotator 会话列表（默认调用 `<binary> sessions --json`）。
type DiscoverFunc func(ctx context.Context) ([]SessionEntry, error)

// SessionMatcher 尝试将本机 Plannotator 条目关联到 pipid 托管的活跃会话。
// 返回 nil 表示该审批由外部进程独立触发（如终端原生 pi / Claude Code / OpenCode）。
type SessionMatcher func(entry SessionEntry) *string

// WatcherOptions 配置 Plannotator 生命周期监听器的轮询策略、发现函数与回调。
type WatcherOptions struct {
	Binary         string
	ActiveInterval time.Duration
	IdleInterval   time.Duration
	Discover       DiscoverFunc
	IsBusy         func() bool
	MatchSession   SessionMatcher
	Now            func() time.Time
	Logger         *slog.Logger
}

// Watcher 自适应轮询本机 Plannotator 活跃实例并维护严格的防 SSRF 白名单（并发安全）。
type Watcher struct {
	binary         string
	activeInterval time.Duration
	idleInterval   time.Duration
	discover       DiscoverFunc
	isBusy         func() bool
	matchSession   SessionMatcher
	now            func() time.Time
	logger         *slog.Logger

	mu     sync.RWMutex
	active map[string]ActiveReview

	events   chan WatcherEvent
	wakeCh   chan struct{}
	closeCh  chan struct{}
	closeOne sync.Once
}

// NewWatcher 创建 Plannotator 生命周期监听器。
func NewWatcher(opts WatcherOptions) *Watcher {
	if opts.ActiveInterval <= 0 {
		opts.ActiveInterval = defaultActivePollInterval
	}
	if opts.IdleInterval <= 0 {
		opts.IdleInterval = defaultIdlePollInterval
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	w := &Watcher{
		binary:         strings.TrimSpace(opts.Binary),
		activeInterval: opts.ActiveInterval,
		idleInterval:   opts.IdleInterval,
		isBusy:         opts.IsBusy,
		matchSession:   opts.MatchSession,
		now:            opts.Now,
		logger:         opts.Logger,
		active:         make(map[string]ActiveReview),
		events:         make(chan WatcherEvent, watcherEventBufferSize),
		wakeCh:         make(chan struct{}, 1),
		closeCh:        make(chan struct{}),
	}
	if opts.Discover != nil {
		w.discover = opts.Discover
	} else {
		w.discover = w.discoverViaCLI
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

// Run 启动自适应轮询循环，直到 ctx 取消或调用 Close。
func (w *Watcher) Run(ctx context.Context) error {
	// 启动时先立即探查一次，快速发现已打开的本机 Plannotator 实例。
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

// Close 停止监听器并关闭内部信号通道（幂等）。
func (w *Watcher) Close() {
	w.closeOne.Do(func() {
		close(w.closeCh)
	})
}

// PollOnce 执行单次活跃实例发现与白名单差量比对，便于确定性单元测试直接驱动。
func (w *Watcher) PollOnce(ctx context.Context) error {
	entries, err := w.discover(ctx)
	if err != nil {
		return err
	}

	nowMs := w.now().UnixMilli()
	seen := make(map[string]ActiveReview, len(entries))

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
		seen[review.ReviewID] = review
	}

	var opened []ActiveReview
	var closed []ActiveReview

	w.mu.Lock()
	// 检测新上线的审阅实例（保留已有实例的原始 OpenedAt 与 SessionID）。
	for id, candidate := range seen {
		existing, exists := w.active[id]
		if !exists {
			w.active[id] = candidate
			opened = append(opened, candidate)
			continue
		}
		// 仅更新可变展示信息，不覆盖已绑定的 OpenedAt 与 SessionID。
		if existing.BaseURL != candidate.BaseURL || existing.Title != candidate.Title || existing.Mode != candidate.Mode {
			existing.BaseURL = candidate.BaseURL
			existing.Title = candidate.Title
			existing.Mode = candidate.Mode
			existing.Target = candidate.Target
			existing.ProjectName = candidate.ProjectName
			w.active[id] = existing
		}
	}

	// 检测已关闭或消失的审阅实例。
	for id, existing := range w.active {
		if _, stillActive := seen[id]; !stillActive {
			delete(w.active, id)
			closed = append(closed, existing)
		}
	}
	w.mu.Unlock()

	sort.Slice(opened, func(i, j int) bool { return opened[i].ReviewID < opened[j].ReviewID })
	sort.Slice(closed, func(i, j int) bool { return closed[i].ReviewID < closed[j].ReviewID })

	for _, r := range opened {
		w.logger.Info("plannotator review opened",
			"reviewId", r.ReviewID,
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
			"standalone", r.SessionID == nil,
		)
		w.emit(WatcherEvent{
			Kind:     WatcherEventClosed,
			Review:   r,
			ClosedAt: nowMs,
		})
	}

	return nil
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

	// 统一重写为显式 IPv4 127.0.0.1，避免 localhost DNS Rebinding 或 IPv6 双栈分歧。
	return fmt.Sprintf("http://127.0.0.1:%d", port), port, nil
}

func isLoopbackHostname(host string) bool {
	if host == "localhost" || host == "127.0.0.1" || host == "::1" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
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
