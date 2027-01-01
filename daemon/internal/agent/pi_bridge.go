package agent

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	// ProviderKindPiBridge 为终端 pi-extension 桥接 Provider 的协议标识。
	ProviderKindPiBridge = "pi-bridge"
	// BridgeSecretHeader 为本机回环 Bridge 鉴权请求头（值来自 ~/.config/pipi/bridge.secret）。
	// #nosec G101 -- 请求头名称常量，非硬编码密钥
	BridgeSecretHeader = "X-Pipi-Bridge-Secret"
	// BridgeWSPath 为本机终端扩展连接 pipid 的 WebSocket 路径。
	BridgeWSPath = "/v1/bridge/ws"

	defaultBridgeReadLimit       = 4 << 20 // 4 MiB，与中继和客户端帧上限保持一致
	defaultBridgeWriteTimeout    = 5 * time.Second
	defaultBridgeDisconnectGrace = 10 * time.Second
	defaultBridgeHeaderTimeout   = 5 * time.Second
)

// BridgeSessionLookupResult 表示根据 clientSessionKey 从持久化存储恢复的会话标识、游标与已保存标题。
type BridgeSessionLookupResult struct {
	SessionID    string
	LatestSeq    uint64
	Title        string
	IsScratchpad bool
}

// BridgePlannotatorOpened 描述 pi-extension 经本机 Bridge 上报的 @plannotator/pi-extension 审阅开启事件。
type BridgePlannotatorOpened struct {
	ReviewID  string
	Action    string
	URL       string
	Cwd       string
	Project   string
	Title     string
	SessionID string
	PID       int
	OpenedAt  int64
}

// PiBridgeOptions 配置本机终端 PiBridgeProvider。
type PiBridgeOptions struct {
	ListenAddr          string
	Secret              string
	DisconnectGrace     time.Duration
	Now                 func() time.Time
	Logger              *slog.Logger
	LookupSession       func(ctx context.Context, clientSessionKey string) (*BridgeSessionLookupResult, error)
	OnSessionAttach     func(handle SessionHandle, clientSessionKey string)
	OnActiveCount       func(activeCount int)
	OnPlannotatorOpened func(ctx context.Context, ownerID string, ev BridgePlannotatorOpened) error
	OnPlannotatorClosed func(ownerID, reviewID string)
	OnConnectionClosed  func(ownerID string)
}

// PiBridgeProvider 仅监听本机回环地址（127.0.0.1），通过 0600 bridge.secret 鉴权，
// 接收工位终端 pi-extension 的实时会话上报、Plannotator 审阅事件与反向控制指令（M2-02 / M3，PROTOCOL.md §5）。
type PiBridgeProvider struct {
	listenAddr          string
	secret              []byte
	disconnectGrace     time.Duration
	now                 func() time.Time
	logger              *slog.Logger
	lookupSession       func(ctx context.Context, clientSessionKey string) (*BridgeSessionLookupResult, error)
	onSessionAttach     func(handle SessionHandle, clientSessionKey string)
	onActiveCount       func(activeCount int)
	onPlannotatorOpened func(ctx context.Context, ownerID string, ev BridgePlannotatorOpened) error
	onPlannotatorClosed func(ownerID, reviewID string)
	onConnectionClosed  func(ownerID string)

	connSeq    atomic.Uint64
	mu         sync.RWMutex
	listener   net.Listener
	server     *http.Server
	started    bool
	closed     bool
	byID       map[string]*piBridgeSession
	byClientID map[string]*piBridgeSession
}

var (
	_ Provider                    = (*PiBridgeProvider)(nil)
	_ SessionHandle               = (*piBridgeSession)(nil)
	_ SessionFileProvider         = (*piBridgeSession)(nil)
	_ SessionTitleUpdater         = (*piBridgeSession)(nil)
	_ SessionCapabilitiesProvider = (*piBridgeSession)(nil)
)

// NewPiBridgeProvider 构造 PiBridgeProvider 并严格校验监听地址必须为本机回环地址。
func NewPiBridgeProvider(opts PiBridgeOptions) (*PiBridgeProvider, error) {
	addr := strings.TrimSpace(opts.ListenAddr)
	if err := validateLoopbackListenAddr(addr); err != nil {
		return nil, err
	}
	secret := strings.TrimSpace(opts.Secret)
	if secret == "" {
		return nil, errors.New("pi-bridge: bridge secret must be non-empty")
	}
	if opts.DisconnectGrace <= 0 {
		opts.DisconnectGrace = defaultBridgeDisconnectGrace
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	return &PiBridgeProvider{
		listenAddr:          addr,
		secret:              []byte(secret),
		disconnectGrace:     opts.DisconnectGrace,
		now:                 opts.Now,
		logger:              opts.Logger,
		lookupSession:       opts.LookupSession,
		onSessionAttach:     opts.OnSessionAttach,
		onActiveCount:       opts.OnActiveCount,
		onPlannotatorOpened: opts.OnPlannotatorOpened,
		onPlannotatorClosed: opts.OnPlannotatorClosed,
		onConnectionClosed:  opts.OnConnectionClosed,
		byID:                make(map[string]*piBridgeSession),
		byClientID:          make(map[string]*piBridgeSession),
	}, nil
}

// Kind 返回该 Provider 的协议标识 "pi-bridge"。
func (p *PiBridgeProvider) Kind() string {
	return ProviderKindPiBridge
}

// Start 不支持从手机端主动拉起终端桥接会话（终端会话由工位 pi-extension 反向注册）。
func (p *PiBridgeProvider) Start(_ context.Context, _ SessionSpec) (SessionHandle, error) {
	return nil, errors.New("pi-bridge: terminal sessions are initiated by pi-extension, not session.create")
}

// ListActive 返回当前所有活跃的终端桥接会话摘要快照。
func (p *PiBridgeProvider) ListActive() []protocol.SessionSummary {
	p.mu.RLock()
	defer p.mu.RUnlock()
	out := make([]protocol.SessionSummary, 0, len(p.byID))
	for _, s := range p.byID {
		out = append(out, s.Summary())
	}
	return out
}

// Addr 返回实际监听的本机回环地址（端口为 0 时可用于测试读取系统分配端口）。
func (p *PiBridgeProvider) Addr() string {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.listener != nil {
		return p.listener.Addr().String()
	}
	return p.listenAddr
}

// ListenAndServe 启动本机回环 HTTP/WS Bridge 监听，直到 ctx 取消或 Close 被调用。
func (p *PiBridgeProvider) ListenAndServe(ctx context.Context) error {
	ln, err := p.StartListening()
	if err != nil {
		return err
	}
	return p.serve(ctx, ln)
}

// StartListening 仅完成本机回环端口绑定，便于调用方在服务循环启动前立刻获取监听地址。
func (p *PiBridgeProvider) StartListening() (net.Listener, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil, errors.New("pi-bridge: provider is closed")
	}
	if p.listener != nil {
		return p.listener, nil
	}
	ln, err := net.Listen("tcp", p.listenAddr)
	if err != nil {
		return nil, fmt.Errorf("pi-bridge listen %q: %w", p.listenAddr, err)
	}
	p.listener = ln
	return ln, nil
}

