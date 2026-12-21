// Package pair 实现 pipi-relay 的零知识一次性配对撮合服务（/v1/pair/*）。
//
// 安全特性：
//   - 中继永不接触明文 pairCode，仅核对 SHA-256(pairCode) 摘要并透传公钥与 HMAC 证明；
//   - 配对槽位默认 5 分钟 TTL，单次有效，累计失败 3 次（含 pairCodeHash 错或 proof 拒绝）立即销毁；
//   - 宿主机首次配对签发一次性 relayHostToken，已注册宿主机再次创建槽位必须校验 Bearer 令牌防劫持；
//   - 任何日志严禁输出令牌、pairCodeHash 或 proof。
package pair

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

const (
	defaultPairTTL       = 5 * time.Minute
	defaultMaxAttempts   = 3
	defaultPollTimeout   = 25 * time.Second
	defaultClaimTimeout  = 30 * time.Second
	defaultMaxActiveSlot = 10000
	maxPairBodyBytes     = 64 * 1024
)

var (
	pubKeyPattern    = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
	hex64Pattern     = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	base64URLPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)
)

// Options 配置配对撮合服务的 TTL、重试上限与时钟注入（便于单元测试）。
type Options struct {
	TTL          time.Duration
	MaxAttempts  int
	PollTimeout  time.Duration
	ClaimTimeout time.Duration
	Now          func() time.Time
	Logger       *slog.Logger
}

// CreateRequest 为宿主机调用 POST /v1/pair/create 的请求体。
type CreateRequest struct {
	HostID       string `json:"hostId"`
	HostName     string `json:"hostName"`
	OS           string `json:"os"`
	HostPubKey   string `json:"hostPubKey"`
	PairCodeHash string `json:"pairCodeHash"`
}

// CreateResponse 为 POST /v1/pair/create 的响应体。
type CreateResponse struct {
	SlotID         string `json:"slotId"`
	HostID         string `json:"hostId"`
	ExpiresAt      int64  `json:"expiresAt"`
	RelayHostToken string `json:"relayHostToken,omitempty"`
}

// ClaimRequest 为 iOS 扫码后调用 POST /v1/pair/claim 的请求体（严格对齐 PROTOCOL.md §2.2）。
type ClaimRequest struct {
	HostID       string `json:"hostId"`
	PairCodeHash string `json:"pairCodeHash"`
	DeviceID     string `json:"deviceId"`
	DeviceName   string `json:"deviceName"`
	BundleID     string `json:"bundleId"`
	DevicePubKey string `json:"devicePubKey"`
	Proof        string `json:"proof"`
}

// ClaimView 为中继透传给宿主机轮询端的安全视图（仅含公钥、设备信息与 proof）。
type ClaimView struct {
	DeviceID     string `json:"deviceId"`
	DeviceName   string `json:"deviceName"`
	BundleID     string `json:"bundleId"`
	DevicePubKey string `json:"devicePubKey"`
	Proof        string `json:"proof"`
	ClaimedAt    int64  `json:"claimedAt"`
}

// ClaimResponse 为配对确认后返回给 iOS 端的响应体。
type ClaimResponse struct {
	HostID           string `json:"hostId"`
	DeviceID         string `json:"deviceId"`
	RelayDeviceToken string `json:"relayDeviceToken"`
}

// PollResponse 为宿主机调用 GET /v1/pair/poll 的长轮询响应体。
type PollResponse struct {
	Status    string     `json:"status"` // "pending" 或 "claimed"
	SlotID    string     `json:"slotId"`
	ExpiresAt int64      `json:"expiresAt"`
	Claim     *ClaimView `json:"claim,omitempty"`
}

// ConfirmRequest 为宿主机校验 proof 后调用 POST /v1/pair/confirm 的请求体。
type ConfirmRequest struct {
	SlotID   string `json:"slotId"`
	DeviceID string `json:"deviceId"`
	Approved bool   `json:"approved"`
}

// ConfirmResponse 为 POST /v1/pair/confirm 的响应体。
type ConfirmResponse struct {
	OK        bool   `json:"ok"`
	HostID    string `json:"hostId"`
	DeviceID  string `json:"deviceId"`
	Rejected  bool   `json:"rejected,omitempty"`
	Destroyed bool   `json:"destroyed,omitempty"`
}

type confirmOutcome struct {
	approved    bool
	deviceToken string
}

