// Package hub 实现 pipi-relay 的零知识 E2EE WebSocket 盲路由中心（GET /v1/ws）。
//
// 安全与性能设计：
//   - 仅解析外层路由信封（v/kind/from/to/epoch/counter），严禁解密、落盘或打印 ciphertext；
//   - 强制校验外层 from/to 与 Bearer 令牌绑定身份一致，阻断跨主体伪造路由；
//   - 热路径转发基于内存索引 O(1) 投递并带独立发送队列，避免慢消费者拖垮对端；
//   - 目标宿主机离线时返回标准明文控制帧 HOST_OFFLINE 并附带宿主机 lastSeenAt 毫秒时间戳；
//   - 按 PROTOCOL.md §3.1 维持外层 Ping/Pong 心跳（默认 20s 间隔 / 60s 超时）并节流更新 lastSeenAt。
package hub

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

const (
	defaultMaxFrameBytes     = 4 * 1024 * 1024 // 4MB（docs/setup-relay.md）
	defaultPingInterval      = 20 * time.Second
	defaultPongTimeout       = 60 * time.Second
	defaultWriteTimeout      = 15 * time.Second
	defaultSendQueueCapacity = 256
	lastSeenPersistThrottle  = 30 * time.Second
)

var base64URLPattern = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

// Options 配置盲路由 Hub 的帧上限、心跳参数与时钟（支持单测注入短超时）。
type Options struct {
	MaxFrameBytes int64
	PingInterval  time.Duration
	PongTimeout   time.Duration
	WriteTimeout  time.Duration
	Now           func() time.Time
	Logger        *slog.Logger
}

// OuterEnvelope 对齐 PROTOCOL.md §2.3 与 envelope.schema.json 的外层 E2EE 信封。
type OuterEnvelope struct {
	V          int    `json:"v"`
	Kind       string `json:"kind"`
	From       string `json:"from"`
	To         string `json:"to"`
	Epoch      uint32 `json:"epoch"`
	Counter    uint64 `json:"counter"`
	Ciphertext string `json:"ciphertext"`
}

// ControlErrorFrame 为中继发回客户端的明文控制错误帧（如 HOST_OFFLINE + lastSeenAt）。
type ControlErrorFrame struct {
	V          int    `json:"v"`
	Kind       string `json:"kind"`
	Type       string `json:"type"`
	Code       string `json:"code"`
	HostID     string `json:"hostId,omitempty"`
	DeviceID   string `json:"deviceId,omitempty"`
	LastSeenAt *int64 `json:"lastSeenAt,omitempty"`
	Message    string `json:"message"`
}

type deviceKey struct {
	hostID   string
	deviceID string
}

type peerConn struct {
	ident      store.AuthIdentity
	ws         *websocket.Conn
	sendCh     chan []byte
	revokeCh   chan []byte // 吊销时优先写出 UNAUTHORIZED 控制帧再关闭连接，保证单 writer 无竞态
	cancel     context.CancelFunc
	closed     atomic.Bool
	revoked    atomic.Bool
	lastDBSeen atomic.Int64
}

func (p *peerConn) enqueue(frame []byte) bool {
	if p.closed.Load() || p.revoked.Load() {
		return false
	}
	select {
	case p.sendCh <- frame:
		return true
	default:
		return false
	}
}

func (p *peerConn) revokeAndClose(controlFrame []byte) {
	if p.closed.Load() {
		return
	}
	if !p.revoked.CompareAndSwap(false, true) {
		return
	}
	select {
	case p.revokeCh <- controlFrame:
	default:
		p.shutdown(websocket.StatusPolicyViolation, "device revoked")
	}
}

func (p *peerConn) shutdown(code websocket.StatusCode, reason string) {
	if !p.closed.CompareAndSwap(false, true) {
		return
	}
	p.cancel()
	if err := p.ws.Close(code, reason); err != nil {
		return
	}
}

