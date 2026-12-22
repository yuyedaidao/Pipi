package plannotator

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestValidateLoopbackURL_AntiSSRF(t *testing.T) {
	t.Parallel()

	allowed := []struct {
		raw      string
		port     int
		expected string
	}{
		{"http://127.0.0.1:19441", 0, "http://127.0.0.1:19441"},
		{"http://localhost:19441", 0, "http://127.0.0.1:19441"},
		{"http://localhost:19441/", 0, "http://127.0.0.1:19441"},
		{"http://[::1]:19441", 0, "http://127.0.0.1:19441"},
		{"", 19441, "http://127.0.0.1:19441"},
	}
	for _, tc := range allowed {
		got, port, err := ValidateLoopbackURL(tc.raw, tc.port)
		if err != nil {
			t.Fatalf("expected allowed url (%q, %d), got err: %v", tc.raw, tc.port, err)
		}
		if got != tc.expected || port != 19441 {
			t.Fatalf("unexpected normalized url=%q port=%d, want %q / 19441", got, port, tc.expected)
		}
	}

	blocked := []struct {
		name string
		raw  string
		port int
	}{
		{"aws_metadata", "http://169.254.169.254:80", 0},
		{"lan_ip", "http://192.168.1.10:19441", 0},
		{"private_10", "http://10.0.0.2:19441", 0},
		{"external_domain", "http://evil.example.com:19441", 0},
		{"https_scheme", "https://127.0.0.1:19441", 0},
		{"file_scheme", "file:///etc/passwd", 0},
		{"userinfo_spoof", "http://127.0.0.1@evil.com:19441", 0},
		{"unexpected_path", "http://127.0.0.1:19441/admin", 0},
		{"query_injection", "http://127.0.0.1:19441?next=evil", 0},
		{"invalid_port", "http://127.0.0.1:70000", 0},
		{"missing_port", "http://127.0.0.1", 0},
		{"empty_and_zero_port", "", 0},
	}
	for _, tc := range blocked {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if _, _, err := ValidateLoopbackURL(tc.raw, tc.port); !errors.Is(err, ErrSSRFBlocked) {
				t.Fatalf("expected ErrSSRFBlocked for %q, got %v", tc.raw, err)
			}
		})
	}
}

func TestDeriveReviewID(t *testing.T) {
	t.Parallel()

	id, err := DeriveReviewID(SessionEntry{PID: 31304, Port: 19441}, 19441)
	if err != nil || id != "pn-31304-19441" {
		t.Fatalf("expected pn-31304-19441, got %q err=%v", id, err)
	}

	id, err = DeriveReviewID(SessionEntry{ReviewID: "pn-explicit-1", PID: 1, Port: 1}, 1)
	if err != nil || id != "pn-explicit-1" {
		t.Fatalf("expected explicit reviewId, got %q err=%v", id, err)
	}

	if _, err := DeriveReviewID(SessionEntry{ReviewID: "../escape"}, 19441); !errors.Is(err, ErrInvalidReviewInput) {
		t.Fatalf("expected ErrInvalidReviewInput for unsafe reviewId, got %v", err)
	}
}