type slot struct {
	slotID         string
	hostID         string
	pairCodeHash   string // 小写 64 位十六进制 SHA-256(pairCode)
	expiresAt      time.Time
	failedAttempts int
	destroyed      bool

	pendingClaim *ClaimView
	confirmCh    chan confirmOutcome
	pollWake     chan struct{}
}

// Service 管理所有一次性内存配对槽位与 /v1/pair/* HTTP 端点。
type Service struct {
	store        *store.Store
	ttl          time.Duration
	maxAttempts  int
	pollTimeout  time.Duration
	claimTimeout time.Duration
	now          func() time.Time
	logger       *slog.Logger

	mu       sync.Mutex
	bySlotID map[string]*slot
	byHostID map[string]*slot
}

// NewService 创建配对撮合服务实例。
func NewService(st *store.Store, opts Options) *Service {
	if opts.TTL <= 0 {
		opts.TTL = defaultPairTTL
	}
	if opts.MaxAttempts <= 0 {
		opts.MaxAttempts = defaultMaxAttempts
	}
	if opts.PollTimeout <= 0 {
		opts.PollTimeout = defaultPollTimeout
	}
	if opts.ClaimTimeout <= 0 {
		opts.ClaimTimeout = defaultClaimTimeout
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Service{
		store:        st,
		ttl:          opts.TTL,
		maxAttempts:  opts.MaxAttempts,
		pollTimeout:  opts.PollTimeout,
		claimTimeout: opts.ClaimTimeout,
		now:          opts.Now,
		logger:       opts.Logger,
		bySlotID:     make(map[string]*slot),
		byHostID:     make(map[string]*slot),
	}
}

// RegisterRoutes 将 /v1/pair/* 路由挂载至标准库 ServeMux。
func (s *Service) RegisterRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/pair/create", s.handleCreate)
	mux.HandleFunc("GET /v1/pair/poll", s.handlePoll)
	mux.HandleFunc("POST /v1/pair/claim", s.handleClaim)
	mux.HandleFunc("POST /v1/pair/confirm", s.handleConfirm)
}

// SweepExpired 清理所有已过期的配对槽位并唤醒关联等待方，可由后台定时触发。
func (s *Service) SweepExpired() int {
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	removed := 0
	for id, sl := range s.bySlotID {
		if !now.Before(sl.expiresAt) {
			s.destroyLocked(sl)
			delete(s.bySlotID, id)
			removed++
		}
	}
	return removed
}

func (s *Service) destroyLocked(sl *slot) {
	if sl == nil || sl.destroyed {
		return
	}
	sl.destroyed = true
	delete(s.bySlotID, sl.slotID)
	if cur, ok := s.byHostID[sl.hostID]; ok && cur == sl {
		delete(s.byHostID, sl.hostID)
	}
	if sl.pollWake != nil {
		close(sl.pollWake)
		sl.pollWake = nil
	}
	if sl.confirmCh != nil {
		// 非阻塞通知并关闭，防止 iOS claim 协程挂死。
		close(sl.confirmCh)
		sl.confirmCh = nil
	}
}

func (s *Service) handleCreate(w http.ResponseWriter, r *http.Request) {
	var req CreateRequest
	if err := decodeStrictJSON(r, &req, maxPairBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if err := validateCreateRequest(req); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}

	now := s.now()
	bearer := extractBearerToken(r)
	_, mintedHostToken, err := s.store.RegisterOrVerifyHost(
		r.Context(),
		req.HostID,
		req.HostName,
		req.OS,
		req.HostPubKey,
		bearer,
		now.UnixMilli(),
	)
	if err != nil {
		if errors.Is(err, store.ErrUnauthorized) {
			writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "invalid host relay token")
			return
		}
		if errors.Is(err, store.ErrInvalidInput) {
			writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
			return
		}
		s.logger.Error("pair create store failure", "hostId", req.HostID, "err", err)
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to register host")
		return
	}

	slotID, err := generateSlotID()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to allocate pairing slot")
		return
	}

	expiresAt := now.Add(s.ttl)
	sl := &slot{
		slotID:       slotID,
		hostID:       req.HostID,
		pairCodeHash: strings.ToLower(req.PairCodeHash),
		expiresAt:    expiresAt,
		pollWake:     make(chan struct{}),
	}

	s.mu.Lock()
	// 清理过期槽位，防止内存无界增长。
	for _, existing := range s.bySlotID {
		if !now.Before(existing.expiresAt) {
			s.destroyLocked(existing)
		}
	}
	if old, ok := s.byHostID[req.HostID]; ok {
		s.destroyLocked(old)
	}
	if len(s.bySlotID) >= defaultMaxActiveSlot {
		s.mu.Unlock()
		writeError(w, http.StatusServiceUnavailable, "SLOT_CAPACITY_REACHED", "too many active pairing slots")
		return
	}
	s.bySlotID[slotID] = sl
	s.byHostID[req.HostID] = sl
	s.mu.Unlock()

	s.logger.Info("pairing slot created",
		"hostId", req.HostID,
		"slotId", slotID,
		"firstRegister", mintedHostToken != "",
		"expiresAt", expiresAt.UnixMilli(),
	)

	writeJSON(w, http.StatusCreated, CreateResponse{
		SlotID:         slotID,
		HostID:         req.HostID,
		ExpiresAt:      expiresAt.UnixMilli(),
		RelayHostToken: mintedHostToken,
	})
}

