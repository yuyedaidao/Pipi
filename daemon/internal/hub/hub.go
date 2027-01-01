// Package hub 提供 pipid 宿主机业务编排中枢，统一联动：
//   - agent.Provider（托管 Pi RPC 会话生命周期、事件流持久化与补帧）；
//   - plannotator.Watcher & Adapter（含关联会话与独立跨 Agent 审批、严格防 SSRF）；
//   - push.Trigger（脱敏 APNs 推送触发与离线唤醒）；
//   - power.SleepGuard（按活跃会话数 + 待审 Plannotator 数动态持有/释放防休眠断言）；
//   - store.Store（SQLite 会话元数据、热事件表与安全审计日志）。
package hub

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/plannotator"
	"github.com/yuyedaidao/Pipi/daemon/internal/power"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

const (
	defaultAttachReplayLimit    = store.DefaultAttachCompactedLimit
	defaultIncrementalReplayCap = 200
	defaultHistoryLimit         = 100
	gitStatusSyncTimeout        = 1500 * time.Millisecond
	toolEndGitThrottle          = 2 * time.Second
)

// GitDiffInspector 抽象会话工作区 Git 状态摘要与 Diff 快照采集能力（由 plannotator.GitDiffInspector 实现）。
type GitDiffInspector interface {
	Status(ctx context.Context, cwd string) (*protocol.GitStatusSummary, error)
	Diff(ctx context.Context, cwd, target string) (protocol.DiffReviewSnapshot, error)
}

// Broadcaster 将宿主机主动产生的内层业务信封投递给指定在线设备（由 M1-07 传输层或测试注入）。
type Broadcaster func(deviceID string, env protocol.InnerEnvelope)

// PushNotifier 抽象脱敏推送触发能力（由 daemon/internal/push.Trigger 实现）。
type PushNotifier interface {
	NotifyPlannotatorOpened(ctx context.Context, projectName string, sessionID *string, reviewID string) (string, error)
	NotifyUIRequest(ctx context.Context, projectName, sessionID, requestID string) (string, error)
	NotifyTaskFinished(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error)
}

// PushTriggerAdapter 将 *push.Trigger 适配为 hub.PushNotifier，避免循环依赖并保持 outcome 可观测。
type PushTriggerAdapter struct {
	PlannotatorOpened func(ctx context.Context, projectName string, sessionID *string, reviewID string) (string, error)
	UIRequest         func(ctx context.Context, projectName, sessionID, requestID string) (string, error)
	TaskFinished      func(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error)
}

func (a PushTriggerAdapter) NotifyPlannotatorOpened(ctx context.Context, projectName string, sessionID *string, reviewID string) (string, error) {
	if a.PlannotatorOpened == nil {
		return "", nil
	}
	return a.PlannotatorOpened(ctx, projectName, sessionID, reviewID)
}

func (a PushTriggerAdapter) NotifyUIRequest(ctx context.Context, projectName, sessionID, requestID string) (string, error) {
	if a.UIRequest == nil {
		return "", nil
	}
	return a.UIRequest(ctx, projectName, sessionID, requestID)
}

func (a PushTriggerAdapter) NotifyTaskFinished(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error) {
	if a.TaskFinished == nil {
		return "", nil
	}
	return a.TaskFinished(ctx, projectName, sessionID, isError, duration)
}

// Options 配置 Hub 运行所需的全部依赖组件。
type Options struct {
	HostID               string
	HostName             string
	AllowedRoots         []string
	PiSessionsDir        string
	PlannotatorAvailable bool
	Store                *store.Store
	Provider             agent.Provider
	BridgeProvider       *agent.PiBridgeProvider
	Watcher              *plannotator.Watcher
	Adapter              *plannotator.Adapter
	GitInspector         GitDiffInspector
	Push                 PushNotifier
	SleepGuard           *power.SleepGuard
	Broadcaster          Broadcaster
	Now                  func() time.Time
	Logger               *slog.Logger
}

type managedSession struct {
	handle             agent.SessionHandle
	summary            protocol.SessionSummary
	clientSessionKey   *string
	sessionFile        string
	turnStartedAt      time.Time
	hasActiveTurn      bool
	createdAt          int64
	subscribers        map[string]struct{} // deviceID 集合
	pendingReviewID    *string
	pendingUIRequest   *protocol.SessionUIRequestPayload
	gitRefreshInFlight bool
	lastGitRefreshAt   time.Time
}

// Hub 协调宿主机全部会话、独立/关联 Plannotator 审批、防休眠与脱敏推送（并发安全）。
type Hub struct {
	hostID               string
	hostName             string
	allowedRoots         []string
	piSessionsDir        string
	plannotatorAvailable bool

	store          *store.Store
	provider       agent.Provider
	bridgeProvider *agent.PiBridgeProvider
	watcher        *plannotator.Watcher
	adapter        *plannotator.Adapter
	gitInspector   GitDiffInspector
	push           PushNotifier
	sleepGuard     *power.SleepGuard
	now            func() time.Time
	logger         *slog.Logger

	mu            sync.RWMutex
	broadcaster   Broadcaster
	onlineDevices map[string]struct{}
	sessions      map[string]*managedSession
	resuming      map[string]struct{}
	closing       bool

	stopCh  chan struct{}
	stopOne sync.Once
	wg      sync.WaitGroup
}

// New 创建宿主机业务编排中枢。
func New(opts Options) *Hub {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	roots := make([]string, len(opts.AllowedRoots))
	copy(roots, opts.AllowedRoots)

	gitInspector := opts.GitInspector
	if gitInspector == nil {
		gitInspector = plannotator.NewGitDiffInspector(plannotator.WithGitNow(opts.Now))
	}

	return &Hub{
		hostID:               strings.TrimSpace(opts.HostID),
		hostName:             strings.TrimSpace(opts.HostName),
		allowedRoots:         roots,
		piSessionsDir:        strings.TrimSpace(opts.PiSessionsDir),
		plannotatorAvailable: opts.PlannotatorAvailable,
		store:                opts.Store,
		provider:             opts.Provider,
		bridgeProvider:       opts.BridgeProvider,
		watcher:              opts.Watcher,
		adapter:              opts.Adapter,
		gitInspector:         gitInspector,
		push:                 opts.Push,
		sleepGuard:           opts.SleepGuard,
		broadcaster:          opts.Broadcaster,
		now:                  opts.Now,
		logger:               opts.Logger,
		onlineDevices:        make(map[string]struct{}),
		sessions:             make(map[string]*managedSession),
		resuming:             make(map[string]struct{}),
		stopCh:               make(chan struct{}),
	}
}

func (h *Hub) effectivePiSessionsDir() string {
	if h.piSessionsDir != "" {
		return h.piSessionsDir
	}
	return agent.DefaultPiSessionsDir()
}

// SetBroadcaster 动态设置下行广播回调（并发安全）。
func (h *Hub) SetBroadcaster(fn Broadcaster) {
	h.mu.Lock()
	h.broadcaster = fn
	h.mu.Unlock()
}

// SetDeviceOnline 更新某个已配对移动设备的在线状态；下线时自动清理其会话订阅。
func (h *Hub) SetDeviceOnline(deviceID string, online bool) {
	trimmed := strings.TrimSpace(deviceID)
	if trimmed == "" {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()

	if online {
		h.onlineDevices[trimmed] = struct{}{}
		return
	}
	delete(h.onlineDevices, trimmed)
	for _, ms := range h.sessions {
		delete(ms.subscribers, trimmed)
	}
}

// HasOnlineDevice 返回当前是否至少有一台已配对移动设备在线。
func (h *Hub) HasOnlineDevice() bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.onlineDevices) > 0
}

// ClearOnlineDevices 将全部在线移动设备重置为离线并清理会话订阅（宿主机中继连接断开时调用）。
func (h *Hub) ClearOnlineDevices() {
	h.mu.Lock()
	defer h.mu.Unlock()
	clear(h.onlineDevices)
	for _, ms := range h.sessions {
		clear(ms.subscribers)
	}
}

// HasActiveWork 返回宿主机当前是否存在活跃会话或活跃待审 Plannotator（供 Watcher 自适应 1s/5s 轮询判定）。
func (h *Hub) HasActiveWork() bool {
	return h.activeWorkCount() > 0
}

// ValidateSessionID 校验指定 sessionId 是否为 Hub 中活跃（未关闭）的会话。
// 用于校验轻量 Bridge 连接上报的 PIPI_RPC_SESSION_ID，防止伪造绑定；无效时返回 nil 降级为独立审批。
func (h *Hub) ValidateSessionID(sessionID string) *string {
	trimmed := strings.TrimSpace(sessionID)
	if trimmed == "" {
		return nil
	}
	h.mu.RLock()
	defer h.mu.RUnlock()
	ms, ok := h.sessions[trimmed]
	if !ok || ms.summary.State == protocol.SessionStateClosed {
		return nil
	}
	v := trimmed
	return &v
}

