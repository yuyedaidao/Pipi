package hub

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/plannotator"
	"github.com/yuyedaidao/Pipi/daemon/internal/power"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/push"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

func TestHub_StandaloneReview_SleepGuard_Push_AndStale409(t *testing.T) {
	t.Parallel()

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close memory store: %v", closeErr)
		}
	}()

	var keys crypto.SessionKeys
	if err = st.UpsertPairedDevice(context.Background(), "dev-ios-1", "iPhone", "com.wyq.pipi", "pub", keys, 1000); err != nil {
		t.Fatalf("seed device: %v", err)
	}

	var staleMode atomic.Bool
	planHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/plan":
			if encErr := json.NewEncoder(w).Encode(map[string]any{
				"plan":          "# 独立终端计划\n\n第 1 步重构。",
				"mode":          "plan",
				"title":         "Claude Code Plan",
				"serverSession": "srv-standalone-1",
				"planRevision":  1,
			}); encErr != nil {
				t.Errorf("encode plan resp: %v", encErr)
			}
		case "/api/approve", "/api/deny":
			if staleMode.Load() {
				w.WriteHeader(http.StatusConflict)
				return
			}
			if encErr := json.NewEncoder(w).Encode(map[string]any{"ok": true}); encErr != nil {
				t.Errorf("encode ok resp: %v", encErr)
			}
		default:
			http.NotFound(w, r)
		}
	})
	planPort := 19451
	planURL := "http://127.0.0.1:19451"

	var (
		entriesMu sync.Mutex
		entries   []plannotator.SessionEntry
	)
	setEntries := func(next []plannotator.SessionEntry) {
		entriesMu.Lock()
		entries = next
		entriesMu.Unlock()
	}

	var (
		pushMu   sync.Mutex
		pushed   []protocol.PushNotifyRequest
		bcastMu  sync.Mutex
		bcastOut []protocol.InnerEnvelope
	)

	mockPushSender := relaySenderFunc(func(_ context.Context, req protocol.PushNotifyRequest) error {
		pushMu.Lock()
		pushed = append(pushed, req)
		pushMu.Unlock()
		return nil
	})
	trig := push.NewTrigger(push.TriggerOptions{
		HostID:       "host-mac",
		HostName:     "MacBook-Pro",
		Sender:       mockPushSender,
		DedupStore:   st,
		DeviceLister: st,
	})

	sleepGuard := power.NewSleepGuard(power.Options{
		Enabled:   true,
		IdleGrace: 20 * time.Millisecond,
		Factory:   func() (power.Assertion, error) { return noopAssertion{}, nil },
	})

	var h *Hub
	watcher := plannotator.NewWatcher(plannotator.WatcherOptions{
		Discover: func(_ context.Context) ([]plannotator.SessionEntry, error) {
			entriesMu.Lock()
			defer entriesMu.Unlock()
			out := make([]plannotator.SessionEntry, len(entries))
			copy(out, entries)
			return out, nil
		},
		MatchSession: func(entry plannotator.SessionEntry) *string {
			if h == nil {
				return nil
			}
			return h.MatchPlannotatorSession(entry)
		},
	})
	adapter, err := plannotator.NewAdapter(plannotator.AdapterOptions{
		Lookup:     watcher,
		HTTPClient: &http.Client{Transport: hubHandlerRT{h: planHandler}},
	})
	if err != nil {
		t.Fatalf("NewAdapter failed: %v", err)
	}

	h = New(Options{
		HostID:               "host-mac",
		HostName:             "MacBook-Pro",
		AllowedRoots:         []string{"/tmp"},
		PlannotatorAvailable: true,
		Store:                st,
		Watcher:              watcher,
		Adapter:              adapter,
		Push: PushTriggerAdapter{
			PlannotatorOpened: func(ctx context.Context, projectName string, sessionID *string, reviewID string) (string, error) {
				out, pErr := trig.NotifyPlannotatorOpened(ctx, projectName, sessionID, reviewID)
				return string(out), pErr
			},
			UIRequest: func(ctx context.Context, projectName, sessionID, requestID string) (string, error) {
				out, pErr := trig.NotifyUIRequest(ctx, projectName, sessionID, requestID)
				return string(out), pErr
			},
			TaskFinished: func(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error) {
				out, pErr := trig.NotifyTaskFinished(ctx, projectName, sessionID, isError, duration)
				return string(out), pErr
			},
		},
		SleepGuard: sleepGuard,
		Broadcaster: func(_ string, env protocol.InnerEnvelope) {
			bcastMu.Lock()
			bcastOut = append(bcastOut, env)
			bcastMu.Unlock()
		},
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.Start(ctx)
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	h.SetDeviceOnline("dev-ios-1", true)

	// 1. 外部终端触发独立 Plannotator 实例（无任何 pipid 托管会话）。
	setEntries([]plannotator.SessionEntry{
		{
			Mode:    "plan",
			Target:  "/Users/wyq/other-project/plan.md",
			URL:     planURL,
			Port:    planPort,
			PID:     4242,
			Project: "ExternalRepo",
			Label:   "Claude Code Plan",
		},
	})
	if pollErr := watcher.PollOnce(ctx); pollErr != nil {
		t.Fatalf("watcher PollOnce failed: %v", pollErr)
	}

	// 等待异步事件泵消费完毕。
	waitUntil(t, func() bool {
		pushMu.Lock()
		defer pushMu.Unlock()
		return len(pushed) == 1
	}, "standalone plannotator push dispatched")

	if !sleepGuard.IsPrevented() {
		t.Fatal("expected SleepGuard to be acquired while standalone review is active")
	}

	pushMu.Lock()
	if pushed[0].SessionID != nil || pushed[0].ReviewID == nil || *pushed[0].ReviewID != "pn-4242-"+strconv.Itoa(planPort) {
		t.Fatalf("unexpected standalone push payload: %+v", pushed[0])
	}
	pushMu.Unlock()

	reviewID := "pn-4242-" + strconv.Itoa(planPort)

	// 2. 客户端 session.list 必须包含独立审阅项（sessionId == nil）。
	listEnv := mustNewEnvelope(t, "msg_list", protocol.TypeSessionList, nil, 1000, map[string]any{})
	resps, handleErr := h.HandleMessage(ctx, "dev-ios-1", listEnv)
	if handleErr != nil || len(resps) != 1 {
		t.Fatalf("session.list failed: %v resps=%d", handleErr, len(resps))
	}
	var snap protocol.SessionSnapshotPayload
	if decErr := resps[0].DecodePayload(&snap); decErr != nil {
		t.Fatalf("decode snapshot: %v", decErr)
	}
	if len(snap.Reviews) != 1 || snap.Reviews[0].ReviewID != reviewID || snap.Reviews[0].SessionID != nil {
		t.Fatalf("expected standalone review in snapshot, got %+v", snap.Reviews)
	}

	// 3. review.fetch 返回完整 Plan 正文。
	fetchEnv := mustNewEnvelope(t, "msg_fetch", protocol.TypeReviewFetch, nil, 1001, protocol.ReviewFetchPayload{ReviewID: reviewID})
	resps, handleErr = h.HandleMessage(ctx, "dev-ios-1", fetchEnv)
	if handleErr != nil || len(resps) != 1 || resps[0].Type != protocol.TypeReviewDetail {
		t.Fatalf("expected review.detail, got %+v err=%v", resps, handleErr)
	}

	// 4. 模拟上游 409，验证 Hub 精确返回 REVIEW_STALE 错误帧。
	staleMode.Store(true)
	approveEnv := mustNewEnvelope(t, "msg_app_1", protocol.TypeReviewApprove, nil, 1002, protocol.ReviewApprovePayload{ReviewID: reviewID})
	resps, handleErr = h.HandleMessage(ctx, "dev-ios-1", approveEnv)
	var errPayload protocol.ErrorPayload
	if handleErr != nil || len(resps) != 1 || resps[0].Type != protocol.TypeError || resps[0].DecodePayload(&errPayload) != nil || errPayload.Code != protocol.ErrReviewStale {
		t.Fatalf("expected REVIEW_STALE error, got %+v err=%+v handleErr=%v", resps, errPayload, handleErr)
	}

	// 5. 恢复正常后审批通过并落审计日志。
	staleMode.Store(false)
	approveEnv2 := mustNewEnvelope(t, "msg_app_2", protocol.TypeReviewApprove, nil, 1003, protocol.ReviewApprovePayload{ReviewID: reviewID})
	resps, handleErr = h.HandleMessage(ctx, "dev-ios-1", approveEnv2)
	if handleErr != nil || len(resps) != 1 || resps[0].Type != protocol.TypeAck {
		t.Fatalf("expected ack on approve, got %+v err=%v", resps, handleErr)
	}

	logs, logErr := st.ListAuditLogs(ctx, 10)
	if logErr != nil || len(logs) == 0 || logs[0].Action != "review.approve" || logs[0].Result != "ok" {
		t.Fatalf("expected review.approve audit log, got %+v err=%v", logs, logErr)
	}

	// 6. Plannotator 实例关闭后释放防休眠断言并广播 plannotator.closed。
	setEntries(nil)
	if pollErr := watcher.PollOnce(ctx); pollErr != nil {
		t.Fatalf("close PollOnce failed: %v", pollErr)
	}
	waitUntil(t, func() bool {
		return !sleepGuard.IsPrevented()
	}, "sleep guard released after review closed")

	bcastMu.Lock()
	defer bcastMu.Unlock()
	foundOpened, foundClosed := false, false
	for _, ev := range bcastOut {
		if ev.Type == protocol.TypePlannotatorOpened {
			foundOpened = true
		}
		if ev.Type == protocol.TypePlannotatorClosed {
			foundClosed = true
		}
	}
	if !foundOpened || !foundClosed {
		t.Fatalf("expected both plannotator.opened and closed broadcasts, got %+v", bcastOut)
	}
}

func TestHub_SessionOfflinePush_UIRequestAndLongTask(t *testing.T) {
	t.Parallel()

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close memory store: %v", closeErr)
		}
	}()

	var keys crypto.SessionKeys
	if err = st.UpsertPairedDevice(context.Background(), "dev-ios-1", "iPhone", "com.wyq.pipi", "pub", keys, 1000); err != nil {
		t.Fatalf("seed device: %v", err)
	}

	fakeHandle := newFakeSessionHandle("sess_mock_1", "/Users/wyq/Pipi", "Pipi")
	fakeProv := &fakeProvider{handle: fakeHandle}

	var (
		pushMu sync.Mutex
		pushed []protocol.PushNotifyRequest
	)
	trig := push.NewTrigger(push.TriggerOptions{
		HostID:            "host-mac",
		HostName:          "MacBook-Pro",
		Sender:            relaySenderFunc(func(_ context.Context, req protocol.PushNotifyRequest) error {
			pushMu.Lock()
			pushed = append(pushed, req)
			pushMu.Unlock()
			return nil
		}),
		DedupStore:        st,
		DeviceLister:      st,
		LongTaskThreshold: 10 * time.Millisecond,
	})

	h := New(Options{
		HostID:       "host-mac",
		HostName:     "MacBook-Pro",
		AllowedRoots: []string{"/Users/wyq/Pipi"},
		Store:        st,
		Provider:     fakeProv,
		Push: PushTriggerAdapter{
			UIRequest: func(ctx context.Context, projectName, sessionID, requestID string) (string, error) {
				out, pErr := trig.NotifyUIRequest(ctx, projectName, sessionID, requestID)
				return string(out), pErr
			},
			TaskFinished: func(ctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error) {
				out, pErr := trig.NotifyTaskFinished(ctx, projectName, sessionID, isError, duration)
				return string(out), pErr
			},
		},
	})
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	ctx := context.Background()
	createEnv := mustNewEnvelope(t, "msg_c1", protocol.TypeSessionCreate, nil, 1000, protocol.SessionCreatePayload{
		Cwd: "/Users/wyq/Pipi",
	})
	resps, handleErr := h.HandleMessage(ctx, "dev-ios-1", createEnv)
	if handleErr != nil || len(resps) != 2 || resps[0].Type != protocol.TypeAck {
		t.Fatalf("expected ack + session.updated, got %+v err=%v", resps, handleErr)
	}

	// 模拟手机离线：此时产生 extension_ui_request 与长任务结束，均应触发脱敏 APNs。
	h.SetDeviceOnline("dev-ios-1", false)

	fakeHandle.events <- agent.NormalizedEvent{
		Kind:      agent.EventKindUIRequest,
		SessionID: "sess_mock_1",
		TS:        2000,
		UIRequest: &protocol.SessionUIRequestPayload{
			RequestID: "ui_confirm_1",
			Kind:      "confirm",
			Title:     "Run migration?",
		},
	}

	fakeHandle.events <- agent.NormalizedEvent{
		Kind:      agent.EventKindSessionEvent,
		SessionID: "sess_mock_1",
		TS:        2001,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:  1,
			Kind: "turn_start",
			Data: json.RawMessage(`{}`),
		},
	}
	time.Sleep(25 * time.Millisecond)
	fakeHandle.events <- agent.NormalizedEvent{
		Kind:      agent.EventKindSessionEvent,
		SessionID: "sess_mock_1",
		TS:        2026,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:  2,
			Kind: "turn_end",
			Data: json.RawMessage(`{"stopReason":"end_turn"}`),
		},
	}

	waitUntil(t, func() bool {
		pushMu.Lock()
		defer pushMu.Unlock()
		return len(pushed) == 2
	}, "ui_request and task_done pushes delivered while offline")

	pushMu.Lock()
	if pushed[0].Event != push.EventUIRequest || pushed[1].Event != push.EventTaskDone {
		t.Fatalf("unexpected push sequence: %+v", pushed)
	}
	pushMu.Unlock()
}