// Hub 维护所有在线宿主机与设备的 WebSocket 连接并执行 E2EE 密文盲转。
type Hub struct {
	store         *store.Store
	maxFrameBytes int64
	pingInterval  time.Duration
	pongTimeout   time.Duration
	writeTimeout  time.Duration
	now           func() time.Time
	logger        *slog.Logger

	mu      sync.RWMutex
	hosts   map[string]*peerConn
	devices map[deviceKey]*peerConn
}

// New 创建盲路由 Hub 实例。
func New(st *store.Store, opts Options) *Hub {
	if opts.MaxFrameBytes <= 0 {
		opts.MaxFrameBytes = defaultMaxFrameBytes
	}
	if opts.PingInterval <= 0 {
		opts.PingInterval = defaultPingInterval
	}
	if opts.PongTimeout <= 0 {
		opts.PongTimeout = defaultPongTimeout
	}
	if opts.WriteTimeout <= 0 {
		opts.WriteTimeout = defaultWriteTimeout
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Hub{
		store:         st,
		maxFrameBytes: opts.MaxFrameBytes,
		pingInterval:  opts.PingInterval,
		pongTimeout:   opts.PongTimeout,
		writeTimeout:  opts.WriteTimeout,
		now:           opts.Now,
		logger:        opts.Logger,
		hosts:         make(map[string]*peerConn),
		devices:       make(map[deviceKey]*peerConn),
	}
}

// RegisterRoutes 将 WebSocket 路由挂载至标准库 ServeMux。
func (h *Hub) RegisterRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/ws", h.HandleWS)
}

// DisconnectDevice 在设备被吊销后主动通知并断开其在线 WebSocket 连接，
// 同时若对应宿主机在线，同步下发 UNAUTHORIZED 控制帧触发宿主机立即驱逐该设备会话。
func (h *Hub) DisconnectDevice(hostID, deviceID string) {
	key := deviceKey{hostID: hostID, deviceID: deviceID}
	h.mu.Lock()
	peer, ok := h.devices[key]
	if ok {
		delete(h.devices, key)
	}
	hostPeer := h.hosts[hostID]
	h.mu.Unlock()

	ctrlFrame := ControlErrorFrame{
		V:        1,
		Kind:     "control",
		Type:     "error",
		Code:     "UNAUTHORIZED",
		HostID:   hostID,
		DeviceID: deviceID,
		Message:  "device has been revoked",
	}

	if ok && peer != nil {
		if encoded, err := json.Marshal(ctrlFrame); err == nil {
			peer.revokeAndClose(encoded)
		} else {
			peer.shutdown(websocket.StatusPolicyViolation, "device revoked")
		}
		h.logger.Info("disconnected revoked device", "hostId", hostID, "deviceId", deviceID)
	}

	if hostPeer != nil {
		h.sendControlError(hostPeer, ctrlFrame)
	}
}

// CloseAll 在服务优雅退出时关闭全部活跃连接。
func (h *Hub) CloseAll() {
	h.mu.Lock()
	all := make([]*peerConn, 0, len(h.hosts)+len(h.devices))
	for _, p := range h.hosts {
		all = append(all, p)
	}
	for _, p := range h.devices {
		all = append(all, p)
	}
	h.hosts = make(map[string]*peerConn)
	h.devices = make(map[deviceKey]*peerConn)
	h.mu.Unlock()

	for _, p := range all {
		p.shutdown(websocket.StatusGoingAway, "relay shutting down")
	}
}

// Stats 返回当前在线宿主机与设备连接数（仅元数据，便于监控与测试断言）。
func (h *Hub) Stats() (onlineHosts int, onlineDevices int) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.hosts), len(h.devices)
}

