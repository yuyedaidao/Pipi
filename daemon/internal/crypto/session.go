package crypto

import (
	"context"
	"crypto/cipher"
	"fmt"
	"io"
	"log/slog"
	"math"
	"sync"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

// EpochStore 抽象每个配对对端的持久化 epoch 存储（M1-04 在 pipid 中由 SQLite paired_devices 表实现）。
//
// 安全契约：
//   - SaveSendEpoch 必须在发送端使用新 epoch 加密第一帧前落盘成功，彻底消除进程崩溃重启后的 AES-GCM Nonce 重用。
//   - SaveRecvEpoch 在接收端观察到更高 epoch 且通过 AES-256-GCM 认证后调用（每个新连接仅写盘一次，流式帧零写盘）。
type EpochStore interface {
	SaveSendEpoch(ctx context.Context, peerID string, sendEpoch uint32) error
	SaveRecvEpoch(ctx context.Context, peerID string, recvEpoch uint32) error
}

// MemoryEpochStore 提供并发安全的内存版 EpochStore，用于单元测试与集成测试探针。
type MemoryEpochStore struct {
	mu   sync.RWMutex
	send map[string]uint32
	recv map[string]uint32
}

// NewMemoryEpochStore 创建一个空的内存版 EpochStore。
func NewMemoryEpochStore() *MemoryEpochStore {
	return &MemoryEpochStore{
		send: make(map[string]uint32),
		recv: make(map[string]uint32),
	}
}

// SaveSendEpoch 记录指定对端最新持久化的 send_epoch。
func (m *MemoryEpochStore) SaveSendEpoch(_ context.Context, peerID string, sendEpoch uint32) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.send[peerID] = sendEpoch
	return nil
}

// SaveRecvEpoch 记录指定对端最新持久化的 recv_epoch。
func (m *MemoryEpochStore) SaveRecvEpoch(_ context.Context, peerID string, recvEpoch uint32) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.recv[peerID] = recvEpoch
	return nil
}

// Epochs 读取指定对端当前保存的 (sendEpoch, recvEpoch)。
func (m *MemoryEpochStore) Epochs(peerID string) (sendEpoch uint32, recvEpoch uint32) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.send[peerID], m.recv[peerID]
}

// ReplayWindow 封装纯字典序 (epoch, counter) 接收防重放校验器。
type ReplayWindow struct {
	lastEpoch   uint32
	lastCounter uint64
}

// NewReplayWindow 根据指定的初始 (lastEpoch, lastCounter) 创建防重放窗口。
func NewReplayWindow(lastEpoch uint32, lastCounter uint64) ReplayWindow {
	return ReplayWindow{
		lastEpoch:   lastEpoch,
		lastCounter: lastCounter,
	}
}

// NewReplayWindowFromPersistedEpoch 从磁盘恢复的持久化 recv_epoch 构造防重放窗口。
//
// 关键跨重启安全机制：
// 由于接收端为保障流式性能不每帧落盘 counter（ADR-03），当进程重启从 SQLite 恢复非零 recv_epoch 时，
// 将 lastCounter 设为 math.MaxUint64，从而强制重启后仅接受 epoch > persistedRecvEpoch 的新代际帧，
// 100% 阻断攻击者在宿主机重启后重放旧同一 epoch 内的历史帧；若合法客户端尚未重连自增 epoch，
// 收到 REPLAY_DETECTED 后将按 PROTOCOL.md §7 自动重连并自增 send_epoch 恢复通信。
func NewReplayWindowFromPersistedEpoch(persistedRecvEpoch uint32) ReplayWindow {
	if persistedRecvEpoch == 0 {
		return ReplayWindow{}
	}
	return ReplayWindow{
		lastEpoch:   persistedRecvEpoch,
		lastCounter: math.MaxUint64,
	}
}