// MatchPlannotatorSession 尝试将 Plannotator 条目按目录/项目名匹配到 pipid 托管的活跃会话。
// 若未命中任何 pipid 会话（例如本机终端原生 pi / Claude Code / OpenCode 独立触发），返回 nil 表示独立审批。
func (h *Hub) MatchPlannotatorSession(entry plannotator.SessionEntry) *string {
	target := filepath.Clean(strings.TrimSpace(entry.Target))
	project := strings.ToLower(strings.TrimSpace(entry.Project))

	h.mu.RLock()
	defer h.mu.RUnlock()

	var (
		bestID     string
		bestPrefix int
		bestScore  int
	)

	for id, ms := range h.sessions {
		if ms.summary.State == "closed" {
			continue
		}
		cwd := filepath.Clean(strings.TrimSpace(ms.summary.Cwd))
		score := 0
		prefixLen := 0

		if target != "" && target != "." && cwd != "" && cwd != "." {
			if target == cwd || strings.HasPrefix(target, cwd+string(filepath.Separator)) {
				score = 2
				prefixLen = len(cwd)
			}
		}
		if score == 0 && project != "" && strings.ToLower(strings.TrimSpace(ms.summary.ProjectName)) == project {
			score = 1
			prefixLen = len(project)
		}

		if score > 0 && (score > bestScore || (score == bestScore && prefixLen > bestPrefix)) {
			bestScore = score
			bestPrefix = prefixLen
			bestID = id
		}
	}

	if bestID == "" {
		return nil
	}
	return &bestID
}

// Start 启动内部后台事件消费者（监听 Plannotator Watcher 事件），在 ctx 取消或 Close 时退出。
func (h *Hub) Start(ctx context.Context) {
	if h.watcher != nil {
		h.wg.Add(1)
		go func() {
			defer h.wg.Done()
			h.consumeWatcherEvents(ctx)
		}()
	}
}

// Close 停止 Hub 后台事件循环并释放全部托管会话资源。
func (h *Hub) Close(ctx context.Context) error {
	h.stopOne.Do(func() {
		close(h.stopCh)
	})

	h.mu.Lock()
	h.closing = true
	handles := make([]agent.SessionHandle, 0, len(h.sessions))
	for _, ms := range h.sessions {
		if ms.handle != nil {
			handles = append(handles, ms.handle)
		}
	}
	h.mu.Unlock()

	var firstErr error
	for _, handle := range handles {
		if err := handle.Close(ctx); err != nil && firstErr == nil {
			firstErr = err
		}
	}

	h.wg.Wait()
	if h.sleepGuard != nil {
		if err := h.sleepGuard.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// HandleMessage 处理单条解密后的客户端内层指令，返回同步应答信封列表（如 ack / error / host.status / session.snapshot / review.detail）。
func (h *Hub) HandleMessage(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) ([]protocol.InnerEnvelope, error) {
	if err := msg.Validate(); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}, nil
	}

	switch msg.Type {
	case protocol.TypeHostHello:
		return h.handleHostHello(deviceID, msg), nil
	case protocol.TypeSessionList:
		return h.handleSessionList(ctx, msg), nil
	case protocol.TypeSessionCreate:
		return h.handleSessionCreate(ctx, deviceID, msg), nil
	case protocol.TypeSessionAttach:
		return h.handleSessionAttach(ctx, deviceID, msg), nil
	case protocol.TypeSessionDetach:
		return h.handleSessionDetach(deviceID, msg), nil
	case protocol.TypeSessionGetEvents:
		return h.handleSessionGetEvents(ctx, msg), nil
	case protocol.TypeSessionPrompt:
		return h.handleSessionPrompt(ctx, deviceID, msg), nil
	case protocol.TypeSessionSteer:
		return h.handleSessionSteer(ctx, msg), nil
	case protocol.TypeSessionFollowUp:
		return h.handleSessionFollowUp(ctx, msg), nil
	case protocol.TypeSessionAbort:
		return h.handleSessionAbort(ctx, msg), nil
	case protocol.TypeSessionUIResponse:
		return h.handleSessionUIResponse(ctx, msg), nil
	case protocol.TypeSessionGetCapabilities:
		return h.handleSessionGetCapabilities(ctx, msg), nil
	case protocol.TypeSessionSetModel:
		return h.handleSessionSetModel(ctx, deviceID, msg), nil
	case protocol.TypeSessionSetThinkingLvl:
		return h.handleSessionSetThinkingLevel(ctx, deviceID, msg), nil
	case protocol.TypeSessionCompact:
		return h.handleSessionCompact(ctx, deviceID, msg), nil
	case protocol.TypeSessionSearchFiles:
		return h.handleSessionSearchFiles(ctx, deviceID, msg), nil
	case protocol.TypeSessionOpenDiffReview:
		return h.handleSessionOpenDiffReview(ctx, deviceID, msg), nil
	case protocol.TypeSessionRename:
		return h.handleSessionRename(ctx, deviceID, msg), nil
	case protocol.TypeSessionClose:
		return h.handleSessionClose(ctx, deviceID, msg), nil
	case protocol.TypeFsListDir:
		return h.handleFsListDir(ctx, deviceID, msg), nil
	case protocol.TypeReviewFetch:
		return h.handleReviewFetch(ctx, msg), nil
	case protocol.TypeReviewApprove:
		return h.handleReviewApprove(ctx, deviceID, msg), nil
	case protocol.TypeReviewDeny:
		return h.handleReviewDeny(ctx, deviceID, msg), nil
	default:
		return []protocol.InnerEnvelope{
			h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, fmt.Sprintf("unsupported message type %q", msg.Type), nil),
		}, nil
	}
}

// RegisterExternalSession 挂载外部反向注册的会话（例如 M2-02 终端 pi-extension 经 PiBridgeProvider 上报）。
// 按 sessionId 幂等更新，重复重连不会产生重复列表项或重复事件消费协程。
func (h *Hub) RegisterExternalSession(handle agent.SessionHandle, clientSessionKey string) {
	if handle == nil {
		return
	}
	ctx := context.Background()
	nowMs := h.now().UnixMilli()
	summary := handle.Summary()
	if !summary.IsScratchpad {
		if gs := h.fetchGitStatusQuick(ctx, summary.Cwd); gs != nil {
			summary.GitStatus = gs
		}
	}
	var keyPtr *string
	if trimmed := strings.TrimSpace(clientSessionKey); trimmed != "" {
		keyPtr = &trimmed
	}
	sessionFile := extractSessionFile(handle)

	h.mu.Lock()
	existing, exists := h.sessions[summary.SessionID]
	startConsumer := false
	createdAt := nowMs
	if exists {
		if agent.IsDefaultSessionTitle(summary.Title, summary.ProjectName, summary.IsScratchpad) &&
			!agent.IsDefaultSessionTitle(existing.summary.Title, existing.summary.ProjectName, existing.summary.IsScratchpad) {
			summary.Title = existing.summary.Title
		}
		if existing.handle != handle {
			existing.handle = handle
			startConsumer = !h.closing
		}
		if existing.pendingReviewID != nil {
			revID := *existing.pendingReviewID
			summary.PendingReviewID = &revID
			if summary.State != protocol.SessionStateClosed {
				summary.State = protocol.SessionStateWaitingReview
			}
		}
		existing.summary = summary
		if summary.GitStatus != nil {
			existing.lastGitRefreshAt = h.now()
		}
		if keyPtr != nil {
			existing.clientSessionKey = keyPtr
		}
		if sessionFile != "" {
			existing.sessionFile = sessionFile
		} else {
			sessionFile = existing.sessionFile
		}
		createdAt = existing.createdAt
		keyPtr = existing.clientSessionKey
	} else {
		startConsumer = !h.closing
		ms := &managedSession{
			handle:           handle,
			summary:          summary,
			clientSessionKey: keyPtr,
			sessionFile:      sessionFile,
			createdAt:        nowMs,
			subscribers:      make(map[string]struct{}),
		}
		if summary.GitStatus != nil {
			ms.lastGitRefreshAt = h.now()
		}
		h.sessions[summary.SessionID] = ms
	}
	if startConsumer {
		h.wg.Add(1)
	}
	h.mu.Unlock()

	h.persistSessionSummary(ctx, summary, createdAt, keyPtr, sessionFile)
	if !exists {
		h.recordAudit(ctx, "pi-bridge", "bridge.register", summary.SessionID, "ok", summary.ProjectName)
	}
	h.syncSleepGuard()
	if h.watcher != nil {
		h.watcher.NotifyBusy()
	}

	if startConsumer {
		go func() {
			defer h.wg.Done()
			h.consumeSessionEvents(summary.SessionID, handle)
		}()
	}

	sid := summary.SessionID
	h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, summary))
}

func (h *Hub) handleHostHello(deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	h.SetDeviceOnline(deviceID, true)
	providers := make([]string, 0, 2)
	if h.provider != nil {
		providers = append(providers, h.provider.Kind())
	}
	if h.bridgeProvider != nil {
		providers = append(providers, h.bridgeProvider.Kind())
	}
	sleepPrevented := h.sleepGuard != nil && h.sleepGuard.IsPrevented()
	plannotatorReady := h.plannotatorAvailable || (h.watcher != nil && h.watcher.ActiveCount() > 0)

	env := h.mustEnvelope(protocol.TypeHostStatus, nil, protocol.HostStatusPayload{
		HostID:               h.hostID,
		HostName:             h.hostName,
		AllowedRoots:         append([]string(nil), h.allowedRoots...),
		Providers:            providers,
		PlannotatorAvailable: plannotatorReady,
		SleepPrevented:       sleepPrevented,
	})
	return []protocol.InnerEnvelope{env}
}