// HandleWS 处理 GET /v1/ws 鉴权、协议升级与全双工盲路由循环。
func (h *Hub) HandleWS(w http.ResponseWriter, r *http.Request) {
	token := extractBearerToken(r)
	ident, err := h.store.AuthenticateToken(r.Context(), token)
	if err != nil {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(http.StatusUnauthorized)
		if encErr := json.NewEncoder(w).Encode(map[string]any{
			"code":    "UNAUTHORIZED",
			"message": "invalid or revoked relay token",
		}); encErr != nil {
			h.logger.Debug("encode unauthorized ws response failed", "err", encErr)
		}
		return
	}

	ws, err := websocket.Accept(w, r, nil)
	if err != nil {
		h.logger.Warn("websocket accept failed", "role", ident.Role, "hostId", ident.HostID, "err", err)
		return
	}
	ws.SetReadLimit(h.maxFrameBytes)

	connCtx, cancel := context.WithCancel(r.Context())
	peer := &peerConn{
		ident:    ident,
		ws:       ws,
		sendCh:   make(chan []byte, defaultSendQueueCapacity),
		revokeCh: make(chan []byte, 1),
		cancel:   cancel,
	}

	h.register(peer)
	nowMs := h.now().UnixMilli()
	if ident.Role == store.RoleHost {
		peer.lastDBSeen.Store(nowMs)
		if err := h.store.UpdateHostLastSeen(context.Background(), ident.HostID, nowMs); err != nil {
			h.logger.Warn("update host lastSeenAt on connect failed", "hostId", ident.HostID, "err", err)
		}
	}

	h.logger.Info("ws peer connected",
		"role", ident.Role,
		"hostId", ident.HostID,
		"deviceId", ident.DeviceID,
	)

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		h.writeLoop(connCtx, peer)
	}()
	go func() {
		defer wg.Done()
		h.pingLoop(connCtx, peer)
	}()

	h.readLoop(connCtx, peer)

	peer.shutdown(websocket.StatusNormalClosure, "closed")
	wg.Wait()
	h.unregister(peer)

	if ident.Role == store.RoleHost {
		if err := h.store.UpdateHostLastSeen(context.Background(), ident.HostID, h.now().UnixMilli()); err != nil {
			h.logger.Warn("update host lastSeenAt on disconnect failed", "hostId", ident.HostID, "err", err)
		}
	}

	h.logger.Info("ws peer disconnected",
		"role", ident.Role,
		"hostId", ident.HostID,
		"deviceId", ident.DeviceID,
	)
}

func (h *Hub) register(peer *peerConn) {
	var old *peerConn
	h.mu.Lock()
	if peer.ident.Role == store.RoleHost {
		old = h.hosts[peer.ident.HostID]
		h.hosts[peer.ident.HostID] = peer
	} else {
		key := deviceKey{hostID: peer.ident.HostID, deviceID: peer.ident.DeviceID}
		old = h.devices[key]
		h.devices[key] = peer
	}
	h.mu.Unlock()

	// 同主体重新建连时主动踢掉旧僵尸连接，避免双写冲突。
	if old != nil && old != peer {
		old.shutdown(websocket.StatusGoingAway, "replaced by new connection")
	}
}

func (h *Hub) unregister(peer *peerConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if peer.ident.Role == store.RoleHost {
		if cur, ok := h.hosts[peer.ident.HostID]; ok && cur == peer {
			delete(h.hosts, peer.ident.HostID)
		}
		return
	}
	key := deviceKey{hostID: peer.ident.HostID, deviceID: peer.ident.DeviceID}
	if cur, ok := h.devices[key]; ok && cur == peer {
		delete(h.devices, key)
	}
}

func (h *Hub) readLoop(ctx context.Context, peer *peerConn) {
	for {
		msgType, data, err := peer.ws.Read(ctx)
		if err != nil {
			return
		}
		if msgType != websocket.MessageText {
			h.sendControlError(peer, ControlErrorFrame{
				V:       1,
				Kind:    "control",
				Type:    "error",
				Code:    "INVALID_FRAME",
				Message: "only UTF-8 JSON text frames are accepted",
			})
			continue
		}
		h.routeFrame(ctx, peer, data)
	}
}

