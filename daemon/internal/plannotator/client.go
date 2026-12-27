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
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	defaultAdapterHTTPTimeout = 10 * time.Second
	maxPlanResponseBytes      = 16 * 1024 * 1024 // 与 Pi RPC 对齐的 16MB 计划正文上限
	maxAckResponseBytes       = 256 * 1024
)

// ReviewLookup 抽象活跃 Plannotator 白名单查询能力（由 Watcher 实现）。
type ReviewLookup interface {
	Lookup(reviewID string) (ActiveReview, bool)
}

// AdapterOptions 配置 Plannotator 本地 JSON 适配器。
type AdapterOptions struct {
	Lookup       ReviewLookup
	HTTPClient   *http.Client
	OnDeadReview func(reviewID string)
	Logger       *slog.Logger
}

// cachedReviewMeta 缓存 GET /api/plan 返回的乐观锁与路由元信息（对齐 docs/spike-findings.md §3.3 & §3.4）。
type cachedReviewMeta struct {
	mode          string
	serverSession string
	planRevision  *int
}

// Adapter 隔离全部本地 Plannotator HTTP API 调用，强制执行白名单与 127.0.0.1 防 SSRF 边界。
type Adapter struct {
	lookup       ReviewLookup
	httpClient   *http.Client
	onDeadReview func(reviewID string)
	logger       *slog.Logger

	mu    sync.RWMutex
	cache map[string]cachedReviewMeta
}

// NewAdapter 创建 Plannotator 本地 JSON 适配器。
func NewAdapter(opts AdapterOptions) (*Adapter, error) {
	if opts.Lookup == nil {
		return nil, errors.New("plannotator adapter requires non-nil ReviewLookup")
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	client := opts.HTTPClient
	if client == nil {
		client = newLoopbackOnlyHTTPClient(defaultAdapterHTTPTimeout)
	} else {
		// 即使调用方注入自定义 HTTPClient（如单测内存 RoundTripper），也强制禁用重定向以守住防 SSRF 红线。
		cloned := *client
		cloned.CheckRedirect = denyRedirectPolicy
		client = &cloned
	}
	return &Adapter{
		lookup:       opts.Lookup,
		httpClient:   client,
		onDeadReview: opts.OnDeadReview,
		logger:       opts.Logger,
		cache:        make(map[string]cachedReviewMeta),
	}, nil
}

// ClearCache 清理指定已关闭 reviewId 的乐观锁缓存（在 Watcher 收到 closed 事件时调用）。
func (a *Adapter) ClearCache(reviewID string) {
	a.mu.Lock()
	delete(a.cache, reviewID)
	a.mu.Unlock()
}

// FetchPlan 调用本地 GET /api/plan 拉取计划 Markdown 原文与元信息，并缓存 mode/serverSession/planRevision。
func (a *Adapter) FetchPlan(ctx context.Context, reviewID, replyTo string) (protocol.ReviewDetailPayload, error) {
	review, baseURL, err := a.resolveActiveTarget(reviewID)
	if err != nil {
		return protocol.ReviewDetailPayload{}, err
	}

	raw, status, err := a.doLocalRequest(ctx, http.MethodGet, baseURL+"/api/plan", nil, maxPlanResponseBytes)
	if err != nil {
		if a.evictIfConnectionRefused(reviewID, err) {
			return protocol.ReviewDetailPayload{}, ErrReviewNotFound
		}
		return protocol.ReviewDetailPayload{}, err
	}
	if status == http.StatusNotFound {
		return protocol.ReviewDetailPayload{}, ErrReviewNotFound
	}
	if status < 200 || status >= 300 {
		return protocol.ReviewDetailPayload{}, fmt.Errorf("%w: GET /api/plan returned HTTP %d", ErrAdapterFailed, status)
	}

	var resp upstreamPlanResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return protocol.ReviewDetailPayload{}, fmt.Errorf("%w: decode /api/plan response: %w", ErrAdapterFailed, err)
	}

	mode := normalizeMode(resp.Mode)
	if mode == "unknown" {
		mode = review.Mode
	}

	target := strings.TrimSpace(resp.FilePath)
	if target == "" {
		target = strings.TrimSpace(resp.PlanPath)
	}
	if target == "" {
		target = review.Target
	}

	title := strings.TrimSpace(resp.Title)
	if title == "" {
		title = extractMarkdownHeading(resp.Plan)
	}
	if title == "" {
		title = review.Title
	}

	// plan 模式默认可审批；annotate 模式需上游 gate=true（对齐 docs/spike-findings.md §3.2）。
	canApprove := mode != "annotate"
	if resp.Gate != nil {
		canApprove = *resp.Gate
	} else if resp.CanApprove != nil {
		canApprove = *resp.CanApprove
	}

	annotations := make([]protocol.ReviewAnnotation, 0, len(resp.ExistingAnnotations)+len(resp.Annotations))
	for _, ann := range resp.ExistingAnnotations {
		annotations = append(annotations, ann.toProtocol())
	}
	for _, ann := range resp.Annotations {
		annotations = append(annotations, ann.toProtocol())
	}

	a.saveCache(reviewID, cachedReviewMeta{
		mode:          mode,
		serverSession: strings.TrimSpace(resp.ServerSession),
		planRevision:  cloneIntPtr(resp.PlanRevision),
	})

	a.logger.Info("fetched plannotator plan",
		"reviewId", reviewID,
		"mode", mode,
		"markdownBytes", len(resp.Plan),
		"canApprove", canApprove,
		"standalone", review.SessionID == nil,
	)

	return protocol.ReviewDetailPayload{
		ReplyTo:             replyTo,
		ReviewID:            reviewID,
		Mode:                mode,
		Title:               title,
		Target:              target,
		Markdown:            resp.Plan,
		CanApprove:          canApprove,
		ExistingAnnotations: annotations,
	}, nil
}