// Check 仅做无副作用的严格字典序递增判断：
// (epoch > last_recv_epoch) || (epoch == last_recv_epoch && counter > last_recv_counter)
func (w ReplayWindow) Check(epoch uint32, counter uint64) error {
	if epoch == 0 || counter == 0 {
		return newProtocolError(
			protocol.ErrReplayDetected,
			"epoch and counter must be >= 1",
			ErrReplayDetected,
		)
	}
	if epoch > w.lastEpoch || (epoch == w.lastEpoch && counter > w.lastCounter) {
		return nil
	}
	return newProtocolError(
		protocol.ErrReplayDetected,
		fmt.Sprintf("non-monotonic frame (%d,%d) <= last (%d,%d)", epoch, counter, w.lastEpoch, w.lastCounter),
		ErrReplayDetected,
	)
}

// Commit 在密文通过 AEAD 认证后推进窗口游标。
func (w *ReplayWindow) Commit(epoch uint32, counter uint64) {
	w.lastEpoch = epoch
	w.lastCounter = counter
}

// State 返回当前最后已确认接收的 (lastEpoch, lastCounter)。
func (w ReplayWindow) State() (lastEpoch uint32, lastCounter uint64) {
	return w.lastEpoch, w.lastCounter
}

// SessionConfig 定义创建单个对端 E2EE 会话引擎所需的参数。
type SessionConfig struct {
	Role               Role
	LocalID            string
	PeerID             string
	Keys               SessionKeys
	PersistedSendEpoch uint32
	PersistedRecvEpoch uint32
	Store              EpochStore
	Logger             *slog.Logger
}

// SessionSnapshot 表示当前 E2EE 会话内部游标的只读快照（用于诊断、单测与监控）。
type SessionSnapshot struct {
	SendEpoch         uint32
	NextSendCounter   uint64
	SendEpochReady    bool
	LastRecvEpoch     uint32
	LastRecvCounter   uint64
	NeedsKeyRotation  bool
}

// Session 管理本端与单个已配对对端之间的双向 E2EE 通道（并发安全）。
//
// 核心安全不变量：
//  1. 预初始化双向 AES-256-GCM AEAD 实例，流式收发零重复密钥调度开销。
//  2. 发送前必须至少成功调用一次 AdvanceSendEpoch（执行 send_epoch += 1 并先落盘），杜绝重启后 Nonce 重用。
//  3. 接收时先做无副作用重放预检，再做 AES-256-GCM + AAD 认证，认证通过后才落盘新 recv_epoch 并推进游标，防止伪造高 epoch 包造成 DoS。
type Session struct {
	role     Role
	localID  string
	peerID   string
	sendAEAD cipher.AEAD
	recvAEAD cipher.AEAD
	store    EpochStore
	logger   *slog.Logger

	mu              sync.Mutex
	sendEpoch       uint32
	nextSendCounter uint64
	sendReady       bool
	recvWindow      ReplayWindow
}

// NewSession 根据配对密钥与持久化代际状态初始化一个对端 E2EE 会话。
// 注意：新建后在首次调用 Seal 发送业务帧前，必须调用 AdvanceSendEpoch 完成本次启动/建连的代际自增落盘。
func NewSession(cfg SessionConfig) (*Session, error) {
	if !cfg.Role.IsValid() {
		return nil, fmt.Errorf("invalid session role: %d", cfg.Role)
	}
	if cfg.LocalID == "" || cfg.PeerID == "" {
		return nil, fmt.Errorf("localID and peerID must be non-empty")
	}

	sendKey, recvKey, err := cfg.Keys.ForRole(cfg.Role)
	if err != nil {
		return nil, err
	}
	defer clear(sendKey[:])
	defer clear(recvKey[:])

	sendAEAD, err := newAEAD(sendKey)
	if err != nil {
		return nil, err
	}
	recvAEAD, err := newAEAD(recvKey)
	if err != nil {
		return nil, err
	}

	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	return &Session{
		role:       cfg.Role,
		localID:    cfg.LocalID,
		peerID:     cfg.PeerID,
		sendAEAD:   sendAEAD,
		recvAEAD:   recvAEAD,
		store:      cfg.Store,
		logger:     logger,
		sendEpoch:  cfg.PersistedSendEpoch,
		recvWindow: NewReplayWindowFromPersistedEpoch(cfg.PersistedRecvEpoch),
	}, nil
}