func (h *Hub) handleSessionList(ctx context.Context, _ protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessions := h.listSessionSummaries(ctx)
	reviews := h.listActiveReviews()
	pendingUIs := h.listActiveUIRequests()

	out := make([]protocol.InnerEnvelope, 0, 1+len(pendingUIs))
	out = append(out, h.mustEnvelope(protocol.TypeSessionSnapshot, nil, protocol.SessionSnapshotPayload{
		Sessions: sessions,
		Reviews:  reviews,
	}))
	for _, item := range pendingUIs {
		sid := item.sessionID
		out = append(out, h.mustEnvelope(protocol.TypeSessionUIRequest, &sid, item.payload))
	}
	return out
}

func (h *Hub) handleSessionCreate(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	if h.provider == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrPiStartFailed, "agent provider is not configured", nil)}
	}
	var req protocol.SessionCreatePayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrPiStartFailed, err.Error(), nil)}
	}

	sessionID := "sess_" + strings.ReplaceAll(uuid.NewString(), "-", "")[:12]
	spec := agent.SessionSpec{
		SessionID:  sessionID,
		Cwd:        req.Cwd,
		Title:      req.Title,
		Mode:       req.Mode,
		Scratchpad: req.Scratchpad,
	}
	if req.ResumeSessionPath != nil {
		spec.ResumeSessionPath = *req.ResumeSessionPath
	}

	handle, err := h.provider.Start(ctx, spec)
	if err != nil {
		code := mapAgentError(err)
		h.recordAudit(ctx, deviceID, "session.create", req.Cwd, "error", string(code))
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, code, err.Error(), nil)}
	}

	nowMs := h.now().UnixMilli()
	summary := handle.Summary()
	if !summary.IsScratchpad {
		if gs := h.fetchGitStatusQuick(ctx, summary.Cwd); gs != nil {
			summary.GitStatus = gs
		}
	}
	sessionFile := extractSessionFile(handle)
	ms := &managedSession{
		handle:      handle,
		summary:     summary,
		sessionFile: sessionFile,
		createdAt:   nowMs,
		subscribers: map[string]struct{}{deviceID: {}},
	}
	if summary.GitStatus != nil {
		ms.lastGitRefreshAt = h.now()
	}

	h.mu.Lock()
	h.sessions[summary.SessionID] = ms
	startConsumer := !h.closing
	if startConsumer {
		h.wg.Add(1)
	}
	h.mu.Unlock()

	h.persistSessionSummary(ctx, summary, nowMs, nil, sessionFile)
	h.recordAudit(ctx, deviceID, "session.create", summary.SessionID, "ok", summary.ProjectName)
	h.syncSleepGuard()
	if h.watcher != nil {
		h.watcher.NotifyBusy()
	}

	if startConsumer {
		go func() {
			defer h.wg.Done()
			h.consumeSessionEvents(summary.SessionID, handle)
		}()
	}

	ackData := mustMarshalJSON(map[string]any{"sessionId": summary.SessionID})
	ack := h.mustEnvelope(protocol.TypeAck, &summary.SessionID, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    ackData,
	})
	updated := h.mustEnvelope(protocol.TypeSessionUpdated, &summary.SessionID, summary)
	return []protocol.InnerEnvelope{ack, updated}
}

func (h *Hub) handleSessionAttach(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	var req protocol.SessionAttachPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, err.Error(), nil)}
	}

	h.mu.Lock()
	ms, exists := h.sessions[sessionID]
	if exists && ms.summary.State != protocol.SessionStateClosed {
		ms.subscribers[deviceID] = struct{}{}
		cwd := ms.summary.Cwd
		pendingUI := cloneUIRequestPtr(ms.pendingUIRequest)
		summary := ms.summary
		h.mu.Unlock()

		if gs := h.fetchGitStatusQuick(ctx, cwd); gs != nil {
			h.mu.Lock()
			if current, ok := h.sessions[sessionID]; ok {
				current.summary.GitStatus = gs
				current.lastGitRefreshAt = h.now()
				summary = current.summary
			}
			h.mu.Unlock()
		}

		out := []protocol.InnerEnvelope{
			h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
			h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, summary),
		}
		if pendingUI != nil {
			out = append(out, h.mustEnvelope(protocol.TypeSessionUIRequest, &sessionID, *pendingUI))
		}
		return append(out, h.replaySessionEvents(ctx, msg.ID, sessionID, req.LastSeq)...)
	}
	h.mu.Unlock()

	// 内存中不存在活跃会话时，尝试从 SQLite 加载历史会话进行回放（支持 session.get_events 向上分页）。
	if h.store == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
	}
	rec, err := h.store.GetSessionByID(ctx, sessionID)
	if err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
	}
	summary := h.closedSummaryFromRecord(*rec)
	out := []protocol.InnerEnvelope{
		h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
		h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, summary),
	}
	return append(out, h.replaySessionEvents(ctx, msg.ID, sessionID, req.LastSeq)...)
}

func (h *Hub) replaySessionEvents(ctx context.Context, replyTo, sessionID string, lastSeq uint64) []protocol.InnerEnvelope {
	if h.store == nil {
		return nil
	}
	if lastSeq == 0 {
		// 首次进入会话时以单帧打包的 session.events_page 回放最新压缩窗口，
		// 既大幅减少逐 token 碎片事件数、避免打爆中继 256 发送队列，又保留精确 earliestSeq 供向上分页衔接。
		page, err := h.store.ListCompactedSessionEventsBefore(ctx, sessionID, 0, store.CompactedEventsOptions{
			Limit:      defaultAttachReplayLimit,
			MaxBytes:   store.DefaultPageMaxBytes,
			MaxRawScan: store.DefaultPageMaxRawScan,
		})
		if err != nil {
			h.logger.Warn("replay latest session events failed", "sessionId", sessionID, "err", err)
			return nil
		}
		if len(page.Events) == 0 {
			return nil
		}
		events := make([]protocol.SessionEventPayload, 0, len(page.Events))
		for _, ev := range page.Events {
			events = append(events, protocol.SessionEventPayload{
				Seq:    ev.Seq,
				Kind:   ev.Kind,
				TurnID: ev.TurnID,
				TS:     ev.TS,
				Data:   json.RawMessage(ev.DataJSON),
			})
		}
		return []protocol.InnerEnvelope{
			h.mustEnvelope(protocol.TypeSessionEventsPage, &sessionID, protocol.SessionEventsPagePayload{
				Events:      events,
				HasMore:     page.HasMore,
				EarliestSeq: page.EarliestSeq,
			}),
		}
	}

	var out []protocol.InnerEnvelope
	events, err := h.store.ListSessionEventsAfter(ctx, sessionID, lastSeq, defaultIncrementalReplayCap)
	if err != nil {
		h.logger.Warn("replay session events failed", "sessionId", sessionID, "err", err)
		return nil
	}
	if len(events) > 0 && events[0].Seq > lastSeq+1 {
		out = append(out, h.errorEnvelope(replyTo, &sessionID, protocol.ErrSnapshotRequired, "missed events exceed local hot buffer", map[string]any{
			"earliestSeq": events[0].Seq,
		}))
	}
	for _, ev := range events {
		out = append(out, h.mustEnvelope(protocol.TypeSessionEvent, &sessionID, protocol.SessionEventPayload{
			Seq:    ev.Seq,
			Kind:   ev.Kind,
			TurnID: ev.TurnID,
			TS:     ev.TS,
			Data:   json.RawMessage(ev.DataJSON),
		}))
	}
	return out
}

func (h *Hub) handleSessionGetEvents(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	var req protocol.SessionGetEventsPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}

	h.mu.RLock()
	_, inMemory := h.sessions[sessionID]
	h.mu.RUnlock()

	if !inMemory {
		if h.store == nil {
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
		}
		if _, err := h.store.GetSessionByID(ctx, sessionID); err != nil {
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
		}
	}

	events := make([]protocol.SessionEventPayload, 0)
	var (
		hasMore     bool
		earliestSeq uint64
	)
	if h.store != nil {
		limit := req.Limit
		if limit <= 0 {
			limit = store.DefaultPageCompactedLimit
		}
		page, err := h.store.ListCompactedSessionEventsBefore(ctx, sessionID, req.BeforeSeq, store.CompactedEventsOptions{
			Limit:      limit,
			MaxBytes:   store.DefaultPageMaxBytes,
			MaxRawScan: store.DefaultPageMaxRawScan,
		})
		if err != nil {
			h.logger.Warn("list session events before failed", "sessionId", sessionID, "beforeSeq", req.BeforeSeq, "err", err)
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrPiStartFailed, err.Error(), nil)}
		}
		hasMore = page.HasMore
		earliestSeq = page.EarliestSeq
		events = make([]protocol.SessionEventPayload, 0, len(page.Events))
		for _, r := range page.Events {
			events = append(events, protocol.SessionEventPayload{
				Seq:    r.Seq,
				Kind:   r.Kind,
				TurnID: r.TurnID,
				TS:     r.TS,
				Data:   json.RawMessage(r.DataJSON),
			})
		}
	}
	return []protocol.InnerEnvelope{
		h.mustEnvelope(protocol.TypeSessionEventsPage, &sessionID, protocol.SessionEventsPagePayload{
			ReplyTo:     msg.ID,
			Events:      events,
			HasMore:     hasMore,
			EarliestSeq: earliestSeq,
		}),
	}
}

