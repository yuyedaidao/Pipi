package plannotator

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestValidateLoopbackURL_SubdomainLocalhost(t *testing.T) {
	t.Parallel()

	allowed := []string{
		"http://plannotator.localhost:19441",
		"http://my-proj.sub.localhost:19441",
		"http://PLANNOTATOR.LOCALHOST:19441/",
	}
	for _, raw := range allowed {
		got, port, err := ValidateLoopbackURL(raw, 0)
		if err != nil {
			t.Fatalf("expected %q allowed, got err: %v", raw, err)
		}
		if got != "http://127.0.0.1:19441" || port != 19441 {
			t.Fatalf("unexpected rewrite for %q: url=%q port=%d", raw, got, port)
		}
	}

	blocked := []string{
		"http://localhost.evil.com:19441",
		"http://.localhost:19441",
		"http://bad_host.localhost:19441",
		"https://plannotator.localhost:19441",
	}
	for _, raw := range blocked {
		if _, _, err := ValidateLoopbackURL(raw, 0); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("expected ErrSSRFBlocked for %q, got %v", raw, err)
		}
	}
}

func TestWatcher_BridgeReviewProbeDualSourceAndSelfHealing(t *testing.T) {
	t.Parallel()

	// 1. 合法的模拟 @plannotator/pi-extension 内置 HTTP 服务。
	goodSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set(PlannotatorServerHeader, "1")
		if r.URL.Path == "/api/plan" {
			if err := json.NewEncoder(w).Encode(map[string]any{
				"plan":          "# 重构缓存架构\n\n第 1 步落地双源监听。",
				"mode":          "plan",
				"serverSession": "srv-pi-ext-1",
				"projectRoot":   "/Users/wyq/Work/Project/2026/Pipi",
			}); err != nil {
				t.Errorf("encode good plan: %v", err)
			}
			return
		}
		http.NotFound(w, r)
	}))
	defer goodSrv.Close()

	// 2. 非 Plannotator 的本机无关 HTTP 服务（缺少 X-Plannotator-Server 与 serverSession）。
	rogueSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if err := json.NewEncoder(w).Encode(map[string]any{"status": "not-plannotator"}); err != nil {
			t.Errorf("encode rogue resp: %v", err)
		}
	}))
	defer rogueSrv.Close()

	w := NewWatcher(WatcherOptions{
		BridgeDisconnectGrace: 60 * time.Millisecond,
		Discover: func(_ context.Context) ([]SessionEntry, error) {
			// CLI 轮询返回空列表，验证绝不会误删 bridgeActive 中的审阅。
			return nil, nil
		},
		Now: func() time.Time { return time.UnixMilli(1797600150000) },
	})
	defer w.Close()

	ctx := context.Background()

	// code-review 动作静默忽略。
	if err := w.RegisterBridgeReview(ctx, BridgeReviewRegistration{
		OwnerID:  "conn-1",
		ReviewID: "pn-code-1",
		Action:   "code-review",
		URL:      goodSrv.URL,
	}); err != nil {
		t.Fatalf("code-review should be ignored cleanly, got %v", err)
	}
	if w.ActiveCount() != 0 {
		t.Fatalf("expected 0 active reviews after ignored code-review, got %d", w.ActiveCount())
	}

	// 无关本机 HTTP 服务必须被防 SSRF 探活拒绝。
	if err := w.RegisterBridgeReview(ctx, BridgeReviewRegistration{
		OwnerID:  "conn-1",
		ReviewID: "pn-rogue-1",
		Action:   "plan-review",
		URL:      rogueSrv.URL,
	}); !errors.Is(err, ErrSSRFBlocked) {
		t.Fatalf("expected ErrSSRFBlocked for non-plannotator local server, got %v", err)
	}

	// 合法 @plannotator/pi-extension 审阅注册成功，并从 /api/plan 提取真实标题与项目名。
	boundSess := "sess_rpc_01"
	if err := w.RegisterBridgeReview(ctx, BridgeReviewRegistration{
		OwnerID:   "conn-1",
		ReviewID:  "pn-ext-01",
		Action:    "plan-review",
		URL:       strings.Replace(goodSrv.URL, "127.0.0.1", "plannotator.localhost", 1),
		SessionID: &boundSess,
		OpenedAt:  1797600150000,
	}); err != nil {
		t.Fatalf("RegisterBridgeReview failed: %v", err)
	}

	ev := <-w.Events()
	if ev.Kind != WatcherEventOpened || ev.Review.ReviewID != "pn-ext-01" {
		t.Fatalf("unexpected opened event: %+v", ev)
	}
	if ev.Review.Title != "重构缓存架构" || ev.Review.ProjectName != "Pipi" {
		t.Fatalf("expected probed title/project, got title=%q project=%q", ev.Review.Title, ev.Review.ProjectName)
	}
	if ev.Review.SessionID == nil || *ev.Review.SessionID != boundSess {
		t.Fatalf("expected bound sessionId %q, got %v", boundSess, ev.Review.SessionID)
	}

	// CLI 轮询返回空，不得清除 Bridge 注册的审阅。
	if err := w.PollOnce(ctx); err != nil {
		t.Fatalf("PollOnce: %v", err)
	}
	if _, ok := w.Lookup("pn-ext-01"); !ok {
		t.Fatal("CLI PollOnce must not evict bridge-registered review")
	}

	// 模拟 conn-1 断开并在宽限期内由 conn-2 重连补同步：不得被旧定时器摘除，也不得重复发 opened。
	w.ScheduleOwnerDisconnect("conn-1", 60*time.Millisecond)
	if err := w.RegisterBridgeReview(ctx, BridgeReviewRegistration{
		OwnerID:   "conn-2",
		ReviewID:  "pn-ext-01",
		Action:    "plan-review",
		URL:       goodSrv.URL,
		SessionID: &boundSess,
	}); err != nil {
		t.Fatalf("resync RegisterBridgeReview failed: %v", err)
	}
	time.Sleep(110 * time.Millisecond)
	if _, ok := w.Lookup("pn-ext-01"); !ok {
		t.Fatal("review resynced by conn-2 should survive conn-1 disconnect timer")
	}
	select {
	case extra := <-w.Events():
		t.Fatalf("expected no duplicate lifecycle event on resync, got %+v", extra)
	default:
	}

	// 模拟 conn-2 崩溃断开且不重连：宽限期后自动摘除并广播 WatcherEventClosed。
	w.ScheduleOwnerDisconnect("conn-2", 40*time.Millisecond)
	select {
	case closedEv := <-w.Events():
		if closedEv.Kind != WatcherEventClosed || closedEv.Review.ReviewID != "pn-ext-01" {
			t.Fatalf("unexpected closed event: %+v", closedEv)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("timed out waiting for disconnect grace eviction")
	}
	if w.ActiveCount() != 0 {
		t.Fatalf("expected 0 active reviews after owner eviction, got %d", w.ActiveCount())
	}
}