// AdvanceSendEpoch 在进程启动或每次重新建立 WebSocket 连接时调用：
// 执行 send_epoch += 1，先持久化落盘成功后再将连接内 counter 重置为 1。
func (s *Session) AdvanceSendEpoch(ctx context.Context) (uint32, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.sendEpoch == math.MaxUint32 {
		s.logger.Error("e2ee send_epoch exhausted; re-pairing required",
			slog.String("peer_id", s.peerID),
		)
		return 0, ErrEpochExhausted
	}

	nextEpoch := s.sendEpoch + 1
	if s.store != nil {
		if err := s.store.SaveSendEpoch(ctx, s.peerID, nextEpoch); err != nil {
			s.logger.Error("persist e2ee send_epoch failed",
				slog.String("peer_id", s.peerID),
				slog.Uint64("target_epoch", uint64(nextEpoch)),
				slog.String("err", err.Error()),
			)
			return 0, fmt.Errorf("persist send_epoch %d for peer %s: %w", nextEpoch, s.peerID, err)
		}
	}

	s.sendEpoch = nextEpoch
	s.nextSendCounter = 1
	s.sendReady = true

	if nextEpoch >= EpochRotationWarningThreshold {
		s.logger.Warn("e2ee send_epoch approaching uint32 limit; advise re-pairing to rotate keys",
			slog.String("peer_id", s.peerID),
			slog.Uint64("send_epoch", uint64(nextEpoch)),
		)
	} else {
		s.logger.Debug("e2ee send_epoch advanced",
			slog.String("peer_id", s.peerID),
			slog.Uint64("send_epoch", uint64(nextEpoch)),
		)
	}
	return nextEpoch, nil
}

// Seal 使用当前连接代际的递增 Nonce 加密任意明文字节并返回外层路由信封。
func (s *Session) Seal(plaintext []byte) (protocol.OuterE2EEEnvelope, error) {
	s.mu.Lock()
	if !s.sendReady || s.sendEpoch == 0 || s.nextSendCounter == 0 {
		s.mu.Unlock()
		return protocol.OuterE2EEEnvelope{}, ErrSendEpochNotReady
	}
	if s.nextSendCounter == math.MaxUint64 {
		s.mu.Unlock()
		return protocol.OuterE2EEEnvelope{}, ErrCounterExhausted
	}
	epoch := s.sendEpoch
	counter := s.nextSendCounter
	s.nextSendCounter++
	s.mu.Unlock()

	return sealWithAEAD(s.sendAEAD, s.localID, s.peerID, epoch, counter, plaintext)
}

// SealInner 校验、序列化并加密一条内层业务信封（protocol.InnerEnvelope）。
func (s *Session) SealInner(inner protocol.InnerEnvelope) (protocol.OuterE2EEEnvelope, error) {
	raw, err := marshalInnerEnvelope(inner)
	if err != nil {
		return protocol.OuterE2EEEnvelope{}, err
	}
	return s.Seal(raw)
}

