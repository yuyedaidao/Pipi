package hub

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

const (
	defaultRunnerPingInterval       = 20 * time.Second
	defaultRunnerPongTimeout        = 60 * time.Second
	defaultRunnerWriteTimeout       = 15 * time.Second
	defaultRunnerDialTimeout        = 15 * time.Second
	defaultRunnerInitialBackoff     = 1 * time.Second
	defaultRunnerMaxBackoff         = 30 * time.Second
	defaultRunnerSendQueueCapacity  = 512
)

// RelayDialer 抽象出站建立中继 WSS 连接的能力（默认由 *transport.RelayClient 实现）。
type RelayDialer interface {
	DialWS(ctx context.Context, hostToken string) (*transport.RelayWSConn, error)
}

// RunnerOptions 配置宿主机 E2EE 中继守护运行循环（M1-07）。
type RunnerOptions struct {
	HostID         string
	HostToken      string
	Hub            *Hub
	Store          *store.Store
	Dialer         RelayDialer
	PingInterval   time.Duration
	PongTimeout    time.Duration
	WriteTimeout   time.Duration
	DialTimeout    time.Duration
	InitialBackoff time.Duration
	MaxBackoff     time.Duration
	OnConnected    func()
	Now            func() time.Time
	Logger         *slog.Logger
}

type peerSessionEntry struct {
	session  *crypto.Session
	pairedAt int64
}

type activeWSConn struct {
	conn   *transport.RelayWSConn
	sendMu sync.Mutex // Keep sealing order identical to outbound queue order.
	sendCh chan []byte
	cancel context.CancelFunc
	closed atomic.Bool
}

func (a *activeWSConn) enqueue(raw []byte) bool {
	if a == nil || a.closed.Load() {
		return false
	}
	select {
	case a.sendCh <- raw:
		return true
	default:
		return false
	}
}

func (a *activeWSConn) shutdown(reason string) {
	if a == nil || !a.closed.CompareAndSwap(false, true) {
		return
	}
	a.cancel()
	if err := a.conn.Close(reason); err != nil {
		return
	}
}

type outerFrameHeader struct {
	V    int    `json:"v"`
	Kind string `json:"kind"`
}

type relayControlErrorFrame struct {
	V          int    `json:"v"`
	Kind       string `json:"kind"`
	Type       string `json:"type"`
	Code       string `json:"code"`
	HostID     string `json:"hostId,omitempty"`
	DeviceID   string `json:"deviceId,omitempty"`
	LastSeenAt *int64 `json:"lastSeenAt,omitempty"`
	Message    string `json:"message"`
}

// Runner 驱动 pipid 出站中继 WSS 连接、多设备 E2EE 加解密（含持久化 epoch 防重放）、
// 20s/60s Ping/Pong 保活与指数退避自动重连，并将解密后的内层指令路由给 Hub（并发安全）。
type Runner struct {
	hostID         string
	hostToken      string
	hub            *Hub
	store          *store.Store
	dialer         RelayDialer
	pingInterval   time.Duration
	pongTimeout    time.Duration
	writeTimeout   time.Duration
	dialTimeout    time.Duration
	initialBackoff time.Duration
	maxBackoff     time.Duration
	onConnected    func()
	now            func() time.Time
	logger         *slog.Logger

	mu         sync.RWMutex
	loadMu     sync.Mutex // 串行化单设备会话加载与 AdvanceSendEpoch 慢路径，避免并发落盘竞争
	active     *activeWSConn
	sessions   map[string]*peerSessionEntry
	connGen    uint64
	sessionGen map[string]uint64 // 记录每个 peerSession 最近一次完成 AdvanceSendEpoch 对应的连接代数
}