// Serve 在已绑定的监听器上运行 Bridge WebSocket 服务，直到 ctx 取消或 Close 被调用。
func (p *PiBridgeProvider) Serve(ctx context.Context) error {
	p.mu.RLock()
	ln := p.listener
	p.mu.RUnlock()
	if ln == nil {
		var err error
		ln, err = p.StartListening()
		if err != nil {
			return err
		}
	}
	return p.serve(ctx, ln)
}

func (p *PiBridgeProvider) serve(ctx context.Context, ln net.Listener) error {
	mux := http.NewServeMux()
	mux.HandleFunc(BridgeWSPath, p.handleBridgeWS)

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: defaultBridgeHeaderTimeout,
	}

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		if closeErr := ln.Close(); closeErr != nil {
			p.logger.Debug("close bridge listener on already-closed provider", "err", closeErr)
		}
		return nil
	}
	p.server = srv
	p.started = true
	p.mu.Unlock()

	p.logger.Info("pi-bridge listening on loopback", "addr", ln.Addr().String(), "path", BridgeWSPath)

	errCh := make(chan error, 1)
	go func() {
		errCh <- srv.Serve(ln)
	}()

	select {
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if closeErr := p.Close(shutdownCtx); closeErr != nil {
			p.logger.Debug("close bridge provider on ctx cancel", "err", closeErr)
		}
		if serveErr := <-errCh; serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			p.logger.Debug("bridge serve exited on ctx cancel", "err", serveErr)
		}
		return ctx.Err()
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
}