func (h *Hub) handleSessionDetach(deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		delete(ms.subscribers, deviceID)
	}
	h.mu.Unlock()
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionPrompt(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	var req protocol.SessionPromptPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrPiStartFailed, err.Error(), nil)}
	}
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}

	var (
		handle         agent.SessionHandle
		resumedSummary *protocol.SessionSummary
		errEnv         *protocol.InnerEnvelope
	)
	h.mu.RLock()
	ms, exists := h.sessions[sessionID]
	if exists && ms.summary.State != protocol.SessionStateClosed {
		handle = ms.handle
	}
	h.mu.RUnlock()

	if handle == nil {
		handle, resumedSummary, errEnv = h.resumeClosedSession(ctx, deviceID, msg.ID, sessionID)
		if errEnv != nil {
			return []protocol.InnerEnvelope{*errEnv}
		}
	}

	if err := handle.Prompt(ctx, req.Text, nil); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	h.recordAudit(ctx, deviceID, "session.prompt", sessionID, "ok", "")
	if h.watcher != nil {
		h.watcher.NotifyBusy()
	}
	out := []protocol.InnerEnvelope{
		h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
	}
	if resumedSummary != nil {
		out = append(out, h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, *resumedSummary))
	}
	return out
}

func (h *Hub) resumeClosedSession(
	ctx context.Context,
	deviceID, replyTo, sessionID string,
) (agent.SessionHandle, *protocol.SessionSummary, *protocol.InnerEnvelope) {
	if h.store == nil {
		env := h.errorEnvelope(replyTo, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)
		return nil, nil, &env
	}

	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists && ms.summary.State != protocol.SessionStateClosed {
		handle := ms.handle
		h.mu.Unlock()
		return handle, nil, nil
	}
	if _, busy := h.resuming[sessionID]; busy {
		h.mu.Unlock()
		env := h.errorEnvelope(replyTo, &sessionID, protocol.ErrSessionBusy, "session is already resuming", nil)
		return nil, nil, &env
	}
	h.resuming[sessionID] = struct{}{}
	h.mu.Unlock()

	defer func() {
		h.mu.Lock()
		delete(h.resuming, sessionID)
		h.mu.Unlock()
	}()

	rec, err := h.store.GetSessionByID(ctx, sessionID)
	if err != nil {
		env := h.errorEnvelope(replyTo, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)
		return nil, nil, &env
	}
	// 切勿对不可恢复的历史会话返回 SESSION_NOT_FOUND，避免客户端将历史条目从本地工作台移除。
	if h.provider == nil || !h.isRecordResumable(*rec) {
		env := h.errorEnvelope(replyTo, &sessionID, protocol.ErrPiStartFailed, "该历史会话未保存可恢复上下文，请新建会话", nil)
		return nil, nil, &env
	}

	spec := agent.SessionSpec{
		SessionID:         rec.SessionID,
		Cwd:               rec.Cwd,
		Title:             rec.Title,
		Mode:              rec.Mode,
		Scratchpad:        rec.IsScratchpad,
		ResumeSessionPath: rec.SessionFile,
		TrustedResumeFile: true,
		InitialSeq:        rec.LatestSeq,
	}
	handle, err := h.provider.Start(ctx, spec)
	if err != nil {
		code := mapAgentError(err)
		h.recordAudit(ctx, deviceID, "session.resume", sessionID, "error", string(code))
		env := h.errorEnvelope(replyTo, &sessionID, code, err.Error(), nil)
		return nil, nil, &env
	}

	summary := handle.Summary()
	summary.Resumable = false
	if !summary.IsScratchpad {
		if gs := h.fetchGitStatusQuick(ctx, summary.Cwd); gs != nil {
			summary.GitStatus = gs
		}
	}
	if summary.LatestSeq < rec.LatestSeq {
		summary.LatestSeq = rec.LatestSeq
	}
	sessionFile := rec.SessionFile
	if extracted := extractSessionFile(handle); extracted != "" {
		sessionFile = extracted
	}
	ms := &managedSession{
		handle:           handle,
		summary:          summary,
		clientSessionKey: cloneStrPtr(rec.ClientSessionKey),
		sessionFile:      sessionFile,
		createdAt:        rec.CreatedAt,
		subscribers:      map[string]struct{}{deviceID: {}},
	}
	if summary.GitStatus != nil {
		ms.lastGitRefreshAt = h.now()
	}

	h.mu.Lock()
	h.sessions[summary.SessionID] = ms
	startConsumer := !h.closing
	if startConsumer {
		h.wg.Add(1)
	}
	h.mu.Unlock()

	h.persistSessionSummary(ctx, summary, rec.CreatedAt, rec.ClientSessionKey, sessionFile)
	h.recordAudit(ctx, deviceID, "session.resume", summary.SessionID, "ok", summary.ProjectName)
	h.syncSleepGuard()
	if h.watcher != nil {
		h.watcher.NotifyBusy()
	}

	if startConsumer {
		go func() {
			defer h.wg.Done()
			h.consumeSessionEvents(summary.SessionID, handle)
		}()
	}

	sid := summary.SessionID
	h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, summary))
	return handle, &summary, nil
}

func (h *Hub) handleSessionSteer(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionSteerPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrPiStartFailed, err.Error(), nil)}
	}
	if err := handle.Steer(ctx, req.Text); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionFollowUp(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionFollowUpPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrPiStartFailed, err.Error(), nil)}
	}
	if err := handle.FollowUp(ctx, req.Text); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionAbort(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	if err := handle.Abort(ctx); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionUIResponse(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionUIResponsePayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrUIRequestExpired, err.Error(), nil)}
	}
	if err := handle.RespondUI(ctx, agent.UIResponse{
		RequestID: req.RequestID,
		Cancelled: req.Cancelled,
		Value:     req.Value,
	}); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		if ms.pendingUIRequest != nil && ms.pendingUIRequest.RequestID == req.RequestID {
			ms.pendingUIRequest = nil
		}
		if ms.summary.PendingUIRequestID != nil && *ms.summary.PendingUIRequestID == req.RequestID {
			ms.summary.PendingUIRequestID = nil
		}
	}
	h.mu.Unlock()
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionGetCapabilities(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	capProvider, ok := handle.(agent.SessionCapabilitiesProvider)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, "session does not support capability discovery", nil)}
	}
	caps, err := capProvider.GetCapabilities(ctx)
	if err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    mustMarshalJSON(caps),
	})}
}

func (h *Hub) handleSessionSetModel(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionSetModelPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}
	req.Provider = strings.TrimSpace(req.Provider)
	req.ModelID = strings.TrimSpace(req.ModelID)
	if req.Provider == "" || req.ModelID == "" {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, "provider and modelId are required", nil)}
	}

	var result protocol.SessionModelUpdateResult
	if capProvider, ok := handle.(agent.SessionCapabilitiesProvider); ok {
		res, err := capProvider.SetModelWithResult(ctx, req.Provider, req.ModelID)
		if err != nil {
			h.recordAudit(ctx, deviceID, "session.set_model", sessionID, "error", err.Error())
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
		}
		result = res
	} else {
		if err := handle.SetModel(ctx, req.Provider, req.ModelID); err != nil {
			h.recordAudit(ctx, deviceID, "session.set_model", sessionID, "error", err.Error())
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
		}
		result = protocol.SessionModelUpdateResult{
			CurrentProvider:  req.Provider,
			CurrentModelID:   req.ModelID,
			CurrentModelName: req.ModelID,
		}
	}

	var updatedSummary protocol.SessionSummary
	var createdAt int64
	var clientKey *string
	var sessionFile string
	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		ms.summary.ModelProvider = result.CurrentProvider
		ms.summary.Model = result.CurrentModelID
		if result.ThinkingLevel != "" {
			ms.summary.ThinkingLevel = result.ThinkingLevel
		}
		ms.summary.UpdatedAt = h.now().UnixMilli()
		updatedSummary = ms.summary
		createdAt = ms.createdAt
		clientKey = cloneStrPtr(ms.clientSessionKey)
		sessionFile = ms.sessionFile
	}
	h.mu.Unlock()

	if updatedSummary.SessionID != "" {
		h.persistSessionSummary(ctx, updatedSummary, createdAt, clientKey, sessionFile)
	}
	h.recordAudit(ctx, deviceID, "session.set_model", sessionID, "ok", result.CurrentProvider+"/"+result.CurrentModelID)

	ack := h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    mustMarshalJSON(result),
	})
	if updatedSummary.SessionID == "" {
		return []protocol.InnerEnvelope{ack}
	}
	upd := h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, updatedSummary)
	h.broadcastOnline(upd)
	return []protocol.InnerEnvelope{ack, upd}
}