// Approve 调用本地 POST /api/approve 放行指定评审（自动附带缓存的 serverSession / planRevision）。
func (a *Adapter) Approve(ctx context.Context, req protocol.ReviewApprovePayload) error {
	review, baseURL, err := a.resolveActiveTarget(req.ReviewID)
	if err != nil {
		return err
	}

	meta, ok := a.loadCache(req.ReviewID)
	if !ok {
		// 若客户端尚未先调用 FetchPlan（或重启后缓存为空），先轻量拉取一次以获取 serverSession 乐观锁。
		if _, fetchErr := a.FetchPlan(ctx, req.ReviewID, ""); fetchErr != nil {
			return fetchErr
		}
		meta, _ = a.loadCache(req.ReviewID)
	}

	body := make(map[string]any)
	if meta.serverSession != "" {
		body["serverSession"] = meta.serverSession
	}
	if meta.planRevision != nil {
		body["planRevision"] = *meta.planRevision
	}
	if req.Note != nil {
		if trimmed := strings.TrimSpace(*req.Note); trimmed != "" {
			body["feedback"] = trimmed
		}
	}

	_, status, err := a.doLocalRequest(ctx, http.MethodPost, baseURL+"/api/approve", body, maxAckResponseBytes)
	if err != nil {
		if a.evictIfConnectionRefused(req.ReviewID, err) {
			return ErrReviewNotFound
		}
		return err
	}
	if err := mapMutationStatus("/api/approve", status); err != nil {
		return err
	}

	a.ClearCache(req.ReviewID)
	a.logger.Info("approved plannotator review",
		"reviewId", req.ReviewID,
		"mode", meta.mode,
		"standalone", review.SessionID == nil,
	)
	return nil
}

// Deny 将手机端提交的总评、段落批注与 :::question 回答格式化为结构化反馈并提交。
// 严格遵循 docs/spike-findings.md §3.3：plan 模式走 POST /api/deny，annotate 模式走 POST /api/feedback。
func (a *Adapter) Deny(ctx context.Context, req protocol.ReviewDenyPayload) error {
	review, baseURL, err := a.resolveActiveTarget(req.ReviewID)
	if err != nil {
		return err
	}

	feedback := FormatDenyFeedback(req.Summary, req.Comments, req.Answers)
	if strings.TrimSpace(feedback) == "" {
		return fmt.Errorf("%w: summary, comments, or answers must be non-empty", ErrInvalidReviewInput)
	}

	meta, ok := a.loadCache(req.ReviewID)
	if !ok {
		if _, fetchErr := a.FetchPlan(ctx, req.ReviewID, ""); fetchErr != nil {
			return fetchErr
		}
		meta, _ = a.loadCache(req.ReviewID)
	}

	mode := meta.mode
	if mode == "" || mode == "unknown" {
		mode = review.Mode
	}

	endpoint := "/api/deny"
	body := map[string]any{
		"feedback": feedback,
	}
	if meta.serverSession != "" {
		body["serverSession"] = meta.serverSession
	}

	if mode == "annotate" {
		endpoint = "/api/feedback"
		body["annotations"] = buildUpstreamAnnotations(req.Comments)
	} else {
		if meta.planRevision != nil {
			body["planRevision"] = *meta.planRevision
		}
		if strings.TrimSpace(req.Summary) == "" && len(req.Comments) == 0 && len(req.Answers) > 0 {
			body["answersOnly"] = true
		}
	}

	_, status, err := a.doLocalRequest(ctx, http.MethodPost, baseURL+endpoint, body, maxAckResponseBytes)
	if err != nil {
		if a.evictIfConnectionRefused(req.ReviewID, err) {
			return ErrReviewNotFound
		}
		return err
	}
	if err := mapMutationStatus(endpoint, status); err != nil {
		return err
	}

	a.ClearCache(req.ReviewID)
	a.logger.Info("submitted plannotator feedback/deny",
		"reviewId", req.ReviewID,
		"mode", mode,
		"endpoint", endpoint,
		"commentCount", len(req.Comments),
		"answerCount", len(req.Answers),
		"standalone", review.SessionID == nil,
	)
	return nil
}