type relaySenderFunc func(ctx context.Context, req protocol.PushNotifyRequest) error

type hubHandlerRT struct {
	h http.Handler
}

func (rt hubHandlerRT) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.h.ServeHTTP(rec, req)
	resp := rec.Result()
	resp.Request = req
	return resp, nil
}

func (f relaySenderFunc) SendNotify(ctx context.Context, req protocol.PushNotifyRequest) error {
	return f(ctx, req)
}

type noopAssertion struct{}

func (noopAssertion) Release() error { return nil }

type fakeProvider struct {
	handle *fakeSessionHandle
}

func (p *fakeProvider) Kind() string { return "pi-rpc" }
func (p *fakeProvider) Start(_ context.Context, _ agent.SessionSpec) (agent.SessionHandle, error) {
	return p.handle, nil
}
func (p *fakeProvider) ListActive() []protocol.SessionSummary {
	return []protocol.SessionSummary{p.handle.Summary()}
}

type fakeSessionHandle struct {
	summary protocol.SessionSummary
	events  chan agent.NormalizedEvent
	closed  atomic.Bool
}

func newFakeSessionHandle(id, cwd, project string) *fakeSessionHandle {
	return &fakeSessionHandle{
		summary: protocol.SessionSummary{
			SessionID:   id,
			Provider:    "pi-rpc",
			Source:      "rpc",
			Mode:        "normal",
			Cwd:         cwd,
			ProjectName: project,
			Title:       project,
			State:       "idle",
			UpdatedAt:   1000,
		},
		events: make(chan agent.NormalizedEvent, 16),
	}
}