func (h *Hub) handleSessionSetThinkingLevel(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionSetThinkingLevelPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}
	req.Level = strings.ToLower(strings.TrimSpace(req.Level))
	if req.Level == "" {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, "thinking level is required", nil)}
	}

	var result protocol.SessionThinkingUpdateResult
	if capProvider, ok := handle.(agent.SessionCapabilitiesProvider); ok {
		res, err := capProvider.SetThinkingLevelWithResult(ctx, req.Level)
		if err != nil {
			h.recordAudit(ctx, deviceID, "session.set_thinking_level", sessionID, "error", err.Error())
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
		}
		result = res
	} else {
		if err := handle.SetThinkingLevel(ctx, req.Level); err != nil {
			h.recordAudit(ctx, deviceID, "session.set_thinking_level", sessionID, "error", err.Error())
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
		}
		result = protocol.SessionThinkingUpdateResult{ThinkingLevel: req.Level}
	}

	var updatedSummary protocol.SessionSummary
	var createdAt int64
	var clientKey *string
	var sessionFile string
	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		ms.summary.ThinkingLevel = result.ThinkingLevel
		ms.summary.UpdatedAt = h.now().UnixMilli()
		updatedSummary = ms.summary
		createdAt = ms.createdAt
		clientKey = cloneStrPtr(ms.clientSessionKey)
		sessionFile = ms.sessionFile
	}
	h.mu.Unlock()

	if updatedSummary.SessionID != "" {
		h.persistSessionSummary(ctx, updatedSummary, createdAt, clientKey, sessionFile)
	}
	h.recordAudit(ctx, deviceID, "session.set_thinking_level", sessionID, "ok", result.ThinkingLevel)

	ack := h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    mustMarshalJSON(result),
	})
	if updatedSummary.SessionID == "" {
		return []protocol.InnerEnvelope{ack}
	}
	upd := h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, updatedSummary)
	h.broadcastOnline(upd)
	return []protocol.InnerEnvelope{ack, upd}
}

func (h *Hub) handleSessionCompact(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	var req protocol.SessionCompactPayload
	if len(msg.Payload) > 0 {
		if err := msg.DecodePayload(&req); err != nil {
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
		}
	}
	var instructions string
	if req.CustomInstructions != nil {
		instructions = strings.TrimSpace(*req.CustomInstructions)
	}
	if err := handle.Compact(ctx, instructions); err != nil {
		h.recordAudit(ctx, deviceID, "session.compact", sessionID, "error", err.Error())
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	h.recordAudit(ctx, deviceID, "session.compact", sessionID, "ok", "")
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID})}
}

func (h *Hub) handleSessionOpenDiffReview(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	if h.gitInspector == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, "git diff inspector is not configured", nil)}
	}

	var req protocol.SessionOpenDiffReviewPayload
	if len(msg.Payload) > 0 {
		if err := msg.DecodePayload(&req); err != nil {
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
		}
	}

	h.mu.RLock()
	ms, exists := h.sessions[sessionID]
	var cwd string
	if exists {
		cwd = ms.summary.Cwd
	}
	h.mu.RUnlock()

	if !exists && h.store != nil {
		rec, err := h.store.GetSessionByID(ctx, sessionID)
		if err == nil && rec != nil && !rec.IsScratchpad && strings.TrimSpace(rec.Cwd) != "" {
			cwd = rec.Cwd
			exists = true
		}
	}
	if !exists {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
	}

	snapshot, err := h.gitInspector.Diff(ctx, cwd, req.Target)
	if err != nil {
		h.recordAudit(ctx, deviceID, "session.open_diff_review", sessionID, "error", err.Error())
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}

	summaryCopy := snapshot.Summary
	var updatedSummary protocol.SessionSummary
	h.mu.Lock()
	if current, exists := h.sessions[sessionID]; exists {
		current.summary.GitStatus = &summaryCopy
		current.lastGitRefreshAt = h.now()
		updatedSummary = current.summary
	}
	h.mu.Unlock()

	h.recordAudit(ctx, deviceID, "session.open_diff_review", sessionID, "ok", fmt.Sprintf("target=%s files=%d", snapshot.Target, len(snapshot.Files)))

	ack := h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    mustMarshalJSON(snapshot),
	})
	if updatedSummary.SessionID == "" {
		return []protocol.InnerEnvelope{ack}
	}
	return []protocol.InnerEnvelope{
		ack,
		h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, updatedSummary),
	}
}

func (h *Hub) handleSessionRename(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	var req protocol.SessionRenamePayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}
	cleaned := agent.NormalizeExplicitSessionTitle(req.Title)
	if cleaned == "" {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, "session title must not be empty", nil)}
	}

	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		ms.summary.Title = cleaned
		ms.summary.UpdatedAt = h.now().UnixMilli()
		summaryCopy := ms.summary
		createdAt := ms.createdAt
		clientKey := cloneStrPtr(ms.clientSessionKey)
		sessionFile := ms.sessionFile
		handle := ms.handle
		h.mu.Unlock()

		if updater, ok := handle.(agent.SessionTitleUpdater); ok {
			updater.SetTitle(cleaned)
		}
		h.persistSessionSummary(ctx, summaryCopy, createdAt, clientKey, sessionFile)
		h.recordAudit(ctx, deviceID, "session.rename", sessionID, "ok", cleaned)

		upd := h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, summaryCopy)
		h.broadcastOnline(upd)
		return []protocol.InnerEnvelope{
			h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
			upd,
		}
	}
	h.mu.Unlock()

	if h.store != nil {
		rec, err := h.store.GetSessionByID(ctx, sessionID)
		if err == nil && rec != nil {
			if updErr := h.store.UpdateSessionTitle(ctx, sessionID, cleaned); updErr != nil {
				h.recordAudit(ctx, deviceID, "session.rename", sessionID, "error", updErr.Error())
				return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrReviewAdapterFailed, updErr.Error(), nil)}
			}
			rec.Title = cleaned
			summary := h.closedSummaryFromRecord(*rec)
			h.recordAudit(ctx, deviceID, "session.rename", sessionID, "ok", cleaned)

			upd := h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, summary)
			h.broadcastOnline(upd)
			return []protocol.InnerEnvelope{
				h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
				upd,
			}
		}
	}

	return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
}

func (h *Hub) handleSessionClose(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, handle, errEnv := h.lookupHandle(msg)
	if errEnv != nil {
		return []protocol.InnerEnvelope{*errEnv}
	}
	if err := handle.Close(ctx); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, mapAgentError(err), err.Error(), nil)}
	}
	var closedSummary *protocol.SessionSummary
	h.mu.Lock()
	if ms, exists := h.sessions[sessionID]; exists {
		ms.summary.State = protocol.SessionStateClosed
		ms.summary.PendingReviewID = nil
		ms.summary.PendingUIRequestID = nil
		ms.summary.UpdatedAt = h.now().UnixMilli()
		if sf := extractSessionFile(ms.handle); sf != "" {
			ms.sessionFile = sf
		}
		summaryCopy := ms.summary
		createdAt := ms.createdAt
		clientKey := cloneStrPtr(ms.clientSessionKey)
		sessionFile := ms.sessionFile
		delete(h.sessions, sessionID)
		h.mu.Unlock()

		h.persistSessionSummary(ctx, summaryCopy, createdAt, clientKey, sessionFile)
		summaryCopy.Resumable = h.isSessionFileResumable(sessionFile, summaryCopy.Cwd, summaryCopy.IsScratchpad)
		closedSummary = &summaryCopy
	} else {
		h.mu.Unlock()
	}

	h.recordAudit(ctx, deviceID, "session.close", sessionID, "ok", "")
	h.syncSleepGuard()
	out := []protocol.InnerEnvelope{
		h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{ReplyTo: msg.ID}),
	}
	if closedSummary != nil {
		upd := h.mustEnvelope(protocol.TypeSessionUpdated, &sessionID, *closedSummary)
		h.broadcastOnline(upd)
		out = append(out, upd)
	}
	return out
}

func (h *Hub) handleReviewFetch(ctx context.Context, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	if h.adapter == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, "plannotator adapter is not configured", nil)}
	}
	var req protocol.ReviewFetchPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}

	detail, err := h.adapter.FetchPlan(ctx, req.ReviewID, msg.ID)
	if err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, mapReviewError(err), err.Error(), nil)}
	}
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeReviewDetail, nil, detail)}
}

func (h *Hub) handleReviewApprove(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	if h.adapter == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, "plannotator adapter is not configured", nil)}
	}
	var req protocol.ReviewApprovePayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}

	if err := h.adapter.Approve(ctx, req); err != nil {
		code := mapReviewError(err)
		h.recordAudit(ctx, deviceID, "review.approve", req.ReviewID, "error", string(code))
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, code, err.Error(), nil)}
	}

	h.recordAudit(ctx, deviceID, "review.approve", req.ReviewID, "ok", "")
	ackData := mustMarshalJSON(map[string]any{"reviewId": req.ReviewID, "decision": "approved"})
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, nil, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    ackData,
	})}
}