func (h *Hub) writeLoop(ctx context.Context, peer *peerConn) {
	for {
		select {
		case <-ctx.Done():
			return
		case ctrl := <-peer.revokeCh:
			if len(ctrl) > 0 {
				wctx, cancel := context.WithTimeout(ctx, 2*time.Second)
				if err := peer.ws.Write(wctx, websocket.MessageText, ctrl); err != nil {
					h.logger.Debug("write revoke control frame failed", "deviceId", peer.ident.DeviceID, "err", err)
				}
				cancel()
			}
			peer.shutdown(websocket.StatusPolicyViolation, "device revoked")
			return
		case payload := <-peer.sendCh:
			wctx, cancel := context.WithTimeout(ctx, h.writeTimeout)
			err := peer.ws.Write(wctx, websocket.MessageText, payload)
			cancel()
			if err != nil {
				peer.shutdown(websocket.StatusGoingAway, "write failed")
				return
			}
		}
	}
}

func (h *Hub) pingLoop(ctx context.Context, peer *peerConn) {
	ticker := time.NewTicker(h.pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(ctx, h.pongTimeout)
			err := peer.ws.Ping(pctx)
			cancel()
			if err != nil {
				peer.shutdown(websocket.StatusGoingAway, "heartbeat timeout")
				return
			}
			// 宿主机心跳成功时按 30s 节流刷新 lastSeenAt，平衡准确度与 SQLite 写放大。
			if peer.ident.Role == store.RoleHost {
				nowMs := h.now().UnixMilli()
				prev := peer.lastDBSeen.Load()
				if nowMs-prev >= lastSeenPersistThrottle.Milliseconds() {
					if peer.lastDBSeen.CompareAndSwap(prev, nowMs) {
						if err := h.store.UpdateHostLastSeen(ctx, peer.ident.HostID, nowMs); err != nil {
							h.logger.Warn("update host lastSeenAt on ping failed", "hostId", peer.ident.HostID, "err", err)
						}
					}
				}
			}
		}
	}
}