// Close 优雅关闭本机 Bridge 监听服务器并释放所有已连接的终端会话句柄（不终止终端 pi 进程）。
func (p *PiBridgeProvider) Close(ctx context.Context) error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	p.closed = true
	srv := p.server
	ln := p.listener
	sessions := make([]*piBridgeSession, 0, len(p.byID))
	for _, s := range p.byID {
		sessions = append(sessions, s)
	}
	p.mu.Unlock()

	var firstErr error
	if srv != nil {
		if err := srv.Shutdown(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
			firstErr = err
		}
	} else if ln != nil {
		if err := ln.Close(); err != nil && !errors.Is(err, net.ErrClosed) {
			firstErr = err
		}
	}

	for _, s := range sessions {
		if err := s.Close(ctx); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// bridgeInboundFrame 描述 pi-extension -> pipid 的本机 Bridge JSON 帧（PROTOCOL.md §5）。
type bridgeInboundFrame struct {
	Type string `json:"type"`

	// bridge.register 字段
	ClientSessionKey string `json:"clientSessionKey,omitempty"`
	PID              int    `json:"pid,omitempty"`
	Cwd              string `json:"cwd,omitempty"`
	Title            string `json:"title,omitempty"`
	Mode             string `json:"mode,omitempty"`
	Model            string `json:"model,omitempty"`
	ModelProvider    string `json:"modelProvider,omitempty"`
	ThinkingLevel    string `json:"thinkingLevel,omitempty"`
	State            string `json:"state,omitempty"`
	SessionFile      string `json:"sessionFile,omitempty"`

	// bridge.event 字段
	Kind              string                            `json:"kind,omitempty"`
	TurnID            string                            `json:"turnId,omitempty"`
	Data              json.RawMessage                   `json:"data,omitempty"`
	TS                int64                             `json:"ts,omitempty"`
	UIRequest         *protocol.SessionUIRequestPayload `json:"uiRequest,omitempty"`
	UIRequestResolved string                            `json:"uiRequestResolved,omitempty"`
	Usage             *protocol.UsageSummary            `json:"usage,omitempty"`
	Summary           *bridgeSessionMetadataUpdate      `json:"summary,omitempty"`
	Reason            string                            `json:"reason,omitempty"`

	// bridge.plannotator_opened / bridge.plannotator_closed 字段
	ReviewID  string `json:"reviewId,omitempty"`
	Action    string `json:"action,omitempty"`
	URL       string `json:"url,omitempty"`
	Project   string `json:"project,omitempty"`
	SessionID string `json:"sessionId,omitempty"`
	OpenedAt  int64  `json:"openedAt,omitempty"`
	Outcome   string `json:"outcome,omitempty"`
	ClosedAt  int64  `json:"closedAt,omitempty"`

	// bridge.command_result 字段
	RequestID string          `json:"requestId,omitempty"`
	OK        *bool           `json:"ok,omitempty"`
	Error     string          `json:"error,omitempty"`
}

type bridgeSessionMetadataUpdate struct {
	Title         string                 `json:"title,omitempty"`
	State         string                 `json:"state,omitempty"`
	Model         string                 `json:"model,omitempty"`
	ModelProvider string                 `json:"modelProvider,omitempty"`
	ThinkingLevel string                 `json:"thinkingLevel,omitempty"`
	Usage         *protocol.UsageSummary `json:"usage,omitempty"`
}

type bridgeRegisteredFrame struct {
	Type      string `json:"type"`
	SessionID string `json:"sessionId"`
	Reused    bool   `json:"reused"`
	LatestSeq uint64 `json:"latestSeq"`
}

type bridgeErrorFrame struct {
	Type    string `json:"type"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

type bridgeCommandFrame struct {
	Type       string                `json:"type"`
	RequestID  string                `json:"requestId,omitempty"`
	Action     string                `json:"action"`
	Text       string                `json:"text,omitempty"`
	UIResponse *bridgeUIResponseBody `json:"uiResponse,omitempty"`
	Provider   string                `json:"provider,omitempty"`
	ModelID    string                `json:"modelId,omitempty"`
	Level      string                `json:"level,omitempty"`
}

type bridgeCommandResult struct {
	ok    bool
	err   string
	data  json.RawMessage
}

type bridgeUIResponseBody struct {
	RequestID string `json:"requestId"`
	Cancelled bool   `json:"cancelled"`
	Value     any    `json:"value,omitempty"`
}

func (p *PiBridgeProvider) handleBridgeWS(w http.ResponseWriter, r *http.Request) {
	if !p.authorizeRequest(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true, // 本机 127.0.0.1 非浏览器客户端可能不带 Origin
	})
	if err != nil {
		p.logger.Debug("pi-bridge websocket accept failed", "err", err)
		return
	}
	conn.SetReadLimit(defaultBridgeReadLimit)

	p.serveConnection(r.Context(), conn)
}

func (p *PiBridgeProvider) authorizeRequest(r *http.Request) bool {
	got := strings.TrimSpace(r.Header.Get(BridgeSecretHeader))
	if got == "" {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(got), p.secret) == 1
}

func (p *PiBridgeProvider) serveConnection(ctx context.Context, conn *websocket.Conn) {
	defer func() {
		if closeErr := conn.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			p.logger.Debug("close bridge ws connection", "err", closeErr)
		}
	}()

	ownerID := fmt.Sprintf("bridge-conn-%d", p.connSeq.Add(1))
	var (
		sess         *piBridgeSession
		unregistered bool
	)

	defer func() {
		if p.onConnectionClosed != nil {
			p.onConnectionClosed(ownerID)
		}
		if sess != nil && !unregistered {
			sess.handleDisconnect(conn)
		}
	}()

	for {
		msgType, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if msgType != websocket.MessageText {
			continue
		}

		var frame bridgeInboundFrame
		if err := json.Unmarshal(data, &frame); err != nil {
			if writeErr := writeWSJSON(ctx, conn, bridgeErrorFrame{
				Type:    "bridge.error",
				Code:    "INVALID_JSON",
				Message: "invalid bridge json frame",
			}); writeErr != nil {
				p.logger.Debug("write invalid json bridge error", "err", writeErr)
			}
			continue
		}

		switch frame.Type {
		case "bridge.register":
			registeredSess, reused, regErr := p.registerOrReuse(ctx, conn, frame)
			if regErr != nil {
				if writeErr := writeWSJSON(ctx, conn, bridgeErrorFrame{
					Type:    "bridge.error",
					Code:    "REGISTER_FAILED",
					Message: regErr.Error(),
				}); writeErr != nil {
					p.logger.Debug("write register failed bridge error", "err", writeErr)
				}
				return
			}
			sess = registeredSess
			summary := sess.Summary()
			if err := sess.sendJSON(ctx, bridgeRegisteredFrame{
				Type:      "bridge.registered",
				SessionID: summary.SessionID,
				Reused:    reused,
				LatestSeq: summary.LatestSeq,
			}); err != nil {
				return
			}

		case "bridge.event":
			if sess == nil {
				if writeErr := writeWSJSON(ctx, conn, bridgeErrorFrame{
					Type:    "bridge.error",
					Code:    "NOT_REGISTERED",
					Message: "bridge.register must be sent before bridge.event",
				}); writeErr != nil {
					p.logger.Debug("write not registered bridge error", "err", writeErr)
				}
				continue
			}
			sess.handleInboundEvent(frame)

		case "bridge.command_result":
			if sess != nil {
				sess.handleCommandResult(frame)
			}

		case "bridge.unregister":
			if sess != nil {
				unregistered = true
				sess.markClosedAndRemove("unregistered")
			}
			return

		case "bridge.plannotator_opened":
			if p.onPlannotatorOpened != nil {
				ev := BridgePlannotatorOpened{
					ReviewID:  strings.TrimSpace(frame.ReviewID),
					Action:    strings.TrimSpace(frame.Action),
					URL:       strings.TrimSpace(frame.URL),
					Cwd:       strings.TrimSpace(frame.Cwd),
					Project:   strings.TrimSpace(frame.Project),
					Title:     strings.TrimSpace(frame.Title),
					SessionID: strings.TrimSpace(frame.SessionID),
					PID:       frame.PID,
					OpenedAt:  frame.OpenedAt,
				}
				if sess != nil {
					summary := sess.Summary()
					if ev.SessionID == "" {
						ev.SessionID = summary.SessionID
					}
					if ev.Cwd == "" {
						ev.Cwd = summary.Cwd
					}
					if ev.Project == "" {
						ev.Project = summary.ProjectName
					}
				}
				if regErr := p.onPlannotatorOpened(ctx, ownerID, ev); regErr != nil {
					p.logger.Warn("bridge plannotator registration rejected",
						"ownerId", ownerID,
						"reviewId", ev.ReviewID,
						"err", regErr,
					)
					errFrame := bridgeErrorFrame{
						Type:    "bridge.error",
						Code:    "PLANNOTATOR_REGISTER_FAILED",
						Message: regErr.Error(),
					}
					if sess != nil {
						if wErr := sess.sendJSON(ctx, errFrame); wErr != nil {
							p.logger.Debug("write plannotator register error via session", "err", wErr)
						}
					} else if wErr := writeWSJSON(ctx, conn, errFrame); wErr != nil {
						p.logger.Debug("write plannotator register error", "err", wErr)
					}
				}
			}

		case "bridge.plannotator_closed":
			if p.onPlannotatorClosed != nil && strings.TrimSpace(frame.ReviewID) != "" {
				p.onPlannotatorClosed(ownerID, strings.TrimSpace(frame.ReviewID))
			}

		case "bridge.ping":
			if sess != nil {
				if pongErr := sess.sendJSON(ctx, map[string]string{"type": "bridge.pong"}); pongErr != nil {
					p.logger.Debug("write bridge pong via session", "err", pongErr)
				}
			} else {
				if pongErr := writeWSJSON(ctx, conn, map[string]string{"type": "bridge.pong"}); pongErr != nil {
					p.logger.Debug("write bridge pong", "err", pongErr)
				}
			}
		}
	}
}

func (p *PiBridgeProvider) registerOrReuse(
	ctx context.Context,
	conn *websocket.Conn,
	frame bridgeInboundFrame,
) (*piBridgeSession, bool, error) {
	clientKey := strings.TrimSpace(frame.ClientSessionKey)
	if clientKey == "" {
		return nil, false, errors.New("clientSessionKey is required")
	}
	cwd := strings.TrimSpace(frame.Cwd)
	if cwd == "" {
		return nil, false, errors.New("cwd is required")
	}
	cleanCwd := filepath.Clean(cwd)
	projectName := filepath.Base(cleanCwd)
	title := strings.TrimSpace(frame.Title)
	if IsDefaultSessionTitle(title, projectName, false) {
		title = ""
	}
	mode := strings.TrimSpace(frame.Mode)
	if mode == "" {
		mode = protocol.SessionModeNormal
	}
	state := normalizeBridgeState(frame.State)
	nowMs := p.now().UnixMilli()

	// 1. 优先复用内存中仍在活跃的同一 clientSessionKey 会话（例如网络抖动或重连）。
	regProvider, regModel := splitLegacyModelRef(frame.Model, frame.ModelProvider)
	p.mu.Lock()
	if existing, ok := p.byClientID[clientKey]; ok {
		p.mu.Unlock()
		existing.rebindConnection(conn, frame.PID, cleanCwd, projectName, title, regModel, regProvider, frame.ThinkingLevel, state, frame.SessionFile, nowMs)
		p.notifyActiveCount()
		if p.onSessionAttach != nil {
			p.onSessionAttach(existing, clientKey)
		}
		return existing, true, nil
	}
	p.mu.Unlock()

	// 2. 查持久化存储（应对 pipid 重启后 pi-extension 自动重连，幂等复用原 sessionId 与 latest_seq）。
	var (
		sessionID string
		initSeq   uint64
		reused    bool
	)
	if p.lookupSession != nil {
		if found, err := p.lookupSession(ctx, clientKey); err == nil && found != nil && strings.TrimSpace(found.SessionID) != "" {
			sessionID = strings.TrimSpace(found.SessionID)
			initSeq = found.LatestSeq
			reused = true
			if title == "" && !IsDefaultSessionTitle(found.Title, projectName, found.IsScratchpad) {
				title = strings.TrimSpace(found.Title)
			}
		}
	}
	if sessionID == "" {
		sessionID = deriveBridgeSessionID(clientKey)
	}

	sess := &piBridgeSession{
		id:               sessionID,
		clientSessionKey: clientKey,
		provider:         p,
		conn:             conn,
		pid:              frame.PID,
		sessionFile:      strings.TrimSpace(frame.SessionFile),
		eventsCh:         make(chan NormalizedEvent, defaultEventChanCapacity),
		pendingUI:        make(map[string]struct{}),
		pendingCmd:       make(map[string]chan bridgeCommandResult),
		seq:              initSeq,
		summary: protocol.SessionSummary{
			SessionID:     sessionID,
			Provider:      ProviderKindPiBridge,
			Source:        protocol.SessionSourceTerminal,
			Mode:          mode,
			Cwd:           cleanCwd,
			ProjectName:   projectName,
			Title:         title,
			State:         state,
			Model:         regModel,
			ModelProvider: regProvider,
			ThinkingLevel: strings.TrimSpace(frame.ThinkingLevel),
			LatestSeq:     initSeq,
			UpdatedAt:     nowMs,
		},
	}

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, false, errors.New("pi-bridge provider is closed")
	}
	// 并发 double-check：若在 lookupSession 期间已有同 key 注册，直接复用。
	if existing, ok := p.byClientID[clientKey]; ok {
		p.mu.Unlock()
		existing.rebindConnection(conn, frame.PID, cleanCwd, projectName, title, regModel, regProvider, frame.ThinkingLevel, state, frame.SessionFile, nowMs)
		p.notifyActiveCount()
		if p.onSessionAttach != nil {
			p.onSessionAttach(existing, clientKey)
		}
		return existing, true, nil
	}
	p.byID[sessionID] = sess
	p.byClientID[clientKey] = sess
	p.mu.Unlock()

	p.notifyActiveCount()
	p.logger.Info("registered terminal pi-bridge session",
		"sessionId", sessionID,
		"cwd", cleanCwd,
		"pid", frame.PID,
		"reused", reused,
	)

	if p.onSessionAttach != nil {
		p.onSessionAttach(sess, clientKey)
	}
	return sess, reused, nil
}

func (p *PiBridgeProvider) removeSession(sessionID, clientKey string) {
	p.mu.Lock()
	delete(p.byID, sessionID)
	if cur, ok := p.byClientID[clientKey]; ok && cur.id == sessionID {
		delete(p.byClientID, clientKey)
	}
	p.mu.Unlock()
	p.notifyActiveCount()
}

func (p *PiBridgeProvider) notifyActiveCount() {
	if p.onActiveCount == nil {
		return
	}
	p.mu.RLock()
	active := 0
	for _, s := range p.byID {
		st := s.Summary().State
		if st == protocol.SessionStateRunning ||
			st == protocol.SessionStateWaitingReview ||
			st == protocol.SessionStateWaitingUI {
			active++
		}
	}
	p.mu.RUnlock()
	p.onActiveCount(active)
}

type piBridgeSession struct {
	id               string
	clientSessionKey string
	provider         *PiBridgeProvider

	writeMu sync.Mutex
	conn    *websocket.Conn

	stateMu       sync.Mutex
	pid           int
	sessionFile   string
	summary       protocol.SessionSummary
	pendingUI     map[string]struct{}
	seq           uint64
	closed        bool
	disconnectTmr *time.Timer

	emitMu       sync.RWMutex
	eventsClosed bool
	eventsCh     chan NormalizedEvent

	cmdSeq       atomic.Uint64
	pendingCmdMu sync.Mutex
	pendingCmd   map[string]chan bridgeCommandResult
}

func (s *piBridgeSession) ID() string {
	return s.id
}

func (s *piBridgeSession) SessionFile() string {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	return s.sessionFile
}

func (s *piBridgeSession) SetTitle(title string) {
	cleaned := NormalizeExplicitSessionTitle(title)
	if cleaned == "" {
		return
	}
	s.stateMu.Lock()
	s.summary.Title = cleaned
	s.stateMu.Unlock()
}

func (s *piBridgeSession) Events() <-chan NormalizedEvent {
	return s.eventsCh
}

func (s *piBridgeSession) Summary() protocol.SessionSummary {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	cp := s.summary
	if s.summary.Usage != nil {
		u := *s.summary.Usage
		cp.Usage = &u
	}
	if s.summary.PendingReviewID != nil {
		v := *s.summary.PendingReviewID
		cp.PendingReviewID = &v
	}
	if s.summary.PendingUIRequestID != nil {
		v := *s.summary.PendingUIRequestID
		cp.PendingUIRequestID = &v
	}
	return cp
}

func (s *piBridgeSession) rebindConnection(
	newConn *websocket.Conn,
	pid int,
	cwd, projectName, title, model, modelProvider, thinkingLevel, state, sessionFile string,
	nowMs int64,
) {
	s.writeMu.Lock()
	oldConn := s.conn
	s.conn = newConn
	s.writeMu.Unlock()

	if oldConn != nil && oldConn != newConn {
		if closeErr := oldConn.CloseNow(); closeErr != nil {
			s.provider.logger.Debug("close previous bridge conn on rebind", "sessionId", s.id, "err", closeErr)
		}
	}

	s.stateMu.Lock()
	if s.disconnectTmr != nil {
		s.disconnectTmr.Stop()
		s.disconnectTmr = nil
	}
	if pid > 0 {
		s.pid = pid
	}
	s.summary.Cwd = cwd
	s.summary.ProjectName = projectName
	if !IsDefaultSessionTitle(title, projectName, s.summary.IsScratchpad) {
		s.summary.Title = strings.TrimSpace(title)
	}
	if strings.TrimSpace(model) != "" {
		s.summary.Model = strings.TrimSpace(model)
	}
	if strings.TrimSpace(modelProvider) != "" {
		s.summary.ModelProvider = strings.TrimSpace(modelProvider)
	}
	if strings.TrimSpace(thinkingLevel) != "" {
		s.summary.ThinkingLevel = strings.TrimSpace(thinkingLevel)
	}
	if state != "" {
		s.summary.State = state
	}
	if sf := strings.TrimSpace(sessionFile); sf != "" {
		s.sessionFile = sf
	}
	s.summary.UpdatedAt = nowMs
	summaryCopy := s.summary
	s.stateMu.Unlock()

	s.emitSummary(summaryCopy, nowMs)
}

func (s *piBridgeSession) handleDisconnect(droppedConn *websocket.Conn) {
	s.writeMu.Lock()
	isCurrent := s.conn == droppedConn
	if isCurrent {
		s.conn = nil
	}
	s.writeMu.Unlock()

	if !isCurrent {
		return
	}
	s.failPendingCommands("bridge connection disconnected")

	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return
	}
	if s.disconnectTmr != nil {
		s.disconnectTmr.Stop()
	}
	grace := s.provider.disconnectGrace
	s.disconnectTmr = time.AfterFunc(grace, func() {
		s.writeMu.Lock()
		stillDisconnected := s.conn == nil
		s.writeMu.Unlock()
		if stillDisconnected {
			s.markClosedAndRemove("disconnect_timeout")
		}
	})
	s.stateMu.Unlock()
}

func (s *piBridgeSession) handleInboundEvent(frame bridgeInboundFrame) {
	nowMs := frame.TS
	if nowMs <= 0 {
		nowMs = s.provider.now().UnixMilli()
	}

	// 1. 处理阻塞型 UI 请求（过滤非阻塞通知类型）。
	if frame.UIRequest != nil {
		req := *frame.UIRequest
		if !isBlockingUIKind(req.Kind) || strings.TrimSpace(req.RequestID) == "" {
			return
		}
		if req.TimeoutMs <= 0 {
			req.TimeoutMs = defaultUITimeoutMs
		}

		s.stateMu.Lock()
		if s.closed {
			s.stateMu.Unlock()
			return
		}
		s.pendingUI[req.RequestID] = struct{}{}
		reqID := req.RequestID
		s.summary.PendingUIRequestID = &reqID
		s.summary.State = protocol.SessionStateWaitingUI
		s.summary.UpdatedAt = nowMs
		s.stateMu.Unlock()

		s.provider.notifyActiveCount()
		s.emit(NormalizedEvent{
			Kind:      EventKindUIRequest,
			SessionID: s.id,
			TS:        nowMs,
			UIRequest: &req,
		})
		return
	}

	// 1b. 处理终端侧已完成/取消的阻塞型 UI 请求，同步清除挂起状态并通知手机关闭弹窗。
	if resolvedID := strings.TrimSpace(frame.UIRequestResolved); resolvedID != "" {
		s.stateMu.Lock()
		if s.closed {
			s.stateMu.Unlock()
			return
		}
		delete(s.pendingUI, resolvedID)
		changed := false
		if s.summary.PendingUIRequestID != nil && *s.summary.PendingUIRequestID == resolvedID {
			s.summary.PendingUIRequestID = nil
			if s.summary.State == protocol.SessionStateWaitingUI {
				s.summary.State = protocol.SessionStateRunning
			}
			s.summary.UpdatedAt = nowMs
			changed = true
		}
		summaryCopy := s.summary
		s.stateMu.Unlock()

		if changed {
			s.provider.notifyActiveCount()
			s.emitSummary(summaryCopy, nowMs)
		}
		return
	}

	// 2. 处理元数据/状态同步事件。
	if frame.Summary != nil || frame.Kind == "session_state" {
		s.applyMetadataUpdate(frame, nowMs)
		if frame.Kind == "" || frame.Kind == "session_state" {
			return
		}
	}

	// 3. 标准化会话事件分配递增 seq 并同步会话状态。
	kind := strings.TrimSpace(frame.Kind)
	if kind == "" {
		return
	}
	data := frame.Data
	if len(data) == 0 {
		data = json.RawMessage(`{}`)
	}

	var (
		seq          uint64
		stateChanged bool
		summaryCopy  protocol.SessionSummary
	)
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return
	}
	s.seq++
	seq = s.seq
	s.summary.LatestSeq = seq
	s.summary.UpdatedAt = nowMs

	switch kind {
	case "turn_start":
		if s.summary.State != protocol.SessionStateRunning {
			s.summary.State = protocol.SessionStateRunning
			stateChanged = true
		}
	case "turn_end":
		if s.summary.State != protocol.SessionStateIdle {
			s.summary.State = protocol.SessionStateIdle
			stateChanged = true
		}
	case "agent_error":
		if s.summary.State != protocol.SessionStateError {
			s.summary.State = protocol.SessionStateError
			stateChanged = true
		}
	}
	if stateChanged {
		summaryCopy = s.summary
	}
	s.stateMu.Unlock()

	s.emit(NormalizedEvent{
		Kind:      EventKindSessionEvent,
		SessionID: s.id,
		TS:        nowMs,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:    seq,
			Kind:   kind,
			TurnID: frame.TurnID,
			Data:   data,
		},
	})

	if stateChanged {
		s.provider.notifyActiveCount()
		s.emitSummary(summaryCopy, nowMs)
	}
}

func (s *piBridgeSession) applyMetadataUpdate(frame bridgeInboundFrame, nowMs int64) {
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return
	}
	if frame.Summary != nil {
		if incomingTitle := strings.TrimSpace(frame.Summary.Title); !IsDefaultSessionTitle(incomingTitle, s.summary.ProjectName, s.summary.IsScratchpad) {
			s.summary.Title = incomingTitle
		}
		if strings.TrimSpace(frame.Summary.Model) != "" || strings.TrimSpace(frame.Summary.ModelProvider) != "" {
			prov, model := splitLegacyModelRef(frame.Summary.Model, frame.Summary.ModelProvider)
			if model != "" {
				s.summary.Model = model
			}
			if prov != "" {
				s.summary.ModelProvider = prov
			}
		}
		if strings.TrimSpace(frame.Summary.ThinkingLevel) != "" {
			s.summary.ThinkingLevel = strings.TrimSpace(frame.Summary.ThinkingLevel)
		}
		if strings.TrimSpace(frame.Summary.State) != "" {
			s.summary.State = normalizeBridgeState(frame.Summary.State)
		}
		if frame.Summary.Usage != nil {
			u := *frame.Summary.Usage
			s.summary.Usage = &u
		}
	}
	if frame.Usage != nil {
		u := *frame.Usage
		s.summary.Usage = &u
	}
	s.summary.UpdatedAt = nowMs
	summaryCopy := s.summary
	s.stateMu.Unlock()

	s.provider.notifyActiveCount()
	s.emitSummary(summaryCopy, nowMs)
}

func (s *piBridgeSession) Prompt(ctx context.Context, text string, _ []Attachment) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return ErrSessionClosed
	}
	if s.summary.State == protocol.SessionStateRunning {
		s.stateMu.Unlock()
		return ErrSessionBusy
	}
	s.stateMu.Unlock()

	if err := s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "prompt",
		Text:   text,
	}); err != nil {
		return err
	}

	nowMs := s.provider.now().UnixMilli()
	s.emitUserMessage(text, "prompt", nowMs)

	s.stateMu.Lock()
	s.summary.State = protocol.SessionStateRunning
	s.summary.UpdatedAt = nowMs
	summaryCopy := s.summary
	s.stateMu.Unlock()

	s.provider.notifyActiveCount()
	s.emitSummary(summaryCopy, nowMs)
	return nil
}

func (s *piBridgeSession) Steer(ctx context.Context, text string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	if err := s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "steer",
		Text:   text,
	}); err != nil {
		return err
	}
	s.emitUserMessage(text, "steer", s.provider.now().UnixMilli())
	return nil
}

func (s *piBridgeSession) FollowUp(ctx context.Context, text string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	if err := s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "follow_up",
		Text:   text,
	}); err != nil {
		return err
	}
	s.emitUserMessage(text, "follow_up", s.provider.now().UnixMilli())
	return nil
}

func (s *piBridgeSession) Abort(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "abort",
	})
}

func (s *piBridgeSession) RespondUI(ctx context.Context, resp UIResponse) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return ErrSessionClosed
	}
	if _, ok := s.pendingUI[resp.RequestID]; !ok {
		s.stateMu.Unlock()
		return ErrUIRequestExpired
	}
	delete(s.pendingUI, resp.RequestID)
	if s.summary.PendingUIRequestID != nil && *s.summary.PendingUIRequestID == resp.RequestID {
		s.summary.PendingUIRequestID = nil
		if s.summary.State == protocol.SessionStateWaitingUI {
			s.summary.State = protocol.SessionStateRunning
		}
	}
	nowMs := s.provider.now().UnixMilli()
	s.summary.UpdatedAt = nowMs
	summaryCopy := s.summary
	s.stateMu.Unlock()

	if err := s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "ui_response",
		UIResponse: &bridgeUIResponseBody{
			RequestID: resp.RequestID,
			Cancelled: resp.Cancelled,
			Value:     resp.Value,
		},
	}); err != nil {
		return err
	}

	s.provider.notifyActiveCount()
	s.emitSummary(summaryCopy, nowMs)
	return nil
}

func (s *piBridgeSession) handleCommandResult(frame bridgeInboundFrame) {
	reqID := strings.TrimSpace(frame.RequestID)
	if reqID == "" {
		return
	}
	s.pendingCmdMu.Lock()
	waiter, ok := s.pendingCmd[reqID]
	if ok {
		delete(s.pendingCmd, reqID)
	}
	s.pendingCmdMu.Unlock()
	if !ok {
		return
	}
	isOK := frame.OK != nil && *frame.OK
	waiter <- bridgeCommandResult{
		ok:   isOK,
		err:  strings.TrimSpace(frame.Error),
		data: frame.Data,
	}
}

func (s *piBridgeSession) failPendingCommands(reason string) {
	s.pendingCmdMu.Lock()
	waiters := s.pendingCmd
	s.pendingCmd = make(map[string]chan bridgeCommandResult)
	s.pendingCmdMu.Unlock()

	for _, ch := range waiters {
		select {
		case ch <- bridgeCommandResult{ok: false, err: reason}:
		default:
		}
	}
}

func (s *piBridgeSession) callBridgeCommand(ctx context.Context, frame bridgeCommandFrame) (bridgeCommandResult, error) {
	if err := ctx.Err(); err != nil {
		return bridgeCommandResult{}, err
	}
	if err := s.ensureOpen(); err != nil {
		return bridgeCommandResult{}, err
	}
	callCtx := ctx
	cancel := func() {}
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		callCtx, cancel = context.WithTimeout(ctx, 8*time.Second)
	}
	defer cancel()

	reqID := fmt.Sprintf("bcmd_%d", s.cmdSeq.Add(1))
	frame.Type = "bridge.command"
	frame.RequestID = reqID
	ch := make(chan bridgeCommandResult, 1)

	s.pendingCmdMu.Lock()
	if s.pendingCmd == nil {
		s.pendingCmd = make(map[string]chan bridgeCommandResult)
	}
	s.pendingCmd[reqID] = ch
	s.pendingCmdMu.Unlock()

	defer func() {
		s.pendingCmdMu.Lock()
		delete(s.pendingCmd, reqID)
		s.pendingCmdMu.Unlock()
	}()

	if err := s.sendJSON(callCtx, frame); err != nil {
		return bridgeCommandResult{}, err
	}

	select {
	case res := <-ch:
		return res, nil
	case <-callCtx.Done():
		if errors.Is(callCtx.Err(), context.DeadlineExceeded) {
			return bridgeCommandResult{}, errors.New("pi-extension did not respond in time (please upgrade pi-extension)")
		}
		return bridgeCommandResult{}, callCtx.Err()
	}
}

func (s *piBridgeSession) GetCapabilities(ctx context.Context) (protocol.SessionCapabilitiesResponse, error) {
	res, err := s.callBridgeCommand(ctx, bridgeCommandFrame{
		Action: "get_capabilities",
	})
	if err != nil {
		return protocol.SessionCapabilitiesResponse{}, err
	}
	if !res.ok {
		if res.err == "" {
			res.err = "bridge get_capabilities failed"
		}
		return protocol.SessionCapabilitiesResponse{}, errors.New(res.err)
	}
	var out protocol.SessionCapabilitiesResponse
	if err := json.Unmarshal(res.data, &out); err != nil {
		return protocol.SessionCapabilitiesResponse{}, fmt.Errorf("decode bridge capabilities: %w", err)
	}
	if out.Models == nil {
		out.Models = []protocol.ModelDescriptor{}
	}
	if out.Commands == nil {
		out.Commands = []protocol.SlashCommandDescriptor{}
	}
	if out.AvailableThinkingLevels == nil {
		out.AvailableThinkingLevels = []string{"off"}
	}
	s.stateMu.Lock()
	if out.CurrentModelID != "" {
		s.summary.Model = out.CurrentModelID
	}
	if out.CurrentProvider != "" {
		s.summary.ModelProvider = out.CurrentProvider
	}
	if out.ThinkingLevel != "" {
		s.summary.ThinkingLevel = out.ThinkingLevel
	}
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	summaryCopy := s.summary
	s.stateMu.Unlock()
	s.emitSummary(summaryCopy, summaryCopy.UpdatedAt)
	return out, nil
}

func (s *piBridgeSession) SetModelWithResult(ctx context.Context, providerName, modelID string) (protocol.SessionModelUpdateResult, error) {
	prov := strings.TrimSpace(providerName)
	mid := strings.TrimSpace(modelID)
	if prov == "" || mid == "" {
		return protocol.SessionModelUpdateResult{}, errors.New("provider and modelId are required")
	}
	res, err := s.callBridgeCommand(ctx, bridgeCommandFrame{
		Action:   "set_model",
		Provider: prov,
		ModelID:  mid,
	})
	if err != nil {
		return protocol.SessionModelUpdateResult{}, err
	}
	if !res.ok {
		if res.err == "" {
			res.err = "bridge set_model failed"
		}
		return protocol.SessionModelUpdateResult{}, errors.New(res.err)
	}
	var out protocol.SessionModelUpdateResult
	if len(res.data) > 0 {
		if err := json.Unmarshal(res.data, &out); err != nil {
			return protocol.SessionModelUpdateResult{}, fmt.Errorf("decode bridge set_model result: %w", err)
		}
	}
	if out.CurrentProvider == "" {
		out.CurrentProvider = prov
	}
	if out.CurrentModelID == "" {
		out.CurrentModelID = mid
	}
	if out.CurrentModelName == "" {
		out.CurrentModelName = out.CurrentModelID
	}
	s.stateMu.Lock()
	s.summary.ModelProvider = out.CurrentProvider
	s.summary.Model = out.CurrentModelID
	if out.ThinkingLevel != "" {
		s.summary.ThinkingLevel = out.ThinkingLevel
	}
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	summaryCopy := s.summary
	s.stateMu.Unlock()
	s.emitSummary(summaryCopy, summaryCopy.UpdatedAt)
	return out, nil
}

func (s *piBridgeSession) SetThinkingLevelWithResult(ctx context.Context, level string) (protocol.SessionThinkingUpdateResult, error) {
	lvl := strings.ToLower(strings.TrimSpace(level))
	if lvl == "" {
		return protocol.SessionThinkingUpdateResult{}, errors.New("thinking level is required")
	}
	res, err := s.callBridgeCommand(ctx, bridgeCommandFrame{
		Action: "set_thinking_level",
		Level:  lvl,
	})
	if err != nil {
		return protocol.SessionThinkingUpdateResult{}, err
	}
	if !res.ok {
		if res.err == "" {
			res.err = "bridge set_thinking_level failed"
		}
		return protocol.SessionThinkingUpdateResult{}, errors.New(res.err)
	}
	var out protocol.SessionThinkingUpdateResult
	if len(res.data) > 0 {
		if err := json.Unmarshal(res.data, &out); err != nil {
			return protocol.SessionThinkingUpdateResult{}, fmt.Errorf("decode bridge set_thinking_level result: %w", err)
		}
	}
	if out.ThinkingLevel == "" {
		out.ThinkingLevel = lvl
	}
	s.stateMu.Lock()
	s.summary.ThinkingLevel = out.ThinkingLevel
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	summaryCopy := s.summary
	s.stateMu.Unlock()
	s.emitSummary(summaryCopy, summaryCopy.UpdatedAt)
	return out, nil
}

func (s *piBridgeSession) SetModel(ctx context.Context, providerName, modelID string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendJSON(ctx, bridgeCommandFrame{
		Type:     "bridge.command",
		Action:   "set_model",
		Provider: providerName,
		ModelID:  modelID,
	})
}

func (s *piBridgeSession) SetThinkingLevel(ctx context.Context, level string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "set_thinking_level",
		Level:  level,
	})
}

func (s *piBridgeSession) Compact(ctx context.Context, customInstructions string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendJSON(ctx, bridgeCommandFrame{
		Type:   "bridge.command",
		Action: "compact",
		Text:   customInstructions,
	})
}

// Close 仅断开与终端 pi-extension 的桥接连接，不终止用户在终端运行的 pi 进程。
func (s *piBridgeSession) Close(_ context.Context) error {
	s.markClosedAndRemove("closed")
	return nil
}

func (s *piBridgeSession) ensureOpen() error {
	s.stateMu.Lock()
	closed := s.closed
	s.stateMu.Unlock()
	if closed {
		return ErrSessionClosed
	}
	return nil
}

func (s *piBridgeSession) sendJSON(ctx context.Context, payload any) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if s.conn == nil {
		return ErrSessionClosed
	}
	return writeWSJSON(ctx, s.conn, payload)
}

func (s *piBridgeSession) markClosedAndRemove(reason string) {
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return
	}
	s.closed = true
	if s.disconnectTmr != nil {
		s.disconnectTmr.Stop()
		s.disconnectTmr = nil
	}
	nowMs := s.provider.now().UnixMilli()
	s.summary.State = protocol.SessionStateClosed
	s.summary.PendingUIRequestID = nil
	s.summary.UpdatedAt = nowMs
	summaryCopy := s.summary
	s.stateMu.Unlock()

	s.writeMu.Lock()
	conn := s.conn
	s.conn = nil
	s.writeMu.Unlock()
	if conn != nil {
		if closeErr := conn.CloseNow(); closeErr != nil {
			s.provider.logger.Debug("close bridge conn on session close", "sessionId", s.id, "err", closeErr)
		}
	}

	s.emitSummary(summaryCopy, nowMs)
	s.failPendingCommands("bridge session closed: " + reason)
	s.closeEvents()
	s.provider.removeSession(s.id, s.clientSessionKey)
}

func (s *piBridgeSession) emitUserMessage(text, delivery string, nowMs int64) {
	raw, err := json.Marshal(map[string]any{
		"text":     text,
		"delivery": delivery,
	})
	if err != nil {
		return
	}

	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return
	}
	s.seq++
	seq := s.seq
	s.summary.LatestSeq = seq
	s.summary.UpdatedAt = nowMs
	s.stateMu.Unlock()

	s.emit(NormalizedEvent{
		Kind:      EventKindSessionEvent,
		SessionID: s.id,
		TS:        nowMs,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:  seq,
			Kind: "user_message",
			Data: raw,
		},
	})
}

func (s *piBridgeSession) emitSummary(summary protocol.SessionSummary, nowMs int64) {
	cp := summary
	sessionFile := s.SessionFile()
	s.emit(NormalizedEvent{
		Kind:        EventKindSessionUpdated,
		SessionID:   s.id,
		TS:          nowMs,
		Summary:     &cp,
		SessionFile: sessionFile,
	})
}

func (s *piBridgeSession) emit(ev NormalizedEvent) {
	s.emitMu.RLock()
	defer s.emitMu.RUnlock()
	if s.eventsClosed {
		return
	}
	select {
	case s.eventsCh <- ev:
	default:
		s.provider.logger.Warn("pi-bridge event channel full, dropping event", "sessionId", s.id, "kind", ev.Kind)
	}
}

func (s *piBridgeSession) closeEvents() {
	s.emitMu.Lock()
	if !s.eventsClosed {
		s.eventsClosed = true
		close(s.eventsCh)
	}
	s.emitMu.Unlock()
}

func writeWSJSON(ctx context.Context, conn *websocket.Conn, payload any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	wctx, cancel := context.WithTimeout(ctx, defaultBridgeWriteTimeout)
	defer cancel()
	return conn.Write(wctx, websocket.MessageText, raw)
}

func validateLoopbackListenAddr(addr string) error {
	if addr == "" {
		return errors.New("pi-bridge: listen address must be non-empty")
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("pi-bridge: invalid listen address %q: %w", addr, err)
	}
	trimmedHost := strings.TrimSpace(host)
	if trimmedHost == "" {
		return fmt.Errorf("pi-bridge: wildcard listen address %q is forbidden; must bind 127.0.0.1", addr)
	}
	if strings.EqualFold(trimmedHost, "localhost") {
		return nil
	}
	ip := net.ParseIP(trimmedHost)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("pi-bridge: non-loopback listen address %q is forbidden; must bind 127.0.0.1", addr)
	}
	return nil
}

func deriveBridgeSessionID(clientSessionKey string) string {
	sum := sha256.Sum256([]byte("pipi-bridge-v1:" + clientSessionKey))
	return "sess_br_" + hex.EncodeToString(sum[:6])
}

func normalizeBridgeState(raw string) string {
	switch strings.TrimSpace(raw) {
	case protocol.SessionStateIdle,
		protocol.SessionStateRunning,
		protocol.SessionStateWaitingReview,
		protocol.SessionStateWaitingUI,
		protocol.SessionStateError,
		protocol.SessionStateClosed:
		return strings.TrimSpace(raw)
	default:
		return protocol.SessionStateIdle
	}
}

func isBlockingUIKind(kind string) bool {
	switch strings.TrimSpace(kind) {
	case "confirm", "select", "input", "editor":
		return true
	default:
		return false
	}
}
