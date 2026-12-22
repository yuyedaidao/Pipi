// Package push 提供 pipid 宿主机侧的脱敏 APNs 推送触发器（PROTOCOL.md §6.2 & ADR-05）。
//
// 安全与稳定性约束：
//   - 仅允许向 pipi-relay POST /v1/push/notify 发送白名单脱敏元数据（hostName/projectName/event/ID），
//     严禁任何代码、Prompt 或 Plan 正文离开 E2EE 信道；
//   - 支持独立跨 Agent Plannotator 审批（event="plannotator_opened" 且 sessionId == nil）；
//   - 内置宿主机本地 SQLite 去重（push_dedup）与滑动窗口限频，避免轮询抖动或异常循环刷屏。
package push

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

const (
	EventPlannotatorOpened = "plannotator_opened"
	EventUIRequest         = "ui_request"
	EventTaskDone          = "task_done"
	EventTaskError         = "task_error"

	defaultDedupTTL          = 30 * time.Second
	defaultRateLimitWindow   = time.Minute
	defaultRateLimitMax      = 10
	defaultLongTaskThreshold = 30 * time.Second
	defaultPushHTTPTimeout   = 10 * time.Second
	maxPushRespBytes         = 64 * 1024
	maxScrubbedLabelRunes    = 64
	maxTargetDevicesPerPush  = 32
)

// 编译期断言：daemon/internal/store.Store 满足本包所需的去重与设备查询接口。
var (
	_ DedupStore   = (*store.Store)(nil)
	_ DeviceLister = (*store.Store)(nil)
)

// DedupStore 抽象本地持久化推送去重存储。
type DedupStore interface {
	CheckAndRecordPushDedup(ctx context.Context, dedupKey string, nowMs, ttlMs int64) (bool, error)
}

// DeviceLister 抽象已配对未吊销移动设备查询能力。
type DeviceLister interface {
	ListPairedDevices(ctx context.Context, includeRevoked bool) ([]store.PairedDevice, error)
}

// RelaySender 抽象向 pipi-relay 投递脱敏推送请求的底层发送器（便于单元测试打桩）。
type RelaySender interface {
	SendNotify(ctx context.Context, req protocol.PushNotifyRequest) error
}

// HTTPRelaySender 通过 HTTP POST {relayURL}/v1/push/notify 向集中 APNs 网关触发推送。
type HTTPRelaySender struct {
	endpoint   string
	hostToken  string
	httpClient *http.Client
}

// NewHTTPRelaySender 创建对接 pipi-relay /v1/push/notify 的发送器。
func NewHTTPRelaySender(relayURL, hostToken string, httpClient *http.Client) (*HTTPRelaySender, error) {
	trimmedURL := strings.TrimRight(strings.TrimSpace(relayURL), "/")
	u, err := url.Parse(trimmedURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("invalid relay url %q", relayURL)
	}
	trimmedToken := strings.TrimSpace(hostToken)
	if trimmedToken == "" {
		return nil, errors.New("relay host token is required for push sender")
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: defaultPushHTTPTimeout}
	}
	return &HTTPRelaySender{
		endpoint:   trimmedURL + "/v1/push/notify",
		hostToken:  trimmedToken,
		httpClient: httpClient,
	}, nil
}