func (s *Service) handlePoll(w http.ResponseWriter, r *http.Request) {
	ident, err := s.store.AuthenticateToken(r.Context(), extractBearerToken(r))
	if err != nil || ident.Role != store.RoleHost {
		writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "host bearer token required")
		return
	}

	slotID := strings.TrimSpace(r.URL.Query().Get("slotId"))
	if slotID == "" {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", "slotId query parameter is required")
		return
	}

	for {
		now := s.now()
		s.mu.Lock()
		sl, ok := s.bySlotID[slotID]
		if !ok || sl.destroyed || !now.Before(sl.expiresAt) {
			if ok && !sl.destroyed {
				s.destroyLocked(sl)
			}
			s.mu.Unlock()
			writeError(w, http.StatusGone, "PAIR_CODE_INVALID", "pairing slot expired or destroyed")
			return
		}
		if sl.hostID != ident.HostID {
			s.mu.Unlock()
			writeError(w, http.StatusForbidden, "UNAUTHORIZED", "slot belongs to another host")
			return
		}
		if sl.pendingClaim != nil {
			claimCopy := *sl.pendingClaim
			expMs := sl.expiresAt.UnixMilli()
			s.mu.Unlock()
			writeJSON(w, http.StatusOK, PollResponse{
				Status:    "claimed",
				SlotID:    slotID,
				ExpiresAt: expMs,
				Claim:     &claimCopy,
			})
			return
		}
		wakeCh := sl.pollWake
		remaining := sl.expiresAt.Sub(now)
		expMs := sl.expiresAt.UnixMilli()
		s.mu.Unlock()

		waitDur := s.pollTimeout
		if remaining < waitDur {
			waitDur = remaining
		}
		timer := time.NewTimer(waitDur)
		select {
		case <-r.Context().Done():
			timer.Stop()
			return
		case <-wakeCh:
			timer.Stop()
			// 状态已变化（收到 claim 或槽位被销毁），进入下一轮循环即时响应。
		case <-timer.C:
			writeJSON(w, http.StatusOK, PollResponse{
				Status:    "pending",
				SlotID:    slotID,
				ExpiresAt: expMs,
			})
			return
		}
	}
}