func (h *fakeSessionHandle) ID() string                                          { return h.summary.SessionID }
func (h *fakeSessionHandle) Summary() protocol.SessionSummary                    { return h.summary }
func (h *fakeSessionHandle) Prompt(context.Context, string, []agent.Attachment) error { return nil }
func (h *fakeSessionHandle) Steer(context.Context, string) error                 { return nil }
func (h *fakeSessionHandle) FollowUp(context.Context, string) error              { return nil }
func (h *fakeSessionHandle) Abort(context.Context) error                         { return nil }
func (h *fakeSessionHandle) RespondUI(context.Context, agent.UIResponse) error   { return nil }
func (h *fakeSessionHandle) SetModel(context.Context, string, string) error      { return nil }
func (h *fakeSessionHandle) SetThinkingLevel(context.Context, string) error      { return nil }
func (h *fakeSessionHandle) Compact(context.Context, string) error               { return nil }
func (h *fakeSessionHandle) Close(context.Context) error {
	if h.closed.CompareAndSwap(false, true) {
		close(h.events)
	}
	return nil
}
func (h *fakeSessionHandle) Events() <-chan agent.NormalizedEvent { return h.events }

func waitUntil(t *testing.T, cond func() bool, desc string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for: %s", desc)
}

func mustNewEnvelope(t *testing.T, id string, msgType protocol.MessageType, sessionID *string, ts int64, payload any) protocol.InnerEnvelope {
	t.Helper()
	env, err := protocol.NewInnerEnvelope(id, msgType, sessionID, ts, payload)
	if err != nil {
		t.Fatalf("NewInnerEnvelope(%s): %v", msgType, err)
	}
	return env
}