// FormatDenyFeedback 将移动端提交的总评、段落批注与 :::question 答案格式化为清晰的 Markdown 反馈文本。
func FormatDenyFeedback(summary string, comments []protocol.ReviewComment, answers []protocol.ReviewAnswer) string {
	var parts []string
	if trimmed := strings.TrimSpace(summary); trimmed != "" {
		parts = append(parts, trimmed)
	}

	if len(comments) > 0 {
		var sb strings.Builder
		sb.WriteString("## Inline Comments\n")
		idx := 0
		for _, c := range comments {
			commentText := strings.TrimSpace(c.Comment)
			if commentText == "" {
				continue
			}
			idx++
			quote := strings.TrimSpace(c.Quote)
			if quote != "" {
				fmt.Fprintf(&sb, "%d. > %s\n   Comment: %s\n", idx, strings.ReplaceAll(quote, "\n", " "), commentText)
			} else {
				fmt.Fprintf(&sb, "%d. %s\n", idx, commentText)
			}
		}
		if idx > 0 {
			parts = append(parts, strings.TrimSpace(sb.String()))
		}
	}

	if len(answers) > 0 {
		var sb strings.Builder
		sb.WriteString("## Question Answers\n")
		idx := 0
		for _, ans := range answers {
			q := strings.TrimSpace(ans.Question)
			if q == "" && len(ans.Selected) == 0 && strings.TrimSpace(ans.Note) == "" {
				continue
			}
			idx++
			fmt.Fprintf(&sb, "%d. **%s**: %s", idx, q, strings.Join(ans.Selected, ", "))
			if note := strings.TrimSpace(ans.Note); note != "" {
				fmt.Fprintf(&sb, " (Note: %s)", note)
			}
			sb.WriteByte('\n')
		}
		if idx > 0 {
			parts = append(parts, strings.TrimSpace(sb.String()))
		}
	}

	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func (a *Adapter) evictIfConnectionRefused(reviewID string, err error) bool {
	if !errors.Is(err, syscall.ECONNREFUSED) {
		return false
	}
	a.ClearCache(reviewID)
	if a.onDeadReview != nil {
		a.onDeadReview(reviewID)
	}
	a.logger.Info("evicted unreachable local plannotator review", "reviewId", reviewID)
	return true
}

func (a *Adapter) resolveActiveTarget(reviewID string) (ActiveReview, string, error) {
	trimmed := strings.TrimSpace(reviewID)
	if trimmed == "" {
		return ActiveReview{}, "", fmt.Errorf("%w: reviewId is required", ErrInvalidReviewInput)
	}
	review, ok := a.lookup.Lookup(trimmed)
	if !ok {
		return ActiveReview{}, "", ErrReviewNotFound
	}
	baseURL, _, err := ValidateLoopbackURL(review.BaseURL, review.Port)
	if err != nil {
		return ActiveReview{}, "", err
	}
	return review, baseURL, nil
}

func (a *Adapter) doLocalRequest(ctx context.Context, method, targetURL string, payload any, maxBytes int64) ([]byte, int, error) {
	var bodyReader io.Reader
	if payload != nil {
		encoded, err := json.Marshal(payload)
		if err != nil {
			return nil, 0, fmt.Errorf("%w: marshal request body: %w", ErrAdapterFailed, err)
		}
		bodyReader = bytes.NewReader(encoded)
	}

	// #nosec G704 -- targetURL 经 resolveActiveTarget 二次校验为 http://127.0.0.1:<port>，且传输层限制仅拨号 loopback。
	req, err := http.NewRequestWithContext(ctx, method, targetURL, bodyReader)
	if err != nil {
		return nil, 0, fmt.Errorf("%w: build local request: %w", ErrAdapterFailed, err)
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	// #nosec G704 -- 本地 127.0.0.1 Plannotator 适配器请求，已禁重定向并在 Dial 层锁死 loopback。
	resp, err := a.httpClient.Do(req)
	if err != nil {
		if errors.Is(err, ErrSSRFBlocked) {
			return nil, 0, err
		}
		return nil, 0, fmt.Errorf("%w: request %s failed: %w", ErrAdapterFailed, method, err)
	}
	defer func() {
		if closeErr := resp.Body.Close(); closeErr != nil {
			return
		}
	}()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return nil, resp.StatusCode, fmt.Errorf("%w: read response body: %w", ErrAdapterFailed, err)
	}
	if int64(len(raw)) > maxBytes {
		return nil, resp.StatusCode, fmt.Errorf("%w: response body exceeds %d bytes", ErrAdapterFailed, maxBytes)
	}
	return raw, resp.StatusCode, nil
}

func mapMutationStatus(endpoint string, status int) error {
	switch {
	case status >= 200 && status < 300:
		return nil
	case status == http.StatusConflict:
		return ErrReviewStale
	case status == http.StatusNotFound:
		return ErrReviewNotFound
	default:
		return fmt.Errorf("%w: POST %s returned HTTP %d", ErrAdapterFailed, endpoint, status)
	}
}

func (a *Adapter) saveCache(reviewID string, meta cachedReviewMeta) {
	a.mu.Lock()
	a.cache[reviewID] = meta
	a.mu.Unlock()
}

func (a *Adapter) loadCache(reviewID string) (cachedReviewMeta, bool) {
	a.mu.RLock()
	meta, ok := a.cache[reviewID]
	a.mu.RUnlock()
	if !ok {
		return cachedReviewMeta{}, false
	}
	meta.planRevision = cloneIntPtr(meta.planRevision)
	return meta, true
}

// newLoopbackOnlyHTTPClient 构建禁用重定向且仅允许连接本机 loopback IP 的 http.Client（传输层防 SSRF 兜底）。
func newLoopbackOnlyHTTPClient(timeout time.Duration) *http.Client {
	dialer := &net.Dialer{
		Timeout:   5 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	tr := &http.Transport{
		Proxy: nil, // 严禁经由系统 HTTP_PROXY 转发本地 127.0.0.1 请求
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, _, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, fmt.Errorf("%w: invalid dial address %q", ErrSSRFBlocked, addr)
			}
			ip := net.ParseIP(host)
			if ip == nil || !ip.IsLoopback() {
				return nil, fmt.Errorf("%w: refusing non-loopback dial to %q", ErrSSRFBlocked, host)
			}
			return dialer.DialContext(ctx, network, addr)
		},
	}
	return &http.Client{
		Transport:     tr,
		Timeout:       timeout,
		CheckRedirect: denyRedirectPolicy,
	}
}

