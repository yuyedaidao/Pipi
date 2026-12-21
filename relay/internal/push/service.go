package push

import (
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
	EventPlannotatorOpened = "plannotator_opened"
	EventUIRequest         = "ui_request"
	EventTaskDone          = "task_done"
	EventTaskError         = "task_error"

	CategoryPlanReview = "PIPI_PLAN_REVIEW"
	CategoryUIConfirm  = "PIPI_UI_CONFIRM"
	CategoryTaskDone   = "PIPI_TASK_DONE"

	defaultDedupWindow     = 30 * time.Second
	defaultRateLimitWindow = time.Minute
	defaultRateLimitMax    = 10
	maxPushBodyBytes       = 32 * 1024
	maxTargetDevices       = 32
)

var (
	hexDeviceTokenPattern = regexp.MustCompile(`^[0-9a-fA-F]{32,256}$`)
	safeIdentifierPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
)

// RegisterRequest 对齐 PROTOCOL.md §6.1 的设备 APNs 注册请求体。
type RegisterRequest struct {
	DeviceID    string `json:"deviceId"`
	DeviceToken string `json:"deviceToken"`
	BundleID    string `json:"bundleId"`
	APNsEnv     string `json:"apnsEnv"`
}

// NotifyRequest 对齐 PROTOCOL.md §6.2 的脱敏推送触发白名单结构体。
// 严格禁止任何额外正文/代码/Plan 字段（解码器启用 DisallowUnknownFields）。
type NotifyRequest struct {
	HostID          string   `json:"hostId"`
	TargetDeviceIDs []string `json:"targetDeviceIds"`
	Event           string   `json:"event"`
	HostName        string   `json:"hostName"`
	ProjectName     string   `json:"projectName"`
	SessionID       *string  `json:"sessionId"`
	ReviewID        *string  `json:"reviewId"`
	RequestID       *string  `json:"requestId"`
}

// NotifyResponse 返回一次脱敏推送触发的分发统计。
type NotifyResponse struct {
	Sent        int `json:"sent"`
	Deduped     int `json:"deduped"`
	RateLimited int `json:"rateLimited"`
	Skipped     int `json:"skipped"`
	Invalidated int `json:"invalidated"`
	Failed      int `json:"failed"`
}

// APNsAlert / APNsAPS / APNsPipiData / APNsPayload 严格对齐 PROTOCOL.md §6.3 与 protocol_frames.json。
type APNsAlert struct {
	Title    string `json:"title"`
	Subtitle string `json:"subtitle"`
	Body     string `json:"body"`
}

type APNsAPS struct {
	Alert             APNsAlert `json:"alert"`
	Category          string    `json:"category"`
	Sound             string    `json:"sound"`
	InterruptionLevel string    `json:"interruption-level"`
	ThreadID          string    `json:"thread-id"`
}

type APNsPipiData struct {
	V         int     `json:"v"`
	Event     string  `json:"event"`
	HostID    string  `json:"hostId"`
	SessionID *string `json:"sessionId"`
	ReviewID  *string `json:"reviewId"`
	DeepLink  string  `json:"deepLink"`
}

type APNsPayload struct {
	APS  APNsAPS      `json:"aps"`
	Pipi APNsPipiData `json:"pipi"`
}

// Options 配置推送网关的 BundleID 校验、去重窗口与限频策略。
type Options struct {
	ExpectedBundleID string
	DedupWindow      time.Duration
	RateLimitWindow  time.Duration
	RateLimitMax     int
	Now              func() time.Time
	Logger           *slog.Logger
}

// Service 提供 /v1/push/register 与 /v1/push/notify HTTP 端点，并负责脱敏、去重、限频与 410 自动清理。
type Service struct {
	store            *store.Store
	sender           Sender
	expectedBundleID string
	dedupWindow      time.Duration
	rateLimitWindow  time.Duration
	rateLimitMax     int
	now              func() time.Time
	logger           *slog.Logger

	mu         sync.Mutex
	dedupSeen  map[string]time.Time
	rateEvents map[string][]time.Time
}