// NewRunner 创建宿主机 E2EE 运行循环并自动将下行加密广播绑定到 Hub。
func NewRunner(opts RunnerOptions) (*Runner, error) {
	hostID := strings.TrimSpace(opts.HostID)
	if hostID == "" {
		return nil, errors.New("hub runner requires non-empty hostID")
	}
	hostToken := strings.TrimSpace(opts.HostToken)
	if hostToken == "" {
		return nil, errors.New("hub runner requires non-empty hostToken")
	}
	if opts.Hub == nil {
		return nil, errors.New("hub runner requires non-nil Hub")
	}
	if opts.Store == nil {
		return nil, errors.New("hub runner requires non-nil Store")
	}
	if opts.Dialer == nil {
		return nil, errors.New("hub runner requires non-nil RelayDialer")
	}

	if opts.PingInterval <= 0 {
		opts.PingInterval = defaultRunnerPingInterval
	}
	if opts.PongTimeout <= 0 {
		opts.PongTimeout = defaultRunnerPongTimeout
	}
	if opts.WriteTimeout <= 0 {
		opts.WriteTimeout = defaultRunnerWriteTimeout
	}
	if opts.DialTimeout <= 0 {
		opts.DialTimeout = defaultRunnerDialTimeout
	}
	if opts.InitialBackoff <= 0 {
		opts.InitialBackoff = defaultRunnerInitialBackoff
	}
	if opts.MaxBackoff <= 0 {
		opts.MaxBackoff = defaultRunnerMaxBackoff
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	r := &Runner{
		hostID:         hostID,
		hostToken:      hostToken,
		hub:            opts.Hub,
		store:          opts.Store,
		dialer:         opts.Dialer,
		pingInterval:   opts.PingInterval,
		pongTimeout:    opts.PongTimeout,
		writeTimeout:   opts.WriteTimeout,
		dialTimeout:    opts.DialTimeout,
		initialBackoff: opts.InitialBackoff,
		maxBackoff:     opts.MaxBackoff,
		onConnected:    opts.OnConnected,
		now:            opts.Now,
		logger:         opts.Logger,
		sessions:       make(map[string]*peerSessionEntry),
		sessionGen:     make(map[string]uint64),
	}

	// 将 Hub 的主动下行广播接入 E2EE 加密发送管线。
	opts.Hub.SetBroadcaster(r.SendToDevice)
	return r, nil
}

// Run 持续维持与 pipi-relay 的出站 WSS 连接（带指数退避重连），直到 ctx 被取消。
func (r *Runner) Run(ctx context.Context) error {
	backoff := r.initialBackoff

	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}

		connectedAt, err := r.runOnce(ctx)
		if ctx.Err() != nil {
			return ctx.Err()
		}

		// 若本次连接曾成功建立，重置重连退避时间以便快速恢复。
		if !connectedAt.IsZero() {
			backoff = r.initialBackoff
		}

		r.logger.Warn("relay connection ended; scheduling reconnect",
			"hostId", r.hostID,
			"backoff", backoff.String(),
			"err", err,
		)

		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}

		backoff *= 2
		if backoff > r.maxBackoff {
			backoff = r.maxBackoff
		}
	}
}

// SendToDevice 将内层业务信封加密为外层 E2EE 信封并投递至当前活跃中继连接（实现 Hub.Broadcaster）。
func (r *Runner) SendToDevice(deviceID string, inner protocol.InnerEnvelope) {
	conn := r.currentConn()
	if conn == nil {
		return
	}
	sess, err := r.getOrLoadSession(context.Background(), deviceID)
	if err != nil {
		r.logger.Debug("skip outbound broadcast for unavailable device session", "deviceId", deviceID, "err", err)
		return
	}
	r.sendInnerWithSession(conn, sess, inner)
}