func (h *Hub) routeFrame(ctx context.Context, sender *peerConn, raw []byte) {
	env, err := parseOuterEnvelope(raw)
	if err != nil {
		h.sendControlError(sender, ControlErrorFrame{
			V:       1,
			Kind:    "control",
			Type:    "error",
			Code:    "INVALID_FRAME",
			Message: err.Error(),
		})
		return
	}

	if sender.ident.Role == store.RoleDevice {
		// 设备端严格锁定 from == deviceId 且 to == 已配对 hostId，杜绝跨宿主机探测或伪造。
		if env.From != sender.ident.DeviceID || env.To != sender.ident.HostID {
			h.sendControlError(sender, ControlErrorFrame{
				V:       1,
				Kind:    "control",
				Type:    "error",
				Code:    "UNAUTHORIZED",
				HostID:  sender.ident.HostID,
				Message: "envelope routing does not match authenticated device identity",
			})
			return
		}

		h.mu.RLock()
		target := h.hosts[sender.ident.HostID]
		h.mu.RUnlock()

		if target == nil {
			lastSeen, lookupErr := h.store.GetHostLastSeen(ctx, sender.ident.HostID)
			if lookupErr != nil && !errors.Is(lookupErr, store.ErrNotFound) {
				h.logger.Warn("lookup host lastSeenAt failed", "hostId", sender.ident.HostID, "err", lookupErr)
			}
			ts := lastSeen
			h.sendControlError(sender, ControlErrorFrame{
				V:          1,
				Kind:       "control",
				Type:       "error",
				Code:       "HOST_OFFLINE",
				HostID:     sender.ident.HostID,
				LastSeenAt: &ts,
				Message:    "target host is currently offline",
			})
			return
		}

		// 原样盲转外层密文帧，绝不修改任何字段，确保两端 AAD 与 AES-GCM 校验字节级一致。
		if !target.enqueue(raw) {
			h.logger.Warn("host outbound queue full; dropping frame",
				"hostId", sender.ident.HostID,
				"deviceId", sender.ident.DeviceID,
				"epoch", env.Epoch,
				"counter", env.Counter,
			)
		}
		return
	}

	// 宿主机端严格锁定 from == hostId，目标 deviceId 必须是该宿主机下未吊销的已配对设备。
	if env.From != sender.ident.HostID {
		h.sendControlError(sender, ControlErrorFrame{
			V:       1,
			Kind:    "control",
			Type:    "error",
			Code:    "UNAUTHORIZED",
			HostID:  sender.ident.HostID,
			Message: "envelope sender does not match authenticated host identity",
		})
		return
	}

	key := deviceKey{hostID: sender.ident.HostID, deviceID: env.To}
	h.mu.RLock()
	target := h.devices[key]
	h.mu.RUnlock()

	if target == nil {
		paired, checkErr := h.store.IsDevicePaired(ctx, sender.ident.HostID, env.To)
		if checkErr != nil {
			h.logger.Warn("check device paired failed", "hostId", sender.ident.HostID, "deviceId", env.To, "err", checkErr)
		}
		if !paired {
			h.sendControlError(sender, ControlErrorFrame{
				V:        1,
				Kind:     "control",
				Type:     "error",
				Code:     "UNAUTHORIZED",
				HostID:   sender.ident.HostID,
				DeviceID: env.To,
				Message:  "target device is not paired or has been revoked",
			})
			return
		}
		h.sendControlError(sender, ControlErrorFrame{
			V:        1,
			Kind:     "control",
			Type:     "error",
			Code:     "DEVICE_OFFLINE",
			HostID:   sender.ident.HostID,
			DeviceID: env.To,
			Message:  "target device is currently offline",
		})
		return
	}

	if !target.enqueue(raw) {
		h.logger.Warn("device outbound queue full; dropping frame",
			"hostId", sender.ident.HostID,
			"deviceId", env.To,
			"epoch", env.Epoch,
			"counter", env.Counter,
		)
	}
}

func (h *Hub) sendControlError(peer *peerConn, frame ControlErrorFrame) {
	encoded, err := json.Marshal(frame)
	if err != nil {
		return
	}
	if !peer.enqueue(encoded) {
		h.logger.Debug("drop control error for full outbound queue", "code", frame.Code)
	}
}

func parseOuterEnvelope(raw []byte) (OuterEnvelope, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()

	var env OuterEnvelope
	if err := dec.Decode(&env); err != nil {
		return OuterEnvelope{}, fmt.Errorf("invalid outer envelope json: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return OuterEnvelope{}, errors.New("unexpected trailing data in outer envelope")
	}
	if env.V != 1 {
		return OuterEnvelope{}, fmt.Errorf("unsupported outer envelope version: %d", env.V)
	}
	if env.Kind != "e2ee" {
		return OuterEnvelope{}, fmt.Errorf("unsupported outer envelope kind: %q", env.Kind)
	}
	if env.From == "" || env.To == "" {
		return OuterEnvelope{}, errors.New("outer envelope from/to must be non-empty")
	}
	if env.Epoch == 0 {
		return OuterEnvelope{}, errors.New("outer envelope epoch must be >= 1")
	}
	if env.Counter == 0 {
		return OuterEnvelope{}, errors.New("outer envelope counter must be >= 1")
	}
	if !base64URLPattern.MatchString(env.Ciphertext) {
		return OuterEnvelope{}, errors.New("outer envelope ciphertext must be unpadded base64url")
	}
	return env, nil
}

func extractBearerToken(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) < 7 || !strings.EqualFold(auth[:7], "Bearer ") {
		return ""
	}
	return strings.TrimSpace(auth[7:])
}