// NewService 创建集中 APNs 推送服务（sender 可为 nil，表示当前未启用 APNs 投递）。
func NewService(st *store.Store, sender Sender, opts Options) *Service {
	if opts.DedupWindow <= 0 {
		opts.DedupWindow = defaultDedupWindow
	}
	if opts.RateLimitWindow <= 0 {
		opts.RateLimitWindow = defaultRateLimitWindow
	}
	if opts.RateLimitMax <= 0 {
		opts.RateLimitMax = defaultRateLimitMax
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Service{
		store:            st,
		sender:           sender,
		expectedBundleID: opts.ExpectedBundleID,
		dedupWindow:      opts.DedupWindow,
		rateLimitWindow:  opts.RateLimitWindow,
		rateLimitMax:     opts.RateLimitMax,
		now:              opts.Now,
		logger:           opts.Logger,
		dedupSeen:        make(map[string]time.Time),
		rateEvents:       make(map[string][]time.Time),
	}
}

// RegisterRoutes 将 /v1/push/* 路由挂载至标准库 ServeMux。
func (s *Service) RegisterRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/push/register", s.handleRegister)
	mux.HandleFunc("POST /v1/push/notify", s.handleNotify)
}

func (s *Service) handleRegister(w http.ResponseWriter, r *http.Request) {
	ident, err := s.store.AuthenticateToken(r.Context(), extractBearerToken(r))
	if err != nil || ident.Role != store.RoleDevice {
		writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "device bearer token required")
		return
	}

	var req RegisterRequest
	if err := decodeStrictJSON(r, &req, maxPushBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if req.DeviceID != ident.DeviceID {
		writeError(w, http.StatusForbidden, "UNAUTHORIZED", "deviceId does not match authenticated token")
		return
	}
	if err := s.validateRegisterRequest(req); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}

	reg := store.PushRegistration{
		HostID:      ident.HostID,
		DeviceID:    ident.DeviceID,
		DeviceToken: strings.ToLower(req.DeviceToken),
		BundleID:    req.BundleID,
		APNsEnv:     req.APNsEnv,
		UpdatedAt:   s.now().UnixMilli(),
	}
	if err := s.store.UpsertPushRegistration(r.Context(), reg); err != nil {
		if errors.Is(err, store.ErrUnauthorized) {
			writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "device pairing revoked")
			return
		}
		s.logger.Error("save push registration failed", "hostId", ident.HostID, "deviceId", ident.DeviceID, "err", err)
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to save push registration")
		return
	}

	// 严禁在日志中打印 deviceToken 明文。
	s.logger.Info("apns device registered",
		"hostId", ident.HostID,
		"deviceId", ident.DeviceID,
		"bundleId", req.BundleID,
		"apnsEnv", req.APNsEnv,
	)

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"hostId":   ident.HostID,
		"deviceId": ident.DeviceID,
		"apnsEnv":  req.APNsEnv,
	})
}

func (s *Service) handleNotify(w http.ResponseWriter, r *http.Request) {
	ident, err := s.store.AuthenticateToken(r.Context(), extractBearerToken(r))
	if err != nil || ident.Role != store.RoleHost {
		writeError(w, http.StatusUnauthorized, "UNAUTHORIZED", "host bearer token required")
		return
	}

	var req NotifyRequest
	if err := decodeStrictJSON(r, &req, maxPushBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if req.HostID != ident.HostID {
		writeError(w, http.StatusForbidden, "UNAUTHORIZED", "hostId does not match authenticated token")
		return
	}
	if err := ValidateNotifyRequest(req); err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}
	if s.sender == nil {
		writeError(w, http.StatusServiceUnavailable, "APNS_DISABLED", "apns gateway is disabled on this relay")
		return
	}

	payload, err := BuildAPNsPayload(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, "INVALID_REQUEST", err.Error())
		return
	}

	regs, err := s.store.GetPushRegistrations(r.Context(), ident.HostID, req.TargetDeviceIDs)
	if err != nil {
		s.logger.Error("lookup push registrations failed", "hostId", ident.HostID, "err", err)
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to query push registrations")
		return
	}

	regByDevice := make(map[string]store.PushRegistration, len(regs))
	for _, reg := range regs {
		regByDevice[reg.DeviceID] = reg
	}

	var res NotifyResponse
	seenTarget := make(map[string]struct{}, len(req.TargetDeviceIDs))
	now := s.now()

	for _, deviceID := range req.TargetDeviceIDs {
		if _, dup := seenTarget[deviceID]; dup {
			continue
		}
		seenTarget[deviceID] = struct{}{}

		reg, ok := regByDevice[deviceID]
		if !ok {
			res.Skipped++
			continue
		}

		decision := s.checkAndRecordQuota(now, ident.HostID, deviceID, req)
		switch decision {
		case quotaDeduped:
			res.Deduped++
			continue
		case quotaRateLimited:
			res.RateLimited++
			continue
		}

		sendErr := s.sender.Send(r.Context(), reg.APNsEnv, reg.BundleID, reg.DeviceToken, payload)
		if sendErr == nil {
			res.Sent++
			s.logger.Info("apns push delivered",
				"hostId", ident.HostID,
				"deviceId", deviceID,
				"event", req.Event,
				"apnsEnv", reg.APNsEnv,
			)
			continue
		}

		if errors.Is(sendErr, ErrUnregisteredToken) {
			if delErr := s.store.DeletePushRegistration(r.Context(), ident.HostID, deviceID); delErr != nil {
				s.logger.Error("cleanup unregistered apns token failed",
					"hostId", ident.HostID,
					"deviceId", deviceID,
					"err", delErr,
				)
			}
			res.Invalidated++
			s.logger.Warn("apns token unregistered (HTTP 410); cleaned up",
				"hostId", ident.HostID,
				"deviceId", deviceID,
				"apnsEnv", reg.APNsEnv,
			)
			continue
		}

		res.Failed++
		s.logger.Warn("apns push failed",
			"hostId", ident.HostID,
			"deviceId", deviceID,
			"event", req.Event,
			"apnsEnv", reg.APNsEnv,
			"err", sendErr,
		)
	}

	writeJSON(w, http.StatusOK, res)
}