func (r *Runner) runOnce(ctx context.Context) (time.Time, error) {
	dialCtx, dialCancel := context.WithTimeout(ctx, r.dialTimeout)
	wsConn, err := r.dialer.DialWS(dialCtx, r.hostToken)
	dialCancel()
	if err != nil {
		return time.Time{}, err
	}

	connCtx, connCancel := context.WithCancel(ctx)
	active := &activeWSConn{
		conn:   wsConn,
		sendCh: make(chan []byte, defaultRunnerSendQueueCapacity),
		cancel: connCancel,
	}

	r.mu.Lock()
	r.connGen++
	gen := r.connGen
	r.active = active
	r.mu.Unlock()

	// 每次新建立 WebSocket 连接时，对内存中所有已加载的对端会话推进 send_epoch += 1 并落盘（ADR-03）。
	r.advanceSessionsForConnection(connCtx, gen)

	connectedAt := r.now()
	r.logger.Info("connected to pipi-relay websocket", "hostId", r.hostID, "connGen", gen)
	if r.onConnected != nil {
		r.onConnected()
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		r.writeLoop(connCtx, active)
	}()
	go func() {
		defer wg.Done()
		r.pingLoop(connCtx, active)
	}()

	readErr := r.readLoop(connCtx, active)

	active.shutdown("connection closed")
	wg.Wait()

	r.mu.Lock()
	if r.active == active {
		r.active = nil
	}
	r.mu.Unlock()

	// 连接中断后将全部在线设备标记为离线，确保离线推送判定准确。
	r.hub.ClearOnlineDevices()
	return connectedAt, readErr
}

func (r *Runner) readLoop(ctx context.Context, active *activeWSConn) error {
	for {
		raw, err := active.conn.ReadRawFrame(ctx)
		if err != nil {
			return err
		}
		r.handleRawFrame(ctx, active, raw)
	}
}

func (r *Runner) writeLoop(ctx context.Context, active *activeWSConn) {
	for {
		select {
		case <-ctx.Done():
			return
		case payload := <-active.sendCh:
			wctx, cancel := context.WithTimeout(ctx, r.writeTimeout)
			err := active.conn.SendRawFrame(wctx, payload)
			cancel()
			if err != nil {
				r.logger.Warn("write relay ws frame failed", "err", err)
				active.shutdown("write failed")
				return
			}
		}
	}
}

func (r *Runner) pingLoop(ctx context.Context, active *activeWSConn) {
	ticker := time.NewTicker(r.pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(ctx, r.pongTimeout)
			err := active.conn.Ping(pctx)
			cancel()
			if err != nil {
				r.logger.Warn("relay heartbeat ping failed", "err", err)
				active.shutdown("heartbeat timeout")
				return
			}
		}
	}
}

func (r *Runner) handleRawFrame(ctx context.Context, active *activeWSConn, raw []byte) {
	var hdr outerFrameHeader
	if err := json.Unmarshal(raw, &hdr); err != nil {
		r.logger.Warn("discard malformed relay frame", "err", err)
		return
	}

	switch hdr.Kind {
	case "control":
		r.handleControlFrame(raw)
	case protocol.OuterKindE2EE:
		r.handleE2EEFrame(ctx, active, raw)
	default:
		r.logger.Warn("discard unknown relay frame kind", "kind", hdr.Kind)
	}
}

func (r *Runner) handleControlFrame(raw []byte) {
	var ctrl relayControlErrorFrame
	if err := json.Unmarshal(raw, &ctrl); err != nil {
		r.logger.Warn("discard malformed relay control frame", "err", err)
		return
	}

	switch ctrl.Code {
	case "DEVICE_OFFLINE":
		if ctrl.DeviceID != "" {
			r.hub.SetDeviceOnline(ctrl.DeviceID, false)
		}
		r.logger.Debug("relay reported target device offline", "deviceId", ctrl.DeviceID)
	case string(protocol.ErrUnauthorized):
		if ctrl.DeviceID != "" {
			r.evictDevice(ctrl.DeviceID)
		}
		r.logger.Warn("relay reported unauthorized peer", "deviceId", ctrl.DeviceID, "message", ctrl.Message)
	default:
		r.logger.Warn("relay control message", "code", ctrl.Code, "deviceId", ctrl.DeviceID, "message", ctrl.Message)
	}
}