func TestWatcher_LifecycleStandaloneAndAntiSSRF(t *testing.T) {
	t.Parallel()

	var (
		mu      sync.Mutex
		entries []SessionEntry
	)
	setEntries := func(next []SessionEntry) {
		mu.Lock()
		entries = next
		mu.Unlock()
	}

	boundSession := "sess_bound_01"
	w := NewWatcher(WatcherOptions{
		Discover: func(_ context.Context) ([]SessionEntry, error) {
			mu.Lock()
			defer mu.Unlock()
			out := make([]SessionEntry, len(entries))
			copy(out, entries)
			return out, nil
		},
		MatchSession: func(entry SessionEntry) *string {
			if strings.Contains(entry.Target, "/bound/") {
				return &boundSession
			}
			// 未匹配返回 nil，表示独立跨 Agent 审批（终端原生 pi / Claude Code / OpenCode）。
			return nil
		},
		Now: func() time.Time { return time.UnixMilli(1797600150000) },
	})

	setEntries([]SessionEntry{
		{
			Mode:    "plan",
			Target:  "/Users/wyq/bound/plan.md",
			URL:     "http://localhost:19441",
			Port:    19441,
			PID:     1001,
			Project: "Pipi",
			Label:   "Bound Plan",
		},
		{
			Mode:    "annotate",
			Target:  "/Users/wyq/standalone/claude_plan.md",
			URL:     "http://127.0.0.1:19442",
			Port:    19442,
			PID:     1002,
			Project: "OtherRepo",
			Label:   "Standalone Plan",
		},
		{
			// 恶意非本机地址必须被直接过滤，绝不进入白名单。
			Mode: "plan",
			URL:  "http://169.254.169.254:80",
			Port: 80,
			PID:  9999,
		},
	})

	if err := w.PollOnce(context.Background()); err != nil {
		t.Fatalf("PollOnce failed: %v", err)
	}
	if w.ActiveCount() != 2 {
		t.Fatalf("expected 2 valid active reviews, got %d", w.ActiveCount())
	}

	ev1 := <-w.Events()
	ev2 := <-w.Events()
	if ev1.Kind != WatcherEventOpened || ev2.Kind != WatcherEventOpened {
		t.Fatalf("expected two opened events, got %v / %v", ev1.Kind, ev2.Kind)
	}

	boundReview, ok := w.Lookup("pn-1001-19441")
	if !ok || boundReview.SessionID == nil || *boundReview.SessionID != boundSession {
		t.Fatalf("expected bound review with sessionId=%q, got %+v ok=%v", boundSession, boundReview, ok)
	}
	standaloneReview, ok := w.Lookup("pn-1002-19442")
	if !ok || standaloneReview.SessionID != nil {
		t.Fatalf("expected standalone review with sessionId=nil, got %+v ok=%v", standaloneReview, ok)
	}
	if _, ok := w.Lookup("pn-9999-80"); ok {
		t.Fatal("unsafe SSRF entry must not enter active allowlist")
	}

	// 关闭独立审批实例，验证白名单清除与 closed 事件。
	setEntries([]SessionEntry{
		{
			Mode:    "plan",
			Target:  "/Users/wyq/bound/plan.md",
			URL:     "http://localhost:19441",
			Port:    19441,
			PID:     1001,
			Project: "Pipi",
			Label:   "Bound Plan",
		},
	})
	if err := w.PollOnce(context.Background()); err != nil {
		t.Fatalf("second PollOnce failed: %v", err)
	}
	closedEv := <-w.Events()
	if closedEv.Kind != WatcherEventClosed || closedEv.Review.ReviewID != "pn-1002-19442" || closedEv.Review.SessionID != nil {
		t.Fatalf("unexpected closed event: %+v", closedEv)
	}
	if _, ok := w.Lookup("pn-1002-19442"); ok {
		t.Fatal("closed review must be removed from allowlist")
	}
}