func (h *Hub) handleReviewDeny(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	if h.adapter == nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, "plannotator adapter is not configured", nil)}
	}
	var req protocol.ReviewDenyPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, protocol.ErrReviewAdapterFailed, err.Error(), nil)}
	}

	if err := h.adapter.Deny(ctx, req); err != nil {
		code := mapReviewError(err)
		h.recordAudit(ctx, deviceID, "review.deny", req.ReviewID, "error", string(code))
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, msg.SessionID, code, err.Error(), nil)}
	}

	h.recordAudit(ctx, deviceID, "review.deny", req.ReviewID, "ok", fmt.Sprintf("comments=%d answers=%d", len(req.Comments), len(req.Answers)))
	ackData := mustMarshalJSON(map[string]any{"reviewId": req.ReviewID, "decision": "denied"})
	return []protocol.InnerEnvelope{h.mustEnvelope(protocol.TypeAck, nil, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    ackData,
	})}
}

func (h *Hub) consumeWatcherEvents(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-h.stopCh:
			return
		case ev, ok := <-h.watcher.Events():
			if !ok {
				return
			}
			h.handleWatcherEvent(ctx, ev)
		}
	}
}

func (h *Hub) handleWatcherEvent(ctx context.Context, ev plannotator.WatcherEvent) {
	switch ev.Kind {
	case plannotator.WatcherEventOpened:
		review := ev.Review
		var updatedSummary *protocol.SessionSummary
		if review.SessionID != nil {
			h.mu.Lock()
			if ms, exists := h.sessions[*review.SessionID]; exists {
				revID := review.ReviewID
				ms.pendingReviewID = &revID
				ms.summary.PendingReviewID = &revID
				if ms.summary.State != "closed" {
					ms.summary.State = "waiting_review"
				}
				ms.summary.UpdatedAt = h.now().UnixMilli()
				cp := ms.summary
				updatedSummary = &cp
				h.persistSessionSummary(ctx, cp, ms.createdAt, ms.clientSessionKey, ms.sessionFile)
			}
			h.mu.Unlock()
		}

		// 无论关联会话还是独立跨 Agent 审批，都立即更新防休眠断言并向在线设备广播。
		h.syncSleepGuard()
		openedPayload := review.ToOpenedPayload()
		h.broadcastOnline(h.mustEnvelope(protocol.TypePlannotatorOpened, openedPayload.SessionID, openedPayload))
		if updatedSummary != nil {
			sid := updatedSummary.SessionID
			h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, *updatedSummary))
		}

		// Plannotator 待审批是最核心锁屏唤醒节点，始终经去重后触发脱敏 APNs（含 sessionId == nil 独立审批）。
		if h.push != nil {
			if _, err := h.push.NotifyPlannotatorOpened(ctx, review.ProjectName, review.SessionID, review.ReviewID); err != nil {
				h.logger.Warn("notify plannotator_opened failed", "reviewId", review.ReviewID, "err", err)
			}
		}

	case plannotator.WatcherEventClosed:
		review := ev.Review
		if h.adapter != nil {
			h.adapter.ClearCache(review.ReviewID)
		}

		var updatedSummary *protocol.SessionSummary
		if review.SessionID != nil {
			h.mu.Lock()
			if ms, exists := h.sessions[*review.SessionID]; exists {
				if ms.pendingReviewID != nil && *ms.pendingReviewID == review.ReviewID {
					ms.pendingReviewID = nil
					ms.summary.PendingReviewID = nil
					if ms.summary.State == "waiting_review" {
						ms.summary.State = "running"
					}
					ms.summary.UpdatedAt = ev.ClosedAt
					cp := ms.summary
					updatedSummary = &cp
					h.persistSessionSummary(ctx, cp, ms.createdAt, ms.clientSessionKey, ms.sessionFile)
				}
			}
			h.mu.Unlock()
		}

		h.syncSleepGuard()
		closedPayload := protocol.PlannotatorClosedPayload{
			ReviewID:  review.ReviewID,
			SessionID: cloneStrPtr(review.SessionID),
			ClosedAt:  ev.ClosedAt,
		}
		h.broadcastOnline(h.mustEnvelope(protocol.TypePlannotatorClosed, closedPayload.SessionID, closedPayload))
		if updatedSummary != nil {
			sid := updatedSummary.SessionID
			h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, *updatedSummary))
		}
	}
}

func (h *Hub) consumeSessionEvents(sessionID string, handle agent.SessionHandle) {
	for {
		select {
		case <-h.stopCh:
			return
		case ev, ok := <-handle.Events():
			if !ok {
				return
			}
			h.handleAgentEvent(sessionID, ev)
		}
	}
}

func (h *Hub) handleAgentEvent(sessionID string, ev agent.NormalizedEvent) {
	ctx := context.Background()

	switch ev.Kind {
	case agent.EventKindSessionEvent:
		if ev.SessionEvent == nil {
			return
		}
		if h.store != nil {
			if err := h.store.AppendSessionEvent(ctx, store.SessionEventRecord{
				SessionID: sessionID,
				Seq:       ev.SessionEvent.Seq,
				Kind:      ev.SessionEvent.Kind,
				TurnID:    ev.SessionEvent.TurnID,
				DataJSON:  string(ev.SessionEvent.Data),
				TS:        ev.TS,
			}); err != nil {
				h.logger.Warn("persist session event failed", "sessionId", sessionID, "seq", ev.SessionEvent.Seq, "err", err)
			}
		}

		var (
			projectName       string
			turnDur           time.Duration
			triggerDone       bool
			triggerErr        bool
			refreshGitMinGap  time.Duration
			shouldRefreshGit  bool
			derivedTitle      string
			titleSummary      protocol.SessionSummary
			titleCreatedAt    int64
			titleClientKey    *string
			titleSessionFile  string
			shouldNotifyTitle bool
		)
		h.mu.Lock()
		if ms, exists := h.sessions[sessionID]; exists {
			if ev.SessionEvent.Seq > ms.summary.LatestSeq {
				ms.summary.LatestSeq = ev.SessionEvent.Seq
			}
			ms.summary.UpdatedAt = ev.TS
			projectName = ms.summary.ProjectName

			switch ev.SessionEvent.Kind {
			case "user_message":
				if agent.IsDefaultSessionTitle(ms.summary.Title, ms.summary.ProjectName, ms.summary.IsScratchpad) {
					var userPayload struct {
						Text string `json:"text"`
					}
					if err := json.Unmarshal(ev.SessionEvent.Data, &userPayload); err == nil {
						if derived := agent.DeriveTitleFromPrompt(userPayload.Text); derived != "" {
							ms.summary.Title = derived
							derivedTitle = derived
							titleSummary = ms.summary
							titleCreatedAt = ms.createdAt
							titleClientKey = cloneStrPtr(ms.clientSessionKey)
							titleSessionFile = ms.sessionFile
							shouldNotifyTitle = true
						}
					}
				}
			case "turn_start":
				ms.turnStartedAt = h.now()
				ms.hasActiveTurn = true
			case "turn_end":
				if ms.hasActiveTurn {
					turnDur = h.now().Sub(ms.turnStartedAt)
					ms.hasActiveTurn = false
				}
				shouldRefreshGit = true
				refreshGitMinGap = 0
				var turnEnd struct {
					StopReason string `json:"stopReason"`
				}
				if err := json.Unmarshal(ev.SessionEvent.Data, &turnEnd); err == nil && turnEnd.StopReason == "error" {
					triggerErr = true
				} else {
					triggerDone = true
				}
			case "tool_end":
				shouldRefreshGit = true
				refreshGitMinGap = toolEndGitThrottle
			case "agent_error":
				ms.hasActiveTurn = false
				triggerErr = true
			}
		}
		h.mu.Unlock()

		sid := sessionID
		h.broadcastSessionSubscribers(sessionID, h.mustEnvelope(protocol.TypeSessionEvent, &sid, *ev.SessionEvent))

		if shouldNotifyTitle && derivedTitle != "" {
			h.persistSessionSummary(ctx, titleSummary, titleCreatedAt, titleClientKey, titleSessionFile)
			h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, titleSummary))
		}

		if shouldRefreshGit {
			h.scheduleGitStatusRefresh(sessionID, refreshGitMinGap)
		}

		// 离线时针对长任务结束或异常报错触发脱敏 APNs 提醒。
		if (triggerDone || triggerErr) && h.push != nil && !h.HasOnlineDevice() {
			if _, err := h.push.NotifyTaskFinished(ctx, projectName, sessionID, triggerErr, turnDur); err != nil {
				h.logger.Warn("notify task finished failed", "sessionId", sessionID, "err", err)
			}
		}

	case agent.EventKindUIRequest:
		if ev.UIRequest == nil {
			return
		}
		var projectName string
		h.mu.Lock()
		if ms, exists := h.sessions[sessionID]; exists {
			reqID := ev.UIRequest.RequestID
			ms.pendingUIRequest = cloneUIRequestPtr(ev.UIRequest)
			ms.summary.PendingUIRequestID = &reqID
			ms.summary.State = "waiting_ui"
			ms.summary.UpdatedAt = ev.TS
			projectName = ms.summary.ProjectName
			h.persistSessionSummary(ctx, ms.summary, ms.createdAt, ms.clientSessionKey, ms.sessionFile)
		}
		h.mu.Unlock()

		h.syncSleepGuard()
		sid := sessionID
		h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUIRequest, &sid, *ev.UIRequest))

		// 仅当无在线移动设备时触发脱敏推送唤醒，避免手机正盯着对话流时重复弹通知。
		if h.push != nil && !h.HasOnlineDevice() {
			if _, err := h.push.NotifyUIRequest(ctx, projectName, sessionID, ev.UIRequest.RequestID); err != nil {
				h.logger.Warn("notify ui_request failed", "sessionId", sessionID, "requestId", ev.UIRequest.RequestID, "err", err)
			}
		}

	case agent.EventKindSessionUpdated:
		if ev.Summary == nil {
			return
		}
		var (
			createdAt   int64
			clientKey   *string
			sessionFile string
			shouldSave  bool
		)
		h.mu.Lock()
		summary := *ev.Summary
		if ms, exists := h.sessions[sessionID]; exists {
			if agent.IsDefaultSessionTitle(summary.Title, summary.ProjectName, summary.IsScratchpad) &&
				!agent.IsDefaultSessionTitle(ms.summary.Title, ms.summary.ProjectName, ms.summary.IsScratchpad) {
				summary.Title = ms.summary.Title
			}
			if ms.pendingReviewID != nil && summary.State != protocol.SessionStateClosed {
				revID := *ms.pendingReviewID
				summary.PendingReviewID = &revID
				summary.State = "waiting_review"
			}
			if summary.GitStatus == nil && ms.summary.GitStatus != nil {
				prev := *ms.summary.GitStatus
				summary.GitStatus = &prev
			}
			if summary.PendingUIRequestID == nil || summary.State == protocol.SessionStateClosed {
				ms.pendingUIRequest = nil
			}
			if sf := strings.TrimSpace(ev.SessionFile); sf != "" {
				ms.sessionFile = sf
			} else if sf := extractSessionFile(ms.handle); sf != "" {
				ms.sessionFile = sf
			}
			sessionFile = ms.sessionFile
			createdAt = ms.createdAt
			clientKey = cloneStrPtr(ms.clientSessionKey)
			shouldSave = true
			if summary.State == protocol.SessionStateClosed {
				summary.PendingReviewID = nil
				summary.PendingUIRequestID = nil
				delete(h.sessions, sessionID)
			} else {
				ms.summary = summary
			}
		}
		h.mu.Unlock()

		if shouldSave {
			h.persistSessionSummary(ctx, summary, createdAt, clientKey, sessionFile)
			if summary.State == protocol.SessionStateClosed {
				summary.Resumable = h.isSessionFileResumable(sessionFile, summary.Cwd, summary.IsScratchpad)
			}
		}

		h.syncSleepGuard()
		sid := sessionID
		h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, summary))
	}
}