func (r *Runner) handleE2EEFrame(ctx context.Context, active *activeWSConn, raw []byte) {
	var outer protocol.OuterE2EEEnvelope
	if err := json.Unmarshal(raw, &outer); err != nil {
		r.logger.Warn("discard malformed outer e2ee envelope", "err", err)
		return
	}
	if err := outer.Validate(); err != nil {
		r.logger.Warn("discard invalid outer e2ee envelope", "err", err)
		return
	}
	if outer.To != r.hostID {
		r.logger.Warn("discard outer e2ee envelope addressed to wrong host", "expectedHost", r.hostID, "gotTo", outer.To)
		return
	}

	deviceID := outer.From
	sess, err := r.getOrLoadSession(ctx, deviceID)
	if err != nil {
		r.logger.Warn("reject e2ee frame from unpaired or revoked device", "deviceId", deviceID, "err", err)
		return
	}

	inner, err := sess.OpenInner(ctx, outer)
	if err != nil {
		code, _ := crypto.ErrorCodeOf(err)
		r.logger.Warn("e2ee open inner failed",
			"deviceId", deviceID,
			"code", code,
			"epoch", outer.Epoch,
			"counter", outer.Counter,
		)
		// 若为防重放拒绝（如宿主机重启后客户端尚未自增 send_epoch），按 PROTOCOL.md §7 回传 REPLAY_DETECTED 引导客户端重连自增 epoch。
		if code == protocol.ErrReplayDetected {
			errEnv, buildErr := protocol.NewInnerEnvelope(
				"evt_"+strings.ReplaceAll(uuid.NewString(), "-", "")[:12],
				protocol.TypeError,
				nil,
				r.now().UnixMilli(),
				protocol.ErrorPayload{
					Code:    protocol.ErrReplayDetected,
					Message: "non-monotonic frame epoch/counter; reconnect with incremented send_epoch",
				},
			)
			if buildErr == nil {
				r.sendInnerWithSession(active, sess, errEnv)
			}
		}
		return
	}

	// The client may have restored its receive window from disk while this socket stayed open.
	if inner.Type == protocol.TypeHostHello {
		if _, advanceErr := sess.AdvanceSendEpoch(ctx); advanceErr != nil {
			r.logger.Warn("advance send epoch before host.status failed", "deviceId", deviceID, "err", advanceErr)
			return
		}
	}

	// 任意通过 AEAD 认证与防重放校验的帧都证明该已配对设备当前在线。
	r.hub.SetDeviceOnline(deviceID, true)

	replies, handleErr := r.hub.HandleMessage(ctx, deviceID, inner)
	if handleErr != nil {
		r.logger.Warn("hub handle message returned error", "deviceId", deviceID, "type", inner.Type, "err", handleErr)
	}
	for _, reply := range replies {
		r.sendInnerWithSession(active, sess, reply)
	}
}

func (r *Runner) sendInnerWithSession(active *activeWSConn, sess *crypto.Session, inner protocol.InnerEnvelope) {
	if active == nil || sess == nil {
		return
	}
	active.sendMu.Lock()
	defer active.sendMu.Unlock()

	outer, err := sess.SealInner(inner)
	if err != nil {
		r.logger.Warn("e2ee seal inner envelope failed", "type", inner.Type, "err", err)
		return
	}
	raw, err := json.Marshal(outer)
	if err != nil {
		r.logger.Warn("marshal outer e2ee envelope failed", "type", inner.Type, "err", err)
		return
	}
	if !active.enqueue(raw) {
		r.logger.Warn("runner outbound queue full or closed; dropping frame", "to", outer.To, "type", inner.Type)
	}
}