func TestAdapter_PlanMode_AnnotateMode_Stale409_AndRedirectSSRF(t *testing.T) {
	t.Parallel()

	t.Run("plan_mode_deny_and_approve_and_409", func(t *testing.T) {
		t.Parallel()

		var (
			mu          sync.Mutex
			lastPath    string
			lastBody    map[string]any
			returnStale atomic.Bool
		)

		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/plan":
				writeTestJSON(t, w, map[string]any{
					"plan":          "# 改造计划\n\n使用 actor 隔离状态。",
					"mode":          "plan",
					"title":         "并发改造",
					"planPath":      "/Users/wyq/Pipi/plan.md",
					"serverSession": "srv-sess-1",
					"planRevision":  3,
				})
			case "/api/deny", "/api/approve":
				if returnStale.Load() {
					w.WriteHeader(http.StatusConflict)
					return
				}
				var body map[string]any
				if decErr := json.NewDecoder(r.Body).Decode(&body); decErr != nil {
					http.Error(w, decErr.Error(), http.StatusBadRequest)
					return
				}
				mu.Lock()
				lastPath = r.URL.Path
				lastBody = body
				mu.Unlock()
				writeTestJSON(t, w, map[string]any{"ok": true})
			default:
				http.NotFound(w, r)
			}
		})

		adapter := mustTestAdapter(t, handler, "pn-plan-1", "plan", 19441)

		detail, err := adapter.FetchPlan(context.Background(), "pn-plan-1", "msg_fetch_1")
		if err != nil {
			t.Fatalf("FetchPlan failed: %v", err)
		}
		if detail.Mode != "plan" || !detail.CanApprove || !strings.Contains(detail.Markdown, "actor") {
			t.Fatalf("unexpected detail: %+v", detail)
		}

		// 验证 409 映射为 ErrReviewStale。
		returnStale.Store(true)
		if err := adapter.Deny(context.Background(), protocol.ReviewDenyPayload{
			ReviewID: "pn-plan-1",
			Summary:  "请补充测试",
		}); !errors.Is(err, ErrReviewStale) {
			t.Fatalf("expected ErrReviewStale on HTTP 409, got %v", err)
		}

		// 正常 Deny：验证路由到 /api/deny 且携带 serverSession、planRevision 与结构化批注。
		returnStale.Store(false)
		if err := adapter.Deny(context.Background(), protocol.ReviewDenyPayload{
			ReviewID: "pn-plan-1",
			Summary:  "方向不错",
			Comments: []protocol.ReviewComment{
				{BlockID: "b_01", Quote: "使用 actor 隔离状态。", Comment: "补充并发单测"},
			},
			Answers: []protocol.ReviewAnswer{
				{Question: "是否保留旧接口?", Selected: []string{"No"}, Note: "直接切换"},
			},
		}); err != nil {
			t.Fatalf("Deny failed: %v", err)
		}

		mu.Lock()
		if lastPath != "/api/deny" {
			t.Fatalf("expected /api/deny for plan mode, got %q", lastPath)
		}
		if lastBody["serverSession"] != "srv-sess-1" || lastBody["planRevision"] != float64(3) {
			t.Fatalf("expected optimistic lock fields in /api/deny body, got %+v", lastBody)
		}
		fb, ok := lastBody["feedback"].(string)
		if !ok || !strings.Contains(fb, "方向不错") || !strings.Contains(fb, "补充并发单测") || !strings.Contains(fb, "是否保留旧接口?") {
			t.Fatalf("formatted feedback missing sections: %q", fb)
		}
		mu.Unlock()

		// 验证 Approve（含可选指导 note）。
		note := "LGTM，跑完 -race 再提交"
		if err := adapter.Approve(context.Background(), protocol.ReviewApprovePayload{
			ReviewID: "pn-plan-1",
			Note:     &note,
		}); err != nil {
			t.Fatalf("Approve failed: %v", err)
		}
		mu.Lock()
		if lastPath != "/api/approve" || lastBody["feedback"] != note {
			t.Fatalf("unexpected approve request path=%q body=%+v", lastPath, lastBody)
		}
		mu.Unlock()
	})

	t.Run("annotate_mode_routes_to_api_feedback", func(t *testing.T) {
		t.Parallel()

		var hitPath string
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/plan":
				writeTestJSON(t, w, map[string]any{
					"plan":          "# Annotate Doc",
					"mode":          "annotate",
					"filePath":      "/tmp/doc.md",
					"serverSession": "srv-ann-1",
					"gate":          true,
				})
			case "/api/feedback":
				hitPath = r.URL.Path
				writeTestJSON(t, w, map[string]any{"ok": true})
			case "/api/deny":
				// 模拟真实 Plannotator 0.29.24 行为：annotate 模式下 /api/deny 返回 404！
				http.NotFound(w, r)
			default:
				http.NotFound(w, r)
			}
		})

		adapter := mustTestAdapter(t, handler, "pn-ann-1", "annotate", 19442)
		detail, err := adapter.FetchPlan(context.Background(), "pn-ann-1", "msg_ann")
		if err != nil {
			t.Fatalf("FetchPlan annotate failed: %v", err)
		}
		if detail.Mode != "annotate" || !detail.CanApprove {
			t.Fatalf("expected annotate mode with canApprove=true, got %+v", detail)
		}

		if err := adapter.Deny(context.Background(), protocol.ReviewDenyPayload{
			ReviewID: "pn-ann-1",
			Summary:  "需要修改第二段",
			Comments: []protocol.ReviewComment{{BlockID: "b2", Quote: "原句", Comment: "改掉"}},
		}); err != nil {
			t.Fatalf("annotate Deny must route to /api/feedback, got err: %v", err)
		}
		if hitPath != "/api/feedback" {
			t.Fatalf("expected hit /api/feedback, got %q", hitPath)
		}
	})

	t.Run("reject_unknown_review_and_ssrf_redirect", func(t *testing.T) {
		t.Parallel()

		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "http://169.254.169.254/latest/meta-data/", http.StatusFound)
		})

		adapter := mustTestAdapter(t, handler, "pn-redir-1", "plan", 19443)

		if _, err := adapter.FetchPlan(context.Background(), "pn-nonexistent", "msg_1"); !errors.Is(err, ErrReviewNotFound) {
			t.Fatalf("expected ErrReviewNotFound for unknown reviewId, got %v", err)
		}
		if _, err := adapter.FetchPlan(context.Background(), "pn-redir-1", "msg_2"); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("expected ErrSSRFBlocked on upstream 302 redirect, got %v", err)
		}

		// 验证默认传输层 DialContext 在拨号阶段拦截非 loopback 地址。
		defaultClient := newLoopbackOnlyHTTPClient(time.Second)
		req, reqErr := http.NewRequestWithContext(context.Background(), http.MethodGet, "http://169.254.169.254:80/latest/meta-data/", nil)
		if reqErr != nil {
			t.Fatalf("build ssrf test request: %v", reqErr)
		}
		if _, err := defaultClient.Do(req); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("expected transport layer ErrSSRFBlocked for metadata IP, got %v", err)
		}
	})
}