// Open 校验外层路由绑定、执行严格字典序 (epoch, counter) 防重放与 AES-256-GCM 解密。
//
// 执行顺序（防重放 + 防未认证伪造包污染游标）：
//  1. 校验外层信封结构与路由身份（from == PeerID && to == LocalID）。
//  2. 无副作用预检 (epoch, counter) 是否严格大于已确认的 (lastRecvEpoch, lastRecvCounter)。
//  3. 执行 AES-256-GCM 解密与 AAD 认证（若密文被篡改或伪造高 epoch，在此直接失败且不修改防重放游标）。
//  4. 若 epoch 发生跨代际增长，持久化落盘新 recv_epoch；随后提交内存防重放游标。
func (s *Session) Open(ctx context.Context, env protocol.OuterE2EEEnvelope) ([]byte, error) {
	if err := env.Validate(); err != nil {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "invalid outer e2ee envelope", fmt.Errorf("%w: %w", ErrDecryptFailed, err))
	}
	if env.From != s.peerID || env.To != s.localID {
		s.logger.Warn("e2ee routing identity mismatch",
			slog.String("expected_from", s.peerID),
			slog.String("expected_to", s.localID),
			slog.String("got_from", env.From),
			slog.String("got_to", env.To),
		)
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "outer envelope routing mismatch", ErrDecryptFailed)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := s.recvWindow.Check(env.Epoch, env.Counter); err != nil {
		lastEpoch, lastCounter := s.recvWindow.State()
		s.logger.Warn("e2ee replay or out-of-order frame rejected",
			slog.String("peer_id", s.peerID),
			slog.Uint64("got_epoch", uint64(env.Epoch)),
			slog.Uint64("got_counter", env.Counter),
			slog.Uint64("last_epoch", uint64(lastEpoch)),
			slog.Uint64("last_counter", lastCounter),
		)
		return nil, err
	}

	plaintext, err := openWithAEAD(s.recvAEAD, env)
	if err != nil {
		s.logger.Warn("e2ee frame authentication failed",
			slog.String("peer_id", s.peerID),
			slog.Uint64("epoch", uint64(env.Epoch)),
			slog.Uint64("counter", env.Counter),
		)
		return nil, err
	}

	prevEpoch, _ := s.recvWindow.State()
	if env.Epoch > prevEpoch && s.store != nil {
		if saveErr := s.store.SaveRecvEpoch(ctx, s.peerID, env.Epoch); saveErr != nil {
			s.logger.Error("persist e2ee recv_epoch failed",
				slog.String("peer_id", s.peerID),
				slog.Uint64("target_epoch", uint64(env.Epoch)),
				slog.String("err", saveErr.Error()),
			)
			return nil, fmt.Errorf("persist recv_epoch %d for peer %s: %w", env.Epoch, s.peerID, saveErr)
		}
	}

	s.recvWindow.Commit(env.Epoch, env.Counter)
	if env.Epoch >= EpochRotationWarningThreshold {
		s.logger.Warn("e2ee recv_epoch approaching uint32 limit; advise re-pairing to rotate keys",
			slog.String("peer_id", s.peerID),
			slog.Uint64("recv_epoch", uint64(env.Epoch)),
		)
	}
	return plaintext, nil
}

// OpenInner 解密外层信封并反序列化、校验内层统一业务信封（protocol.InnerEnvelope）。
func (s *Session) OpenInner(ctx context.Context, env protocol.OuterE2EEEnvelope) (protocol.InnerEnvelope, error) {
	plaintext, err := s.Open(ctx, env)
	if err != nil {
		return protocol.InnerEnvelope{}, err
	}
	inner, err := unmarshalInnerEnvelope(plaintext)
	if err != nil {
		return protocol.InnerEnvelope{}, newProtocolError(protocol.ErrE2EEDecryptFailed, "invalid decrypted inner envelope", err)
	}
	return inner, nil
}

// NeedsKeyRotation 判断发送或接收代际是否已达到 uint32 轮换预警阈值。
func (s *Session) NeedsKeyRotation() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.needsKeyRotationLocked()
}

func (s *Session) needsKeyRotationLocked() bool {
	lastRecvEpoch, _ := s.recvWindow.State()
	return s.sendEpoch >= EpochRotationWarningThreshold || lastRecvEpoch >= EpochRotationWarningThreshold
}

// Snapshot 返回当前会话代际与计数器的线程安全快照。
func (s *Session) Snapshot() SessionSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	lastRecvEpoch, lastRecvCounter := s.recvWindow.State()
	return SessionSnapshot{
		SendEpoch:        s.sendEpoch,
		NextSendCounter:  s.nextSendCounter,
		SendEpochReady:   s.sendReady,
		LastRecvEpoch:    lastRecvEpoch,
		LastRecvCounter:  lastRecvCounter,
		NeedsKeyRotation: s.needsKeyRotationLocked(),
	}
}