type quotaDecision int

const (
	quotaAllowed quotaDecision = iota
	quotaDeduped
	quotaRateLimited
)

func (s *Service) checkAndRecordQuota(now time.Time, hostID, deviceID string, req NotifyRequest) quotaDecision {
	dedupKey := strings.Join([]string{
		hostID,
		deviceID,
		req.Event,
		derefString(req.SessionID),
		derefString(req.ReviewID),
		derefString(req.RequestID),
	}, "|")
	rateKey := hostID + "|" + deviceID

	s.mu.Lock()
	defer s.mu.Unlock()

	// 惰性清理过期去重记录，避免长时间运行内存膨胀。
	if len(s.dedupSeen) > 4096 {
		for k, exp := range s.dedupSeen {
			if !now.Before(exp) {
				delete(s.dedupSeen, k)
			}
		}
	}

	if exp, ok := s.dedupSeen[dedupKey]; ok && now.Before(exp) {
		return quotaDeduped
	}

	cutoff := now.Add(-s.rateLimitWindow)
	history := s.rateEvents[rateKey]
	kept := history[:0]
	for _, ts := range history {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	if len(kept) >= s.rateLimitMax {
		s.rateEvents[rateKey] = kept
		return quotaRateLimited
	}

	s.dedupSeen[dedupKey] = now.Add(s.dedupWindow)
	s.rateEvents[rateKey] = append(kept, now)
	return quotaAllowed
}

func (s *Service) validateRegisterRequest(req RegisterRequest) error {
	if !safeIdentifierPattern.MatchString(req.DeviceID) {
		return errors.New("invalid deviceId")
	}
	if len(req.DeviceToken)%2 != 0 || !hexDeviceTokenPattern.MatchString(req.DeviceToken) {
		return errors.New("deviceToken must be even-length hex (32..256 chars)")
	}
	if !safeIdentifierPattern.MatchString(req.BundleID) {
		return errors.New("invalid bundleId")
	}
	if s.expectedBundleID != "" && req.BundleID != s.expectedBundleID {
		return fmt.Errorf("bundleId %q does not match configured bundle_id", req.BundleID)
	}
	if req.APNsEnv != "sandbox" && req.APNsEnv != "production" {
		return fmt.Errorf("apnsEnv must be 'sandbox' or 'production', got %q", req.APNsEnv)
	}
	return nil
}

// ValidateNotifyRequest 对脱敏推送请求执行严格白名单与长度/字符集校验，防止正文偷渡。
func ValidateNotifyRequest(req NotifyRequest) error {
	if !safeIdentifierPattern.MatchString(req.HostID) {
		return errors.New("invalid hostId")
	}
	if len(req.TargetDeviceIDs) == 0 || len(req.TargetDeviceIDs) > maxTargetDevices {
		return fmt.Errorf("targetDeviceIds must contain 1..%d entries", maxTargetDevices)
	}
	for _, id := range req.TargetDeviceIDs {
		if !safeIdentifierPattern.MatchString(id) {
			return errors.New("invalid deviceId in targetDeviceIds")
		}
	}
	if err := validateScrubbedLabel("hostName", req.HostName); err != nil {
		return err
	}
	if err := validateScrubbedLabel("projectName", req.ProjectName); err != nil {
		return err
	}
	if err := validateOptionalID("sessionId", req.SessionID); err != nil {
		return err
	}
	if err := validateOptionalID("reviewId", req.ReviewID); err != nil {
		return err
	}
	if err := validateOptionalID("requestId", req.RequestID); err != nil {
		return err
	}

	switch req.Event {
	case EventPlannotatorOpened:
		if derefString(req.ReviewID) == "" {
			return errors.New("reviewId is required for plannotator_opened event")
		}
	case EventUIRequest:
		if derefString(req.SessionID) == "" || derefString(req.RequestID) == "" {
			return errors.New("sessionId and requestId are required for ui_request event")
		}
	case EventTaskDone, EventTaskError:
		if derefString(req.SessionID) == "" {
			return fmt.Errorf("sessionId is required for %s event", req.Event)
		}
	default:
		return fmt.Errorf("unsupported push event %q", req.Event)
	}
	return nil
}

// BuildAPNsPayload 根据脱敏事件生成标准 APNs 载荷与 pipi:// DeepLink（对齐 PROTOCOL.md §6.3）。
func BuildAPNsPayload(req NotifyRequest) (APNsPayload, error) {
	if err := ValidateNotifyRequest(req); err != nil {
		return APNsPayload{}, err
	}

	var (
		title             string
		body              string
		category          string
		interruptionLevel string
		deepLink          string
	)

	switch req.Event {
	case EventPlannotatorOpened:
		title = "Plan 待审批 · " + req.HostName
		body = "计划已生成，点击解锁查看并进行批注或批准"
		category = CategoryPlanReview
		interruptionLevel = "time-sensitive"
		deepLink = "pipi://review/" + req.HostID + "/" + derefString(req.ReviewID)
	case EventUIRequest:
		title = "需要确认 · " + req.HostName
		body = "Agent 正在等待你的交互确认，点击解锁处理"
		category = CategoryUIConfirm
		interruptionLevel = "time-sensitive"
		deepLink = "pipi://session/" + req.HostID + "/" + derefString(req.SessionID)
	case EventTaskDone:
		title = "任务已完成 · " + req.HostName
		body = "远程任务已结束，点击查看结果"
		category = CategoryTaskDone
		interruptionLevel = "active"
		deepLink = "pipi://session/" + req.HostID + "/" + derefString(req.SessionID)
	case EventTaskError:
		title = "任务异常 · " + req.HostName
		body = "远程任务运行出错，点击查看详情"
		category = CategoryTaskDone
		interruptionLevel = "time-sensitive"
		deepLink = "pipi://session/" + req.HostID + "/" + derefString(req.SessionID)
	default:
		return APNsPayload{}, fmt.Errorf("unsupported push event %q", req.Event)
	}

	threadEntity := derefString(req.SessionID)
	if threadEntity == "" {
		threadEntity = derefString(req.ReviewID)
	}
	if threadEntity == "" {
		threadEntity = "general"
	}

	return APNsPayload{
		APS: APNsAPS{
			Alert: APNsAlert{
				Title:    title,
				Subtitle: req.ProjectName,
				Body:     body,
			},
			Category:          category,
			Sound:             "default",
			InterruptionLevel: interruptionLevel,
			ThreadID:          "pipi-" + shortHostPrefix(req.HostID) + "-" + threadEntity,
		},
		Pipi: APNsPipiData{
			V:         1,
			Event:     req.Event,
			HostID:    req.HostID,
			SessionID: req.SessionID,
			ReviewID:  req.ReviewID,
			DeepLink:  deepLink,
		},
	}, nil
}

func validateScrubbedLabel(field, val string) error {
	n := utf8.RuneCountInString(val)
	if n == 0 || n > 64 {
		return fmt.Errorf("%s must be 1..64 characters", field)
	}
	for _, r := range val {
		// 禁止换行、制表符及控制字符，阻断通过元数据字段偷渡多行代码或计划正文。
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("%s contains forbidden control characters", field)
		}
	}
	return nil
}

func validateOptionalID(field string, val *string) error {
	if val == nil || *val == "" {
		return nil
	}
	if !safeIdentifierPattern.MatchString(*val) {
		return fmt.Errorf("invalid %s format", field)
	}
	return nil
}

func shortHostPrefix(hostID string) string {
	if prefix, _, ok := strings.Cut(hostID, "-"); ok && prefix != "" {
		return prefix
	}
	if len(hostID) > 8 {
		return hostID[:8]
	}
	return hostID
}

func derefString(p *string) string {
	if p == nil {
		return ""
	}
	return *p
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