func TestAdapter_EvictsDeadReviewOnConnectionRefused(t *testing.T) {
	t.Parallel()

	// 先启一个本地服务器让探活通过，然后立刻关闭端口制造 ECONNREFUSED。
	ephemeral := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set(PlannotatorServerHeader, "1")
		if err := json.NewEncoder(w).Encode(map[string]any{
			"plan":          "# Temp",
			"serverSession": "srv-dead-1",
		}); err != nil {
			t.Errorf("encode temp plan: %v", err)
		}
	}))
	ephemeralURL := ephemeral.URL

	w := NewWatcher(WatcherOptions{
		Now: func() time.Time { return time.UnixMilli(1797600200000) },
	})
	defer w.Close()

	if err := w.RegisterBridgeReview(context.Background(), BridgeReviewRegistration{
		OwnerID:  "conn-dead",
		ReviewID: "pn-dead-01",
		Action:   "plan-review",
		URL:      ephemeralURL,
	}); err != nil {
		t.Fatalf("RegisterBridgeReview: %v", err)
	}
	<-w.Events() // drain opened

	ephemeral.Close()

	adapter, err := NewAdapter(AdapterOptions{
		Lookup: w,
		OnDeadReview: func(reviewID string) {
			w.EvictReview(reviewID)
		},
	})
	if err != nil {
		t.Fatalf("NewAdapter: %v", err)
	}

	if _, fetchErr := adapter.FetchPlan(context.Background(), "pn-dead-01", "req-1"); !errors.Is(fetchErr, ErrReviewNotFound) {
		t.Fatalf("expected ErrReviewNotFound on ECONNREFUSED, got %v", fetchErr)
	}
	if _, ok := w.Lookup("pn-dead-01"); ok {
		t.Fatal("expected dead review to be evicted immediately")
	}
	select {
	case closedEv := <-w.Events():
		if closedEv.Kind != WatcherEventClosed || closedEv.Review.ReviewID != "pn-dead-01" {
			t.Fatalf("expected closed event for evicted review, got %+v", closedEv)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("expected closed event after eviction")
	}
}