func (h *Hub) fetchGitStatusQuick(ctx context.Context, cwd string) *protocol.GitStatusSummary {
	if h.gitInspector == nil || strings.TrimSpace(cwd) == "" {
		return nil
	}
	callCtx, cancel := context.WithTimeout(ctx, gitStatusSyncTimeout)
	defer cancel()
	gs, err := h.gitInspector.Status(callCtx, cwd)
	if err != nil {
		h.logger.Debug("git status refresh skipped", "err", err)
		return nil
	}
	return gs
}

func (h *Hub) scheduleGitStatusRefresh(sessionID string, minInterval time.Duration) {
	if h.gitInspector == nil {
		return
	}
	now := h.now()
	h.mu.Lock()
	if h.closing {
		h.mu.Unlock()
		return
	}
	ms, exists := h.sessions[sessionID]
	if !exists || ms.summary.State == protocol.SessionStateClosed || ms.gitRefreshInFlight {
		h.mu.Unlock()
		return
	}
	if minInterval > 0 && !ms.lastGitRefreshAt.IsZero() && now.Sub(ms.lastGitRefreshAt) < minInterval {
		h.mu.Unlock()
		return
	}
	ms.gitRefreshInFlight = true
	cwd := ms.summary.Cwd
	h.wg.Add(1)
	h.mu.Unlock()

	go func() {
		defer h.wg.Done()
		callCtx, cancel := context.WithTimeout(context.Background(), gitStatusSyncTimeout)
		defer cancel()

		done := make(chan struct{})
		go func() {
			select {
			case <-h.stopCh:
				cancel()
			case <-done:
			}
		}()
		gs, err := h.gitInspector.Status(callCtx, cwd)
		close(done)

		var (
			changed bool
			updated protocol.SessionSummary
		)
		h.mu.Lock()
		if current, ok := h.sessions[sessionID]; ok {
			current.gitRefreshInFlight = false
			current.lastGitRefreshAt = h.now()
			if err == nil && gs != nil && gitStatusChanged(current.summary.GitStatus, gs) {
				cp := *gs
				current.summary.GitStatus = &cp
				updated = current.summary
				changed = true
			}
		}
		h.mu.Unlock()

		if changed {
			sid := sessionID
			h.broadcastOnline(h.mustEnvelope(protocol.TypeSessionUpdated, &sid, updated))
		}
	}()
}

func gitStatusChanged(prev, next *protocol.GitStatusSummary) bool {
	if prev == nil && next == nil {
		return false
	}
	if prev == nil || next == nil {
		return true
	}
	return prev.IsGitRepo != next.IsGitRepo ||
		prev.Branch != next.Branch ||
		prev.ChangedFiles != next.ChangedFiles ||
		prev.StagedFiles != next.StagedFiles ||
		prev.UnstagedFiles != next.UnstagedFiles ||
		prev.UntrackedFiles != next.UntrackedFiles ||
		prev.Additions != next.Additions ||
		prev.Deletions != next.Deletions
}

func (h *Hub) lookupHandle(msg protocol.InnerEnvelope) (string, agent.SessionHandle, *protocol.InnerEnvelope) {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		env := h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)
		return "", nil, &env
	}
	h.mu.RLock()
	ms, exists := h.sessions[sessionID]
	h.mu.RUnlock()
	if !exists || ms.handle == nil {
		env := h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)
		return "", nil, &env
	}
	return sessionID, ms.handle, nil
}