func (s *Service) handleClaim(w http.ResponseWriter, r *http.Request) {
	var req ClaimRequest
	if err := decodeStrictJSON(r, &req, maxPairBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if err := validateClaimRequest(req); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}

	now := s.now()
	providedHash := strings.ToLower(req.PairCodeHash)

	s.mu.Lock()
	sl, ok := s.byHostID[req.HostID]
	if !ok || sl.destroyed || !now.Before(sl.expiresAt) {
		if ok && !sl.destroyed {
			s.destroyLocked(sl)
		}
		s.mu.Unlock()
		writeError(w, http.StatusNotFound, "PAIR_CODE_INVALID", "pairing slot not found or expired")
		return
	}

	// 单次槽位处于等待宿主机确认状态时，拒绝并发重复 claim。
	if sl.pendingClaim != nil {
		s.mu.Unlock()
		writeError(w, http.StatusConflict, "PAIR_CODE_INVALID", "pairing slot already claimed")
		return
	}

	// 使用常量时间比较 pairCodeHash，累计失败达上限立即销毁槽位。
	if subtle.ConstantTimeCompare([]byte(providedHash), []byte(sl.pairCodeHash)) != 1 {
		sl.failedAttempts++
		destroyed := sl.failedAttempts >= s.maxAttempts
		slotID := sl.slotID
		attempts := sl.failedAttempts
		if destroyed {
			s.destroyLocked(sl)
		}
		s.mu.Unlock()
		s.logger.Warn("pairing claim hash mismatch",
			"hostId", req.HostID,
			"slotId", slotID,
			"attempts", attempts,
			"destroyed", destroyed,
		)
		writeError(w, http.StatusForbidden, "PAIR_CODE_INVALID", "invalid pair code")
		return
	}

	confirmCh := make(chan confirmOutcome, 1)
	sl.pendingClaim = &ClaimView{
		DeviceID:     req.DeviceID,
		DeviceName:   req.DeviceName,
		BundleID:     req.BundleID,
		DevicePubKey: req.DevicePubKey,
		Proof:        req.Proof,
		ClaimedAt:    now.UnixMilli(),
	}
	sl.confirmCh = confirmCh
	// 唤醒正在长轮询的宿主机 pipid，并重建新的唤醒通道以备后续拒绝重试或销毁通知。
	if sl.pollWake != nil {
		close(sl.pollWake)
		sl.pollWake = make(chan struct{})
	}
	remaining := sl.expiresAt.Sub(now)
	slotID := sl.slotID
	s.mu.Unlock()

	waitDur := s.claimTimeout
	if remaining < waitDur {
		waitDur = remaining
	}
	timer := time.NewTimer(waitDur)
	defer timer.Stop()

	select {
	case outcome, open := <-confirmCh:
		if !open || !outcome.approved {
			writeError(w, http.StatusForbidden, "PAIR_CODE_INVALID", "pairing rejected by host")
			return
		}
		s.logger.Info("pairing completed",
			"hostId", req.HostID,
			"slotId", slotID,
			"deviceId", req.DeviceID,
		)
		writeJSON(w, http.StatusOK, ClaimResponse{
			HostID:           req.HostID,
			DeviceID:         req.DeviceID,
			RelayDeviceToken: outcome.deviceToken,
		})
	case <-r.Context().Done():
		s.clearPendingClaim(slotID, req.DeviceID, confirmCh)
		return
	case <-timer.C:
		s.clearPendingClaim(slotID, req.DeviceID, confirmCh)
		writeError(w, http.StatusGatewayTimeout, "HOST_OFFLINE", "timed out waiting for host confirmation")
	}
}

func (s *Service) clearPendingClaim(slotID, deviceID string, confirmCh chan confirmOutcome) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sl, ok := s.bySlotID[slotID]
	if !ok || sl.destroyed {
		return
	}
	if sl.confirmCh == confirmCh && sl.pendingClaim != nil && sl.pendingClaim.DeviceID == deviceID {
		sl.pendingClaim = nil
		sl.confirmCh = nil
	}
}

func (s *Service) handleConfirm(w http.ResponseWriter, r *http.Request) {
	ident, err := s.store.AuthenticateToken(r.Context(), extractBearerToken(r))
	if err != nil || ident.Role != store.RoleHost {
		writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "host bearer token required")
		return
	}

	var req ConfirmRequest
	if err := decodeStrictJSON(r, &req, maxPairBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if req.SlotID == "" || req.DeviceID == "" {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", "slotId and deviceId are required")
		return
	}

	now := s.now()

	s.mu.Lock()
	sl, ok := s.bySlotID[req.SlotID]
	if !ok || sl.destroyed || !now.Before(sl.expiresAt) {
		if ok && !sl.destroyed {
			s.destroyLocked(sl)
		}
		s.mu.Unlock()
		writeError(w, http.StatusGone, "PAIR_CODE_INVALID", "pairing slot expired or destroyed")
		return
	}
	if sl.hostID != ident.HostID {
		s.mu.Unlock()
		writeError(w, http.StatusForbidden, "UNAUTHORIZED", "slot belongs to another host")
		return
	}
	if sl.pendingClaim == nil || sl.pendingClaim.DeviceID != req.DeviceID || sl.confirmCh == nil {
		s.mu.Unlock()
		writeError(w, http.StatusConflict, "PAIR_CODE_INVALID", "no matching pending claim on slot")
		return
	}

	claim := *sl.pendingClaim
	confirmCh := sl.confirmCh

	if !req.Approved {
		// 宿主机校验 HMAC proof 失败同样计入 3 次失败上限，达到后立即销毁槽位。
		sl.failedAttempts++
		sl.pendingClaim = nil
		sl.confirmCh = nil
		destroyed := sl.failedAttempts >= s.maxAttempts
		if destroyed {
			s.destroyLocked(sl)
		}
		s.mu.Unlock()

		confirmCh <- confirmOutcome{approved: false}
		close(confirmCh)

		s.logger.Warn("pairing claim rejected by host",
			"hostId", ident.HostID,
			"slotId", req.SlotID,
			"deviceId", req.DeviceID,
			"destroyed", destroyed,
		)
		writeJSON(w, http.StatusOK, ConfirmResponse{
			OK:        true,
			HostID:    ident.HostID,
			DeviceID:  req.DeviceID,
			Rejected:  true,
			Destroyed: destroyed,
		})
		return
	}

	// 批准路径：立即在持锁状态下标记槽位为已消耗，彻底杜绝并发双花配对。
	sl.pendingClaim = nil
	sl.confirmCh = nil
	s.destroyLocked(sl)
	s.mu.Unlock()

	deviceToken, err := s.store.UpsertPairedDevice(
		r.Context(),
		ident.HostID,
		claim.DeviceID,
		claim.DeviceName,
		claim.BundleID,
		claim.DevicePubKey,
		now.UnixMilli(),
	)
	if err != nil {
		confirmCh <- confirmOutcome{approved: false}
		close(confirmCh)
		s.logger.Error("persist paired device failed", "hostId", ident.HostID, "deviceId", claim.DeviceID, "err", err)
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to persist paired device")
		return
	}

	confirmCh <- confirmOutcome{approved: true, deviceToken: deviceToken}
	close(confirmCh)

	writeJSON(w, http.StatusOK, ConfirmResponse{
		OK:       true,
		HostID:   ident.HostID,
		DeviceID: claim.DeviceID,
	})
}