func TestDetectAvailability_AllFourCombinations(t *testing.T) {
	// 修改 PATH 为空隔离宿主环境中的真实 plannotator，不能并行。
	t.Setenv("PATH", "")

	base := t.TempDir()
	emptyAgentDir := filepath.Join(base, "agent-empty")
	extAgentDir := filepath.Join(base, "agent-ext")
	extPkgDir := filepath.Join(extAgentDir, "npm", "node_modules", "@plannotator", "pi-extension")
	if err := os.MkdirAll(extPkgDir, 0o700); err != nil {
		t.Fatalf("mkdir extPkgDir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(extPkgDir, "package.json"), []byte(`{"name":"@plannotator/pi-extension","version":"0.29.54"}`), 0o600); err != nil {
		t.Fatalf("write package.json: %v", err)
	}

	cliBin := filepath.Join(base, "plannotator")
	if err := os.WriteFile(cliBin, []byte("#!/bin/sh\nexit 0\n"), 0o700); err != nil {
		t.Fatalf("write fake cli: %v", err)
	}

	// 1. 仅 Pi 扩展命中
	onlyExt := detectAvailabilityWithEnv(filepath.Join(base, "missing"), extAgentDir)
	if !onlyExt.Available() || !onlyExt.HasPiExtension || onlyExt.HasCLI {
		t.Fatalf("expected only pi-extension, got %+v", onlyExt)
	}
	if !reflect.DeepEqual(onlyExt.Sources, []string{"pi-extension"}) {
		t.Fatalf("unexpected sources: %+v", onlyExt.Sources)
	}
	if !strings.Contains(onlyExt.Summary(), "pi-extension") || !strings.Contains(onlyExt.Summary(), "0.29.54") || !strings.Contains(onlyExt.Summary(), "cli not installed") {
		t.Fatalf("summary must explicitly name pi-extension source: %q", onlyExt.Summary())
	}

	// 2. 仅 CLI 命中
	onlyCLI := detectAvailabilityWithEnv(cliBin, emptyAgentDir)
	if !onlyCLI.Available() || onlyCLI.HasPiExtension || !onlyCLI.HasCLI {
		t.Fatalf("expected only cli, got %+v", onlyCLI)
	}
	if !reflect.DeepEqual(onlyCLI.Sources, []string{"cli"}) {
		t.Fatalf("unexpected sources: %+v", onlyCLI.Sources)
	}
	if !strings.Contains(onlyCLI.Summary(), "cli (") || !strings.Contains(onlyCLI.Summary(), "pi-extension not installed") {
		t.Fatalf("summary must explicitly name cli source: %q", onlyCLI.Summary())
	}

	// 3. 双源同时命中
	both := detectAvailabilityWithEnv(cliBin, extAgentDir)
	if !both.Available() || !both.HasPiExtension || !both.HasCLI {
		t.Fatalf("expected both sources, got %+v", both)
	}
	if !reflect.DeepEqual(both.Sources, []string{"pi-extension", "cli"}) {
		t.Fatalf("unexpected sources: %+v", both.Sources)
	}
	if !strings.Contains(both.Summary(), "pi-extension") || !strings.Contains(both.Summary(), "+ cli") {
		t.Fatalf("summary must name both sources: %q", both.Summary())
	}

	// 4. 均未命中
	none := detectAvailabilityWithEnv(filepath.Join(base, "missing"), emptyAgentDir)
	if none.Available() || len(none.Sources) != 0 {
		t.Fatalf("expected unavailable, got %+v", none)
	}
	if !strings.Contains(none.Summary(), "@plannotator/pi-extension") {
		t.Fatalf("missing install hint in summary: %q", none.Summary())
	}
}