// SendNotify 向 pipi-relay 发送单次脱敏推送请求。
func (s *HTTPRelaySender) SendNotify(ctx context.Context, req protocol.PushNotifyRequest) error {
	encoded, err := json.Marshal(req)
	if err != nil {
		return fmt.Errorf("marshal push notify request: %w", err)
	}

	// #nosec G704 -- endpoint 在构造期校验并固定为配置的 pipi-relay /v1/push/notify。
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, s.endpoint, bytes.NewReader(encoded))
	if err != nil {
		return fmt.Errorf("build push notify request: %w", err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Authorization", "Bearer "+s.hostToken)

	// #nosec G704 -- 目标为可信 pipi-relay 网关地址。
	resp, err := s.httpClient.Do(httpReq)
	if err != nil {
		return fmt.Errorf("send push notify to relay failed: %w", err)
	}
	defer func() {
		if closeErr := resp.Body.Close(); closeErr != nil {
			return
		}
	}()

	raw, readErr := io.ReadAll(io.LimitReader(resp.Body, maxPushRespBytes))
	if readErr != nil {
		return fmt.Errorf("read push notify response: %w", readErr)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("relay push notify rejected (status=%d body=%q)", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	return nil
}

// DispatchOutcome 表示单次触发推送的判定结果，便于审计、监控与单元测试断言。
type DispatchOutcome string

const (
	OutcomeSent        DispatchOutcome = "sent"
	OutcomeNoDevices   DispatchOutcome = "skipped_no_devices"
	OutcomeShortTask   DispatchOutcome = "skipped_short_task"
	OutcomeDeduped     DispatchOutcome = "deduped"
	OutcomeRateLimited DispatchOutcome = "rate_limited"
	OutcomeDisabled    DispatchOutcome = "disabled"
)

// TriggerOptions 配置宿主机推送触发器的去重窗口、限频与长任务阈值。
type TriggerOptions struct {
	HostID            string
	HostName          string
	Sender            RelaySender
	DedupStore        DedupStore
	DeviceLister      DeviceLister
	DedupTTL          time.Duration
	RateLimitWindow   time.Duration
	RateLimitMax      int
	LongTaskThreshold time.Duration
	Now               func() time.Time
	Logger            *slog.Logger
}

// Trigger 负责将宿主机事件脱敏、去重、限频后投递给 pipi-relay APNs 网关（并发安全）。
type Trigger struct {
	hostID            string
	hostName          string
	sender            RelaySender
	dedupStore        DedupStore
	deviceLister      DeviceLister
	dedupTTL          time.Duration
	rateLimitWindow   time.Duration
	rateLimitMax      int
	longTaskThreshold time.Duration
	now               func() time.Time
	logger            *slog.Logger

	mu         sync.Mutex
	memDedup   map[string]time.Time // 当未注入 SQLite DedupStore 时的内存兜底去重
	rateEvents []time.Time
}

// NewTrigger 创建宿主机推送触发器（Sender 为 nil 时进入静默禁用模式）。
func NewTrigger(opts TriggerOptions) *Trigger {
	if opts.DedupTTL <= 0 {
		opts.DedupTTL = defaultDedupTTL
	}
	if opts.RateLimitWindow <= 0 {
		opts.RateLimitWindow = defaultRateLimitWindow
	}
	if opts.RateLimitMax <= 0 {
		opts.RateLimitMax = defaultRateLimitMax
	}
	if opts.LongTaskThreshold <= 0 {
		opts.LongTaskThreshold = defaultLongTaskThreshold
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Trigger{
		hostID:            strings.TrimSpace(opts.HostID),
		hostName:          SanitizeLabel(opts.HostName, "Pipi-Host"),
		sender:            opts.Sender,
		dedupStore:        opts.DedupStore,
		deviceLister:      opts.DeviceLister,
		dedupTTL:          opts.DedupTTL,
		rateLimitWindow:   opts.RateLimitWindow,
		rateLimitMax:      opts.RateLimitMax,
		longTaskThreshold: opts.LongTaskThreshold,
		now:               opts.Now,
		logger:            opts.Logger,
		memDedup:          make(map[string]time.Time),
	}
}

// NotifyPlannotatorOpened 在检测到新的 Plannotator 审批实例时触发脱敏推送（支持 sessionId == nil 独立审批）。
func (t *Trigger) NotifyPlannotatorOpened(ctx context.Context, projectName string, sessionID *string, reviewID string) (DispatchOutcome, error) {
	trimmedReview := strings.TrimSpace(reviewID)
	if trimmedReview == "" {
		return "", errors.New("reviewId is required for plannotator_opened push")
	}
	fallbackProj := "Standalone"
	if sessionID != nil && strings.TrimSpace(*sessionID) != "" {
		fallbackProj = "Project"
	}
	return t.dispatch(ctx, EventPlannotatorOpened, SanitizeLabel(projectName, fallbackProj), cloneStringPtr(sessionID), &trimmedReview, nil)
}

// NotifyUIRequest 在无在线移动端时触发阻塞型 extension_ui_request 推送唤醒。
func (t *Trigger) NotifyUIRequest(ctx context.Context, projectName, sessionID, requestID string) (DispatchOutcome, error) {
	trimmedSession := strings.TrimSpace(sessionID)
	trimmedReq := strings.TrimSpace(requestID)
	if trimmedSession == "" || trimmedReq == "" {
		return "", errors.New("sessionId and requestId are required for ui_request push")
	}
	return t.dispatch(ctx, EventUIRequest, SanitizeLabel(projectName, "Project"), &trimmedSession, nil, &trimmedReq)
}

// NotifyTaskFinished 在长任务完成（耗时 >= LongTaskThreshold）或异常报错时触发脱敏推送。
func (t *Trigger) NotifyTaskFinished(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (DispatchOutcome, error) {
	trimmedSession := strings.TrimSpace(sessionID)
	if trimmedSession == "" {
		return "", errors.New("sessionId is required for task finished push")
	}
	if !isError && duration < t.longTaskThreshold {
		return OutcomeShortTask, nil
	}
	event := EventTaskDone
	if isError {
		event = EventTaskError
	}
	return t.dispatch(ctx, event, SanitizeLabel(projectName, "Project"), &trimmedSession, nil, nil)
}

func (t *Trigger) dispatch(
	ctx context.Context,
	event, projectName string,
	sessionID, reviewID, requestID *string,
) (DispatchOutcome, error) {
	if t == nil || t.sender == nil || t.hostID == "" {
		return OutcomeDisabled, nil
	}

	targetDeviceIDs, err := t.resolveTargetDevices(ctx)
	if err != nil {
		return "", fmt.Errorf("list paired devices for push: %w", err)
	}
	if len(targetDeviceIDs) == 0 {
		return OutcomeNoDevices, nil
	}

	now := t.now()
	dedupKey := strings.Join([]string{
		t.hostID,
		event,
		derefStr(sessionID),
		derefStr(reviewID),
		derefStr(requestID),
	}, "|")

	allowed, err := t.checkDedup(ctx, dedupKey, now)
	if err != nil {
		return "", fmt.Errorf("check push dedup: %w", err)
	}
	if !allowed {
		t.logger.Debug("push suppressed by local dedup", "event", event, "reviewId", derefStr(reviewID), "sessionId", derefStr(sessionID))
		return OutcomeDeduped, nil
	}

	if !t.allowRate(now) {
		t.logger.Warn("push suppressed by local rate limit", "event", event)
		return OutcomeRateLimited, nil
	}

	req := protocol.PushNotifyRequest{
		HostID:          t.hostID,
		TargetDeviceIDs: targetDeviceIDs,
		Event:           event,
		HostName:        t.hostName,
		ProjectName:     projectName,
		SessionID:       sessionID,
		ReviewID:        reviewID,
		RequestID:       requestID,
	}
	if err := t.sender.SendNotify(ctx, req); err != nil {
		t.logger.Warn("relay push notify failed", "event", event, "err", err)
		return "", err
	}

	t.logger.Info("scrubbed push notification dispatched",
		"event", event,
		"project", projectName,
		"deviceCount", len(targetDeviceIDs),
		"standaloneReview", event == EventPlannotatorOpened && sessionID == nil,
	)
	return OutcomeSent, nil
}

func (t *Trigger) resolveTargetDevices(ctx context.Context) ([]string, error) {
	if t.deviceLister == nil {
		return nil, nil
	}
	devices, err := t.deviceLister.ListPairedDevices(ctx, false)
	if err != nil {
		return nil, err
	}
	ids := make([]string, 0, min(len(devices), maxTargetDevicesPerPush))
	for _, d := range devices {
		if d.Revoked || strings.TrimSpace(d.DeviceID) == "" {
			continue
		}
		ids = append(ids, d.DeviceID)
		if len(ids) >= maxTargetDevicesPerPush {
			break
		}
	}
	return ids, nil
}

func (t *Trigger) checkDedup(ctx context.Context, dedupKey string, now time.Time) (bool, error) {
	if t.dedupStore != nil {
		return t.dedupStore.CheckAndRecordPushDedup(ctx, dedupKey, now.UnixMilli(), t.dedupTTL.Milliseconds())
	}

	t.mu.Lock()
	defer t.mu.Unlock()

	if len(t.memDedup) > 1024 {
		for k, exp := range t.memDedup {
			if !now.Before(exp) {
				delete(t.memDedup, k)
			}
		}
	}
	if exp, ok := t.memDedup[dedupKey]; ok && now.Before(exp) {
		return false, nil
	}
	t.memDedup[dedupKey] = now.Add(t.dedupTTL)
	return true, nil
}

func (t *Trigger) allowRate(now time.Time) bool {
	t.mu.Lock()
	defer t.mu.Unlock()

	cutoff := now.Add(-t.rateLimitWindow)
	kept := t.rateEvents[:0]
	for _, ts := range t.rateEvents {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	if len(kept) >= t.rateLimitMax {
		t.rateEvents = kept
		return false
	}
	t.rateEvents = append(kept, now)
	return true
}

// SanitizeLabel 严格清洗推送元数据标签：剔除换行/控制字符、截断至 64 字符、空值回退安全默认值。
// 保证与 relay/internal/push/service.go 的 validateScrubbedLabel 白名单校验 100% 对齐。
func SanitizeLabel(raw, fallback string) string {
	var sb strings.Builder
	sb.Grow(min(len(raw), maxScrubbedLabelRunes))
	count := 0
	for _, r := range strings.TrimSpace(raw) {
		if r < 0x20 || r == 0x7f {
			continue
		}
		sb.WriteRune(r)
		count++
		if count >= maxScrubbedLabelRunes {
			break
		}
	}
	out := strings.TrimSpace(sb.String())
	if out == "" {
		out = fallback
	}
	if utf8.RuneCountInString(out) > maxScrubbedLabelRunes {
		runes := []rune(out)
		return string(runes[:maxScrubbedLabelRunes])
	}
	return out
}

func derefStr(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

func cloneStringPtr(p *string) *string {
	if p == nil {
		return nil
	}
	trimmed := strings.TrimSpace(*p)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}