func denyRedirectPolicy(*http.Request, []*http.Request) error {
	return fmt.Errorf("%w: redirects are disabled for local plannotator calls", ErrSSRFBlocked)
}

type upstreamPlanResponse struct {
	Plan                string               `json:"plan"`
	Mode                string               `json:"mode"`
	Title               string               `json:"title"`
	FilePath            string               `json:"filePath"`
	PlanPath            string               `json:"planPath"`
	ProjectRoot         string               `json:"projectRoot"`
	RepoInfo            *upstreamRepoInfo    `json:"repoInfo"`
	ServerSession       string               `json:"serverSession"`
	PlanRevision        *int                 `json:"planRevision"`
	Gate                *bool                `json:"gate"`
	CanApprove          *bool                `json:"canApprove"`
	ExistingAnnotations []upstreamAnnotation `json:"existingAnnotations"`
	Annotations         []upstreamAnnotation `json:"annotations"`
}

type upstreamRepoInfo struct {
	Display string `json:"display"`
}

type upstreamAnnotation struct {
	ID           string `json:"id"`
	Quote        string `json:"quote"`
	OriginalText string `json:"originalText"`
	Comment      string `json:"comment"`
	Text         string `json:"text"`
}

func (u upstreamAnnotation) toProtocol() protocol.ReviewAnnotation {
	quote := u.Quote
	if quote == "" {
		quote = u.OriginalText
	}
	comment := u.Comment
	if comment == "" {
		comment = u.Text
	}
	return protocol.ReviewAnnotation{
		ID:      u.ID,
		Quote:   quote,
		Comment: comment,
	}
}

func buildUpstreamAnnotations(comments []protocol.ReviewComment) []map[string]any {
	out := make([]map[string]any, 0, len(comments))
	for _, c := range comments {
		if strings.TrimSpace(c.Comment) == "" {
			continue
		}
		out = append(out, map[string]any{
			"blockId":      c.BlockID,
			"originalText": c.Quote,
			"text":         strings.TrimSpace(c.Comment),
		})
	}
	return out
}

func cloneIntPtr(p *int) *int {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}