func writeTestJSON(t *testing.T, w http.ResponseWriter, v any) {
	t.Helper()
	if err := json.NewEncoder(w).Encode(v); err != nil {
		t.Errorf("encode test json: %v", err)
	}
}

type handlerRoundTripper struct {
	h http.Handler
}

func (rt handlerRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.h.ServeHTTP(rec, req)
	resp := rec.Result()
	resp.Request = req
	return resp, nil
}

type staticLookup struct {
	reviews map[string]ActiveReview
}

func (s staticLookup) Lookup(reviewID string) (ActiveReview, bool) {
	r, ok := s.reviews[reviewID]
	return r, ok
}

func mustTestAdapter(t *testing.T, handler http.Handler, reviewID, mode string, port int) *Adapter {
	t.Helper()
	adapter, err := NewAdapter(AdapterOptions{
		Lookup: staticLookup{
			reviews: map[string]ActiveReview{
				reviewID: {
					ReviewID: reviewID,
					Mode:     mode,
					Title:    "Test Review",
					BaseURL:  "http://127.0.0.1:" + strconv.Itoa(port),
					Port:     port,
				},
			},
		},
		HTTPClient: &http.Client{Transport: handlerRoundTripper{h: handler}},
	})
	if err != nil {
		t.Fatalf("NewAdapter failed: %v", err)
	}
	return adapter
}