func (r *Runner) getOrLoadSession(ctx context.Context, deviceID string) (*crypto.Session, error) {
	trimmed := strings.TrimSpace(deviceID)
	if trimmed == "" {
		return nil, errors.New("deviceId is required")
	}

	// 每次按主键查询 SQLite（本地 WAL <50us）以即时感知运行期新增配对、重新配对或设备吊销。
	dev, err := r.store.GetPairedDevice(ctx, trimmed)
	if err != nil {
		r.evictDevice(trimmed)
		return nil, fmt.Errorf("lookup paired device %q: %w", trimmed, err)
	}
	if dev.Revoked {
		r.evictDevice(trimmed)
		return nil, fmt.Errorf("device %q has been revoked", trimmed)
	}

	r.mu.RLock()
	curGen := r.connGen
	existing, exists := r.sessions[trimmed]
	lastAdvGen := r.sessionGen[trimmed]
	if exists && existing.pairedAt == dev.PairedAt && lastAdvGen >= curGen && existing.session.Snapshot().SendEpochReady {
		sess := existing.session
		r.mu.RUnlock()
		return sess, nil
	}
	r.mu.RUnlock()

	// 慢路径：串行化该设备的加载与 AdvanceSendEpoch，防止并发写盘导致 send_epoch 竞态。
	r.loadMu.Lock()
	defer r.loadMu.Unlock()

	// 获取 loadMu 后重新读取数据库与缓存进行二次确认。
	dev, err = r.store.GetPairedDevice(ctx, trimmed)
	if err != nil {
		r.evictDevice(trimmed)
		return nil, fmt.Errorf("lookup paired device %q: %w", trimmed, err)
	}
	if dev.Revoked {
		r.evictDevice(trimmed)
		return nil, fmt.Errorf("device %q has been revoked", trimmed)
	}

	r.mu.RLock()
	curGen = r.connGen
	existing, exists = r.sessions[trimmed]
	lastAdvGen = r.sessionGen[trimmed]
	r.mu.RUnlock()

	if exists && existing.pairedAt == dev.PairedAt {
		sess := existing.session
		if lastAdvGen < curGen || !sess.Snapshot().SendEpochReady {
			if _, advErr := sess.AdvanceSendEpoch(ctx); advErr != nil {
				r.evictDevice(trimmed)
				return nil, fmt.Errorf("advance send_epoch for device %q: %w", trimmed, advErr)
			}
			r.mu.Lock()
			if cur, ok := r.sessions[trimmed]; ok && cur.session == sess {
				r.sessionGen[trimmed] = curGen
			}
			r.mu.Unlock()
		}
		return sess, nil
	}

	keys, err := dev.SessionKeys()
	if err != nil {
		return nil, fmt.Errorf("decode session keys for device %q: %w", trimmed, err)
	}
	defer keys.Zero()

	sess, err := crypto.NewSession(crypto.SessionConfig{
		Role:               crypto.RoleHost,
		LocalID:            r.hostID,
		PeerID:             trimmed,
		Keys:               keys,
		PersistedSendEpoch: dev.SendEpoch,
		PersistedRecvEpoch: dev.RecvEpoch,
		Store:              r.store,
		Logger:             r.logger,
	})
	if err != nil {
		return nil, fmt.Errorf("create e2ee session for device %q: %w", trimmed, err)
	}

	// 新加载的会话在发送第一帧前必须先完成 send_epoch += 1 持久化落盘（ADR-03）。
	if _, err := sess.AdvanceSendEpoch(ctx); err != nil {
		return nil, fmt.Errorf("initial advance send_epoch for device %q: %w", trimmed, err)
	}

	r.mu.Lock()
	r.sessions[trimmed] = &peerSessionEntry{
		session:  sess,
		pairedAt: dev.PairedAt,
	}
	r.sessionGen[trimmed] = curGen
	r.mu.Unlock()

	return sess, nil
}

func (r *Runner) advanceSessionsForConnection(ctx context.Context, gen uint64) {
	r.loadMu.Lock()
	defer r.loadMu.Unlock()

	r.mu.RLock()
	snapshot := make(map[string]*crypto.Session, len(r.sessions))
	for id, entry := range r.sessions {
		snapshot[id] = entry.session
	}
	r.mu.RUnlock()

	for devID, sess := range snapshot {
		if _, err := sess.AdvanceSendEpoch(ctx); err != nil {
			r.logger.Warn("evicting device session after send_epoch advance failure on reconnect",
				"deviceId", devID,
				"err", err,
			)
			r.evictDevice(devID)
			continue
		}
		r.mu.Lock()
		if cur, ok := r.sessions[devID]; ok && cur.session == sess {
			r.sessionGen[devID] = gen
		}
		r.mu.Unlock()
	}
}

func (r *Runner) evictDevice(deviceID string) {
	r.mu.Lock()
	delete(r.sessions, deviceID)
	delete(r.sessionGen, deviceID)
	r.mu.Unlock()
	r.hub.SetDeviceOnline(deviceID, false)
}

func (r *Runner) currentConn() *activeWSConn {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.active
}