func (h *Hub) listSessionSummaries(ctx context.Context) []protocol.SessionSummary {
	h.mu.RLock()
	liveByID := make(map[string]protocol.SessionSummary, len(h.sessions))
	out := make([]protocol.SessionSummary, 0, len(h.sessions)+defaultHistoryLimit)
	for id, ms := range h.sessions {
		if ms.summary.State == protocol.SessionStateClosed {
			continue
		}
		liveByID[id] = ms.summary
		out = append(out, ms.summary)
	}
	h.mu.RUnlock()

	if h.store != nil {
		// 多取 len(liveByID) 条，确保过滤掉当前活跃会话后仍可保留最多 defaultHistoryLimit 条历史记录。
		records, err := h.store.ListRecentSessions(ctx, defaultHistoryLimit+len(liveByID))
		if err != nil {
			h.logger.Warn("list recent historical sessions failed", "err", err)
		} else {
			historyCount := 0
			for _, rec := range records {
				if _, isLive := liveByID[rec.SessionID]; isLive {
					continue
				}
				if historyCount >= defaultHistoryLimit {
					break
				}
				h.backfillLegacySessionTitle(ctx, &rec)
				out = append(out, h.closedSummaryFromRecord(rec))
				historyCount++
			}
		}
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

func (h *Hub) closedSummaryFromRecord(rec store.SessionRecord) protocol.SessionSummary {
	title := strings.TrimSpace(rec.Title)
	if agent.IsDefaultSessionTitle(title, rec.ProjectName, rec.IsScratchpad) {
		title = ""
	}
	return protocol.SessionSummary{
		SessionID:          rec.SessionID,
		Provider:           rec.Provider,
		Source:             rec.Source,
		Mode:               rec.Mode,
		Cwd:                rec.Cwd,
		WorktreePath:       cloneStrPtr(rec.WorktreePath),
		ProjectName:        rec.ProjectName,
		Title:              title,
		State:              protocol.SessionStateClosed,
		Model:              rec.Model,
		ThinkingLevel:      rec.ThinkingLevel,
		LatestSeq:          rec.LatestSeq,
		PendingReviewID:    nil,
		PendingUIRequestID: nil,
		IsScratchpad:       rec.IsScratchpad,
		Resumable:          h.isRecordResumable(rec),
		UpdatedAt:          rec.UpdatedAt,
	}
}

// backfillLegacySessionTitle 为存量 title 为空或退化为项目名的历史会话惰性补全标题并写回 SQLite，
// 确保每条历史会话仅回填一次，消除列表重复展示项目名的问题。
func (h *Hub) backfillLegacySessionTitle(ctx context.Context, rec *store.SessionRecord) {
	if h.store == nil || rec == nil {
		return
	}
	if !agent.IsDefaultSessionTitle(rec.Title, rec.ProjectName, rec.IsScratchpad) {
		return
	}
	var derived string
	if firstPrompt, err := h.store.FindFirstUserMessageText(ctx, rec.SessionID); err == nil && firstPrompt != "" {
		derived = agent.DeriveTitleFromPrompt(firstPrompt)
	}
	if derived == "" && h.isRecordResumable(*rec) {
		if canonicalPath, err := agent.ValidateResumeSessionFile(rec.SessionFile, h.allowedRoots, h.effectivePiSessionsDir()); err == nil {
			derived = agent.ExtractTitleFromSessionFile(canonicalPath)
		}
	}
	if derived == "" || agent.IsDefaultSessionTitle(derived, rec.ProjectName, rec.IsScratchpad) {
		return
	}
	rec.Title = derived
	if err := h.store.UpdateSessionTitle(ctx, rec.SessionID, derived); err != nil {
		h.logger.Debug("persist backfilled session title failed", "sessionId", rec.SessionID, "err", err)
	}
}

func (h *Hub) isRecordResumable(rec store.SessionRecord) bool {
	return h.isSessionFileResumable(rec.SessionFile, rec.Cwd, rec.IsScratchpad)
}

func (h *Hub) isSessionFileResumable(sessionFile, cwd string, isScratchpad bool) bool {
	if strings.TrimSpace(sessionFile) == "" {
		return false
	}
	if _, err := agent.ValidateResumeSessionFile(sessionFile, h.allowedRoots, h.effectivePiSessionsDir()); err != nil {
		return false
	}
	if isScratchpad {
		trimmedCwd := strings.TrimSpace(cwd)
		if trimmedCwd == "" {
			return false
		}
		return !agent.IsSensitivePath(trimmedCwd)
	}
	if _, err := agent.ValidateAllowedDir(cwd, h.allowedRoots); err != nil {
		return false
	}
	return true
}

func extractSessionFile(handle agent.SessionHandle) string {
	if handle == nil {
		return ""
	}
	if p, ok := handle.(agent.SessionFileProvider); ok {
		return strings.TrimSpace(p.SessionFile())
	}
	return ""
}

func (h *Hub) listActiveReviews() []protocol.PlannotatorOpenedPayload {
	if h.watcher == nil {
		return []protocol.PlannotatorOpenedPayload{}
	}
	active := h.watcher.ListActive()
	out := make([]protocol.PlannotatorOpenedPayload, 0, len(active))
	for _, r := range active {
		out = append(out, r.ToOpenedPayload())
	}
	return out
}

type activeUIRequestItem struct {
	sessionID string
	payload   protocol.SessionUIRequestPayload
}

func (h *Hub) listActiveUIRequests() []activeUIRequestItem {
	h.mu.RLock()
	out := make([]activeUIRequestItem, 0)
	for sid, ms := range h.sessions {
		if ms.summary.State == "closed" || ms.pendingUIRequest == nil {
			continue
		}
		out = append(out, activeUIRequestItem{
			sessionID: sid,
			payload:   *cloneUIRequestPtr(ms.pendingUIRequest),
		})
	}
	h.mu.RUnlock()

	sort.Slice(out, func(i, j int) bool {
		return out[i].sessionID < out[j].sessionID
	})
	return out
}

func cloneUIRequestPtr(p *protocol.SessionUIRequestPayload) *protocol.SessionUIRequestPayload {
	if p == nil {
		return nil
	}
	cp := *p
	if p.Options != nil {
		cp.Options = make([]protocol.UIOption, len(p.Options))
		copy(cp.Options, p.Options)
	}
	return &cp
}

func (h *Hub) activeWorkCount() int {
	h.mu.RLock()
	count := 0
	for _, ms := range h.sessions {
		switch ms.summary.State {
		case "running", "waiting_review", "waiting_ui":
			count++
		}
	}
	h.mu.RUnlock()

	// 活跃待审 Plannotator（含独立跨 Agent 审批）同样计入活跃工作，防止电脑在等人审批期间休眠。
	if h.watcher != nil {
		count += h.watcher.ActiveCount()
	}
	return count
}

func (h *Hub) syncSleepGuard() {
	if h.sleepGuard == nil {
		return
	}
	if err := h.sleepGuard.SetActiveCount(h.activeWorkCount()); err != nil {
		h.logger.Warn("update sleep guard failed", "err", err)
	}
}

func (h *Hub) broadcastOnline(env protocol.InnerEnvelope) {
	h.mu.RLock()
	fn := h.broadcaster
	if fn == nil || len(h.onlineDevices) == 0 {
		h.mu.RUnlock()
		return
	}
	targets := make([]string, 0, len(h.onlineDevices))
	for devID := range h.onlineDevices {
		targets = append(targets, devID)
	}
	h.mu.RUnlock()

	for _, devID := range targets {
		fn(devID, env)
	}
}

func (h *Hub) broadcastSessionSubscribers(sessionID string, env protocol.InnerEnvelope) {
	h.mu.RLock()
	fn := h.broadcaster
	ms, exists := h.sessions[sessionID]
	if fn == nil || !exists || len(ms.subscribers) == 0 {
		h.mu.RUnlock()
		return
	}
	targets := make([]string, 0, len(ms.subscribers))
	for devID := range ms.subscribers {
		if _, online := h.onlineDevices[devID]; online {
			targets = append(targets, devID)
		}
	}
	h.mu.RUnlock()

	for _, devID := range targets {
		fn(devID, env)
	}
}

func (h *Hub) persistSessionSummary(ctx context.Context, s protocol.SessionSummary, createdAt int64, clientSessionKey *string, sessionFile string) {
	if h.store == nil {
		return
	}
	if err := h.store.UpsertSession(ctx, store.SessionRecord{
		SessionID:          s.SessionID,
		Provider:           s.Provider,
		Source:             s.Source,
		Mode:               s.Mode,
		Cwd:                s.Cwd,
		WorktreePath:       s.WorktreePath,
		ProjectName:        s.ProjectName,
		Title:              s.Title,
		State:              s.State,
		Model:              s.Model,
		ThinkingLevel:      s.ThinkingLevel,
		LatestSeq:          s.LatestSeq,
		PendingReviewID:    s.PendingReviewID,
		PendingUIRequestID: s.PendingUIRequestID,
		ClientSessionKey:   cloneStrPtr(clientSessionKey),
		IsScratchpad:       s.IsScratchpad,
		SessionFile:        strings.TrimSpace(sessionFile),
		CreatedAt:          createdAt,
		UpdatedAt:          s.UpdatedAt,
	}); err != nil {
		h.logger.Warn("persist session summary failed", "sessionId", s.SessionID, "err", err)
	}
}

func (h *Hub) recordAudit(ctx context.Context, actor, action, target, result, detail string) {
	if h.store == nil {
		return
	}
	if strings.TrimSpace(actor) == "" {
		actor = "system"
	}
	if err := h.store.AppendAuditLog(ctx, store.AuditLogEntry{
		TS:     h.now().UnixMilli(),
		Actor:  actor,
		Action: action,
		Target: target,
		Result: result,
		Detail: detail,
	}); err != nil {
		h.logger.Warn("append audit log failed", "action", action, "err", err)
	}
}

func (h *Hub) mustEnvelope(msgType protocol.MessageType, sessionID *string, payload any) protocol.InnerEnvelope {
	env, err := protocol.NewInnerEnvelope(
		"evt_"+strings.ReplaceAll(uuid.NewString(), "-", "")[:12],
		msgType,
		cloneStrPtr(sessionID),
		h.now().UnixMilli(),
		payload,
	)
	if err != nil {
		panic(fmt.Sprintf("hub: failed to build inner envelope %q: %v", msgType, err))
	}
	return env
}

func (h *Hub) errorEnvelope(replyTo string, sessionID *string, code protocol.ErrorCode, message string, details map[string]any) protocol.InnerEnvelope {
	return h.mustEnvelope(protocol.TypeError, sessionID, protocol.ErrorPayload{
		ReplyTo: replyTo,
		Code:    code,
		Message: message,
		Details: details,
	})
}

func requireSessionID(msg protocol.InnerEnvelope) (string, bool) {
	if msg.SessionID == nil {
		return "", false
	}
	trimmed := strings.TrimSpace(*msg.SessionID)
	if trimmed == "" {
		return "", false
	}
	return trimmed, true
}

func mapAgentError(err error) protocol.ErrorCode {
	switch {
	case errors.Is(err, agent.ErrCwdNotAllowed):
		return protocol.ErrCwdNotAllowed
	case errors.Is(err, agent.ErrSessionBusy):
		return protocol.ErrSessionBusy
	case errors.Is(err, agent.ErrSessionNotFound), errors.Is(err, agent.ErrSessionClosed):
		return protocol.ErrSessionNotFound
	case errors.Is(err, agent.ErrUIRequestExpired):
		return protocol.ErrUIRequestExpired
	default:
		return protocol.ErrPiStartFailed
	}
}

func mapReviewError(err error) protocol.ErrorCode {
	switch {
	case errors.Is(err, plannotator.ErrReviewNotFound):
		return protocol.ErrReviewNotFound
	case errors.Is(err, plannotator.ErrReviewStale):
		return protocol.ErrReviewStale
	default:
		return protocol.ErrReviewAdapterFailed
	}
}

func cloneStrPtr(p *string) *string {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func mustMarshalJSON(v any) json.RawMessage {
	raw, err := json.Marshal(v)
	if err != nil {
		panic(fmt.Sprintf("hub: marshal static json payload failed: %v", err))
	}
	return raw
}