func validateCreateRequest(req CreateRequest) error {
	if err := validateSafeID("hostId", req.HostID); err != nil {
		return err
	}
	if err := validateDisplayName("hostName", req.HostName); err != nil {
		return err
	}
	if req.OS != "darwin" && req.OS != "linux" {
		return fmt.Errorf("unsupported os %q", req.OS)
	}
	if !pubKeyPattern.MatchString(req.HostPubKey) {
		return errors.New("hostPubKey must be 43-char unpadded base64url")
	}
	if !hex64Pattern.MatchString(req.PairCodeHash) {
		return errors.New("pairCodeHash must be 64-char hex")
	}
	return nil
}

func validateClaimRequest(req ClaimRequest) error {
	if err := validateSafeID("hostId", req.HostID); err != nil {
		return err
	}
	if !hex64Pattern.MatchString(req.PairCodeHash) {
		return errors.New("pairCodeHash must be 64-char hex")
	}
	if err := validateSafeID("deviceId", req.DeviceID); err != nil {
		return err
	}
	if err := validateDisplayName("deviceName", req.DeviceName); err != nil {
		return err
	}
	if err := validateSafeID("bundleId", req.BundleID); err != nil {
		return err
	}
	if !pubKeyPattern.MatchString(req.DevicePubKey) {
		return errors.New("devicePubKey must be 43-char unpadded base64url")
	}
	if !base64URLPattern.MatchString(req.Proof) {
		return errors.New("proof must be valid unpadded base64url")
	}
	return nil
}

func validateSafeID(field, val string) error {
	if val == "" || len(val) > 128 {
		return fmt.Errorf("%s must be 1..128 chars", field)
	}
	for _, r := range val {
		if r < 0x21 || r > 0x7e {
			return fmt.Errorf("%s contains invalid characters", field)
		}
	}
	return nil
}

func validateDisplayName(field, val string) error {
	n := utf8.RuneCountInString(val)
	if n == 0 || n > 64 {
		return fmt.Errorf("%s must be 1..64 characters", field)
	}
	for _, r := range val {
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("%s contains control characters", field)
		}
	}
	return nil
}

func generateSlotID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return "pair_" + hex.EncodeToString(raw[:]), nil
}

func extractBearerToken(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) < 7 || !strings.EqualFold(auth[:7], "Bearer ") {
		return ""
	}
	return strings.TrimSpace(auth[7:])
}

func decodeStrictJSON(r *http.Request, dst any, maxBytes int64) error {
	limited := io.LimitReader(r.Body, maxBytes+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return fmt.Errorf("read request body: %w", err)
	}
	if int64(len(raw)) > maxBytes {
		return errors.New("request body too large")
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("invalid json payload: %w", err)
	}
	// 拒绝尾随多余 JSON 对象。
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return errors.New("unexpected trailing data in json body")
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(v); err != nil {
		return
	}
}

func writeError(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]any{
		"code":    code,
		"message": message,
	})
}
