package hub

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"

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

func TestHubBridgeSessionTakeoverAndRestartIdempotency(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	st, err := store.Open(filepath.Join(t.TempDir(), "hub_bridge.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	const (
		bridgeSecret = "hub-bridge-secret-0123456789"
		clientKey    = "sha256-terminal-hub-test-key"
	)

	startInstance := func() (*Hub, *agent.PiBridgeProvider, func()) {
		instCtx, instCancel := context.WithCancel(ctx)
		var hInst *Hub
		bridge, bErr := agent.NewPiBridgeProvider(agent.PiBridgeOptions{
			ListenAddr:      "127.0.0.1:0",
			Secret:          bridgeSecret,
			DisconnectGrace: 200 * time.Millisecond,
			LookupSession: func(lctx context.Context, key string) (*agent.BridgeSessionLookupResult, error) {
				rec, gErr := st.GetSessionByClientKey(lctx, key)
				if gErr != nil {
					return nil, gErr
				}
				return &agent.BridgeSessionLookupResult{
					SessionID: rec.SessionID,
					LatestSeq: rec.LatestSeq,
				}, nil
			},
			OnSessionAttach: func(handle agent.SessionHandle, key string) {
				hInst.RegisterExternalSession(handle, key)
			},
		})
		if bErr != nil {
			t.Fatalf("NewPiBridgeProvider: %v", bErr)
		}
		if _, lErr := bridge.StartListening(); lErr != nil {
			t.Fatalf("StartListening: %v", lErr)
		}
		hInst = New(Options{
			HostID:         "host-bridge-1",
			HostName:       "MacBook-Bridge",
			AllowedRoots:   []string{"/tmp"},
			Store:          st,
			Provider:       &fakeProvider{handle: newFakeSessionHandle("sess_rpc_unused", "/tmp", "Unused")},
			BridgeProvider: bridge,
		})
		hInst.Start(instCtx)
		done := make(chan error, 1)
		go func() { done <- bridge.Serve(instCtx) }()
		cleanup := func() {
			instCancel()
			if closeErr := bridge.Close(context.Background()); closeErr != nil {
				t.Logf("close bridge: %v", closeErr)
			}
			if serveErr := <-done; serveErr != nil && !errors.Is(serveErr, context.Canceled) {
				t.Logf("bridge serve exited: %v", serveErr)
			}
			if closeErr := hInst.Close(context.Background()); closeErr != nil {
				t.Logf("close hub: %v", closeErr)
			}
		}
		return hInst, bridge, cleanup
	}

	// 第 1 次启动 pipid（Hub + PiBridgeProvider）。
	h1, b1, stop1 := startInstance()
	headers := http.Header{agent.BridgeSecretHeader: []string{bridgeSecret}}

	// host.hello 应声明支持 pi-bridge。
	helloEnv := mustNewEnvelope(t, "m_hello", protocol.TypeHostHello, nil, 1000, protocol.HostHelloPayload{
		DeviceID: "ios-1",
	})
	helloResps, err := h1.HandleMessage(ctx, "ios-1", helloEnv)
	if err != nil || len(helloResps) != 1 {
		t.Fatalf("handle host.hello: %v len=%d", err, len(helloResps))
	}
	var hostStatus protocol.HostStatusPayload
	if decErr := helloResps[0].DecodePayload(&hostStatus); decErr != nil {
		t.Fatalf("decode host.status: %v", decErr)
	}
	if !slices.Contains(hostStatus.Providers, agent.ProviderKindPiBridge) {
		t.Fatalf("expected pi-bridge in host.status providers, got %v", hostStatus.Providers)
	}

	// 终端扩展连接并注册会话。
	conn1, _, err := websocket.Dial(ctx, "ws://"+b1.Addr()+agent.BridgeWSPath, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial b1: %v", err)
	}
	regPayload := mustMarshalJSON(map[string]any{
		"type":             "bridge.register",
		"clientSessionKey": clientKey,
		"pid":              4321,
		"cwd":              "/tmp/terminal-project",
		"title":            "Fix Auth Race",
		"state":            "idle",
	})
	if writeErr := conn1.Write(ctx, websocket.MessageText, regPayload); writeErr != nil {
		t.Fatalf("write register: %v", writeErr)
	}
	_, regRaw1, err := conn1.Read(ctx)
	if err != nil {
		t.Fatalf("read registered1: %v", err)
	}
	var regResp1 struct {
		SessionID string `json:"sessionId"`
		Reused    bool   `json:"reused"`
	}
	if unmarshalErr := json.Unmarshal(regRaw1, &regResp1); unmarshalErr != nil || regResp1.SessionID == "" {
		t.Fatalf("unexpected registered1: %s err=%v", string(regRaw1), unmarshalErr)
	}

	// session.list 应返回 1 条 source == "terminal" 会话。
	listEnv := mustNewEnvelope(t, "m_list1", protocol.TypeSessionList, nil, 1001, map[string]any{})
	listResps1, err := h1.HandleMessage(ctx, "ios-1", listEnv)
	if err != nil || len(listResps1) != 1 {
		t.Fatalf("session.list 1: %v", err)
	}
	var snap1 protocol.SessionSnapshotPayload
	if decErr := listResps1[0].DecodePayload(&snap1); decErr != nil {
		t.Fatalf("decode snapshot1: %v", decErr)
	}
	if len(snap1.Sessions) != 1 || snap1.Sessions[0].Source != protocol.SessionSourceTerminal || snap1.Sessions[0].SessionID != regResp1.SessionID {
		t.Fatalf("unexpected snapshot1 sessions: %+v", snap1.Sessions)
	}

	// 模拟手机端发送 prompt，扩展端应收到 bridge.command。
	sid := regResp1.SessionID
	promptEnv := mustNewEnvelope(t, "m_prompt", protocol.TypeSessionPrompt, &sid, 1002, protocol.SessionPromptPayload{
		Text: "run unit tests",
	})
	if _, err = h1.HandleMessage(ctx, "ios-1", promptEnv); err != nil {
		t.Fatalf("session.prompt: %v", err)
	}
	_, cmdRaw, err := conn1.Read(ctx)
	if err != nil {
		t.Fatalf("read bridge.command: %v", err)
	}
	var cmdMsg struct {
		Type   string `json:"type"`
		Action string `json:"action"`
		Text   string `json:"text"`
	}
	if unmarshalErr := json.Unmarshal(cmdRaw, &cmdMsg); unmarshalErr != nil || cmdMsg.Action != "prompt" || cmdMsg.Text != "run unit tests" {
		t.Fatalf("unexpected bridge.command: %s err=%v", string(cmdRaw), unmarshalErr)
	}

	// 等待异步事件消费协程将 seq=1 的 user_message 落盘至 SQLite，再模拟宿主机重启。
	waitUntil(t, func() bool {
		rec, gErr := st.GetSessionByClientKey(ctx, clientKey)
		return gErr == nil && rec.LatestSeq >= 1
	}, "terminal session latestSeq persisted before restart")

	if closeErr := conn1.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
		t.Logf("close conn1: %v", closeErr)
	}
	stop1()

	// 第 2 次启动 pipid（模拟宿主机守护进程重启）：同一 clientSessionKey 重连必须复用同一 sessionId 且无重复项。
	h2, b2, stop2 := startInstance()
	defer stop2()

	conn2, _, err := websocket.Dial(ctx, "ws://"+b2.Addr()+agent.BridgeWSPath, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial b2: %v", err)
	}
	defer func() {
		if closeErr := conn2.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			t.Logf("close conn2: %v", closeErr)
		}
	}()
	if writeErr := conn2.Write(ctx, websocket.MessageText, regPayload); writeErr != nil {
		t.Fatalf("write register2: %v", writeErr)
	}
	_, regRaw2, err := conn2.Read(ctx)
	if err != nil {
		t.Fatalf("read registered2: %v", err)
	}
	var regResp2 struct {
		SessionID string `json:"sessionId"`
		Reused    bool   `json:"reused"`
		LatestSeq uint64 `json:"latestSeq"`
	}
	if unmarshalErr := json.Unmarshal(regRaw2, &regResp2); unmarshalErr != nil {
		t.Fatalf("unmarshal registered2: %v", unmarshalErr)
	}
	if !regResp2.Reused || regResp2.SessionID != regResp1.SessionID || regResp2.LatestSeq < 1 {
		t.Fatalf("expected reused sessionId=%q with latestSeq>=1, got %+v", regResp1.SessionID, regResp2)
	}

	listResps2, err := h2.HandleMessage(ctx, "ios-1", listEnv)
	if err != nil || len(listResps2) != 1 {
		t.Fatalf("session.list 2: %v", err)
	}
	var snap2 protocol.SessionSnapshotPayload
	if decErr := listResps2[0].DecodePayload(&snap2); decErr != nil {
		t.Fatalf("decode snapshot2: %v", decErr)
	}
	if len(snap2.Sessions) != 1 || snap2.Sessions[0].SessionID != regResp1.SessionID {
		t.Fatalf("expected single reused terminal session after restart, got %+v", snap2.Sessions)
	}

	// 验证活跃阻塞 UI 请求在手机重连/下拉刷新（session.list）与进入会话（session.attach）时均会自动补发，
	// 且终端侧发送 uiRequestResolved 后不再补发。
	uiEvPayload := mustMarshalJSON(map[string]any{
		"type": "bridge.event",
		"uiRequest": map[string]any{
			"requestId": "ui_perm_replay_1",
			"kind":      "select",
			"title":     "Permission Required",
			"message":   "tool: bash\ncommand: cat ~/.pi/agent/settings.json",
			"options": []map[string]any{
				{"id": "key:y", "label": "(y) Yes"},
				{"id": "key:n", "label": "(n) No"},
			},
		},
	})
	if writeErr := conn2.Write(ctx, websocket.MessageText, uiEvPayload); writeErr != nil {
		t.Fatalf("write uiRequest: %v", writeErr)
	}
	waitUntil(t, func() bool {
		resps, lErr := h2.HandleMessage(ctx, "ios-1", listEnv)
		return lErr == nil && len(resps) == 2 && resps[1].Type == protocol.TypeSessionUIRequest
	}, "session.list replays active pending ui_request")

	attachEnv := mustNewEnvelope(t, "m_attach", protocol.TypeSessionAttach, &sid, 1005, protocol.SessionAttachPayload{LastSeq: 0})
	attachResps, err := h2.HandleMessage(ctx, "ios-1", attachEnv)
	if err != nil {
		t.Fatalf("session.attach: %v", err)
	}
	hasReplayedUI := false
	for _, r := range attachResps {
		if r.Type == protocol.TypeSessionUIRequest {
			hasReplayedUI = true
			break
		}
	}
	if !hasReplayedUI {
		t.Fatalf("expected session.attach to replay active session.ui_request, got %d envelopes", len(attachResps))
	}

	resolvedPayload := mustMarshalJSON(map[string]any{
		"type":              "bridge.event",
		"uiRequestResolved": "ui_perm_replay_1",
	})
	if writeErr := conn2.Write(ctx, websocket.MessageText, resolvedPayload); writeErr != nil {
		t.Fatalf("write uiRequestResolved: %v", writeErr)
	}
	waitUntil(t, func() bool {
		resps, lErr := h2.HandleMessage(ctx, "ios-1", listEnv)
		return lErr == nil && len(resps) == 1
	}, "session.list stops replaying ui_request after terminal resolution")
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
	handle   *fakeSessionHandle
	lastSpec agent.SessionSpec
}

func (p *fakeProvider) Kind() string { return "pi-rpc" }
func (p *fakeProvider) Start(_ context.Context, spec agent.SessionSpec) (agent.SessionHandle, error) {
	p.lastSpec = spec
	if spec.Mode != "" {
		p.handle.summary.Mode = spec.Mode
	}
	if spec.SessionID != "" {
		p.handle.summary.SessionID = spec.SessionID
	}
	return p.handle, nil
}
func (p *fakeProvider) ListActive() []protocol.SessionSummary {
	return []protocol.SessionSummary{p.handle.Summary()}
}

type fakeSessionHandle struct {
	summary   protocol.SessionSummary
	events    chan agent.NormalizedEvent
	closed    atomic.Bool
	mu        sync.Mutex
	followUps []string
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
func (h *fakeSessionHandle) FollowUp(_ context.Context, text string) error {
	h.mu.Lock()
	h.followUps = append(h.followUps, text)
	h.mu.Unlock()
	return nil
}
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

func TestHubPlanOnlyFollowUpAndGetEventsPagination(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	fh := newFakeSessionHandle("sess_placeholder", "/tmp/work", "Pipi")
	fp := &fakeProvider{handle: fh}
	h := New(Options{
		HostID:       "host-m203",
		HostName:     "Mac",
		AllowedRoots: []string{"/tmp/work"},
		Store:        st,
		Provider:     fp,
	})
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	// 1. session.create(mode="plan_only") 透传到 Provider、SessionSummary 与 SQLite。
	createEnv := mustNewEnvelope(t, "m_create_po", protocol.TypeSessionCreate, nil, 1000, protocol.SessionCreatePayload{
		Cwd:   "/tmp/work",
		Title: "Audit only",
		Mode:  protocol.SessionModePlanOnly,
	})
	createResps, err := h.HandleMessage(ctx, "ios-1", createEnv)
	if err != nil || len(createResps) != 2 {
		t.Fatalf("session.create plan_only failed: err=%v len=%d", err, len(createResps))
	}
	if fp.lastSpec.Mode != protocol.SessionModePlanOnly {
		t.Fatalf("expected provider spec mode plan_only, got %q", fp.lastSpec.Mode)
	}
	sid := *createResps[0].SessionID
	rec, err := st.GetSessionByID(ctx, sid)
	if err != nil || rec.Mode != protocol.SessionModePlanOnly {
		t.Fatalf("expected persisted mode plan_only, got %+v err=%v", rec, err)
	}

	// 2. session.follow_up 路由到 handle.FollowUp 并返回 ack(replyTo)。
	followEnv := mustNewEnvelope(t, "m_followup_1", protocol.TypeSessionFollowUp, &sid, 1001, protocol.SessionFollowUpPayload{
		Text: "then run make verify",
	})
	followResps, err := h.HandleMessage(ctx, "ios-1", followEnv)
	if err != nil || len(followResps) != 1 || followResps[0].Type != protocol.TypeAck {
		t.Fatalf("session.follow_up failed: err=%v resps=%+v", err, followResps)
	}
	fh.mu.Lock()
	gotFollowUps := append([]string(nil), fh.followUps...)
	fh.mu.Unlock()
	if len(gotFollowUps) != 1 || gotFollowUps[0] != "then run make verify" {
		t.Fatalf("unexpected follow_up texts: %v", gotFollowUps)
	}

	// 3. 写入 210 条事件（seq 1..200 为混合非连续文本+工具回合，seq 201..210 为 10 条连续 text_delta），
	// 验证 attach(lastSeq:0) 以单帧 session.events_page 批量回放并合并连续 delta，避免逐帧打爆中继队列。
	for seq := uint64(1); seq <= 200; seq++ {
		if appendErr := st.AppendSessionEvent(ctx, store.SessionEventRecord{
			SessionID: sid,
			Seq:       seq,
			Kind:      "user_message",
			DataJSON:  fmt.Sprintf(`{"text":"m%d","delivery":"prompt"}`, seq),
			TS:        5000 + int64(seq),
		}); appendErr != nil {
			t.Fatalf("append event %d: %v", seq, appendErr)
		}
	}
	for seq := uint64(201); seq <= 210; seq++ {
		if appendErr := st.AppendSessionEvent(ctx, store.SessionEventRecord{
			SessionID: sid,
			Seq:       seq,
			Kind:      "text_delta",
			TurnID:    "turn_tail",
			DataJSON:  `{"delta":"d"}`,
			TS:        5000 + int64(seq),
		}); appendErr != nil {
			t.Fatalf("append tail delta %d: %v", seq, appendErr)
		}
	}

	attachEnv := mustNewEnvelope(t, "m_attach_0", protocol.TypeSessionAttach, &sid, 1002, protocol.SessionAttachPayload{LastSeq: 0})
	attachResps, err := h.HandleMessage(ctx, "ios-1", attachEnv)
	if err != nil {
		t.Fatalf("session.attach(0): %v", err)
	}
	var attachPages []protocol.SessionEventsPagePayload
	for _, r := range attachResps {
		if r.Type == protocol.TypeSessionEventsPage {
			var pg protocol.SessionEventsPagePayload
			if decErr := r.DecodePayload(&pg); decErr != nil {
				t.Fatalf("decode attach page: %v", decErr)
			}
			attachPages = append(attachPages, pg)
		}
	}
	if len(attachPages) != 1 {
		t.Fatalf("expected 1 batched session.events_page on attach(0), got %d", len(attachPages))
	}
	ap := attachPages[0]
	if ap.ReplyTo != "" || ap.HasMore || ap.EarliestSeq != 1 || len(ap.Events) != 201 {
		t.Fatalf("unexpected attach page: replyTo=%q hasMore=%v earliest=%d len=%d", ap.ReplyTo, ap.HasMore, ap.EarliestSeq, len(ap.Events))
	}
	if ap.Events[0].Seq != 1 || ap.Events[0].TS != 5001 || ap.Events[200].Seq != 210 || ap.Events[200].Kind != "text_delta" {
		t.Fatalf("unexpected attach page bounds: first=%+v last=%+v", ap.Events[0], ap.Events[200])
	}
	if string(ap.Events[200].Data) != `{"delta":"dddddddddd"}` {
		t.Fatalf("expected compacted tail delta, got %s", string(ap.Events[200].Data))
	}

	// 4. session.get_events(beforeSeq:11, limit:5) 返回 [6..10], hasMore=true, earliestSeq=6。
	getEnv1 := mustNewEnvelope(t, "m_get_1", protocol.TypeSessionGetEvents, &sid, 1003, protocol.SessionGetEventsPayload{BeforeSeq: 11, Limit: 5})
	getResps1, err := h.HandleMessage(ctx, "ios-1", getEnv1)
	if err != nil || len(getResps1) != 1 || getResps1[0].Type != protocol.TypeSessionEventsPage {
		t.Fatalf("session.get_events page 1 failed: err=%v resps=%+v", err, getResps1)
	}
	var page1 protocol.SessionEventsPagePayload
	if decErr := getResps1[0].DecodePayload(&page1); decErr != nil {
		t.Fatalf("decode page1: %v", decErr)
	}
	if page1.ReplyTo != "m_get_1" || !page1.HasMore || page1.EarliestSeq != 6 || len(page1.Events) != 5 || page1.Events[0].Seq != 6 || page1.Events[4].Seq != 10 || page1.Events[0].TS != 5006 {
		t.Fatalf("unexpected page1: %+v", page1)
	}

	// 5. session.get_events(beforeSeq:6, limit:10) 返回 [1..5], hasMore=false, earliestSeq=1。
	getEnv2 := mustNewEnvelope(t, "m_get_2", protocol.TypeSessionGetEvents, &sid, 1004, protocol.SessionGetEventsPayload{BeforeSeq: 6, Limit: 10})
	getResps2, err := h.HandleMessage(ctx, "ios-1", getEnv2)
	if err != nil || len(getResps2) != 1 {
		t.Fatalf("session.get_events page 2 failed: err=%v", err)
	}
	var page2 protocol.SessionEventsPagePayload
	if decErr := getResps2[0].DecodePayload(&page2); decErr != nil {
		t.Fatalf("decode page2: %v", decErr)
	}
	if page2.HasMore || page2.EarliestSeq != 1 || len(page2.Events) != 5 || page2.Events[0].Seq != 1 {
		t.Fatalf("unexpected page2: %+v", page2)
	}

	// 6. 不存在的 sessionId 返回 SESSION_NOT_FOUND。
	missingSID := "sess_does_not_exist"
	missingEnv := mustNewEnvelope(t, "m_get_missing", protocol.TypeSessionGetEvents, &missingSID, 1005, protocol.SessionGetEventsPayload{BeforeSeq: 10, Limit: 5})
	missingResps, err := h.HandleMessage(ctx, "ios-1", missingEnv)
	if err != nil || len(missingResps) != 1 || missingResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error for missing session, got err=%v resps=%+v", err, missingResps)
	}
	var errPayload protocol.ErrorPayload
	if decErr := missingResps[0].DecodePayload(&errPayload); decErr != nil || errPayload.Code != protocol.ErrSessionNotFound {
		t.Fatalf("expected SESSION_NOT_FOUND, got %+v err=%v", errPayload, decErr)
	}
}

type fakeGitInspector struct {
	mu      sync.Mutex
	status  *protocol.GitStatusSummary
	diffErr error
	diff    protocol.DiffReviewSnapshot
	calls   []string
}

func (f *fakeGitInspector) Status(_ context.Context, _ string) (*protocol.GitStatusSummary, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.status == nil {
		return nil, nil
	}
	cp := *f.status
	return &cp, nil
}

func (f *fakeGitInspector) Diff(_ context.Context, _, target string) (protocol.DiffReviewSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, target)
	if f.diffErr != nil {
		return protocol.DiffReviewSnapshot{}, f.diffErr
	}
	snap := f.diff
	if target == "" {
		snap.Target = protocol.DiffTargetWorkingTree
	} else {
		snap.Target = target
	}
	return snap, nil
}

func TestHubGitStatusSyncAndOpenDiffReview(t *testing.T) {
	t.Parallel()
	ctx := context.Background()

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	initialStatus := protocol.GitStatusSummary{
		IsGitRepo:    true,
		Branch:       "main",
		ChangedFiles: 1,
		Additions:    3,
		Deletions:    1,
		UpdatedAt:    1000,
	}
	updatedStatus := protocol.GitStatusSummary{
		IsGitRepo:    true,
		Branch:       "main",
		ChangedFiles: 2,
		Additions:    10,
		Deletions:    2,
		UpdatedAt:    2000,
	}
	gitMock := &fakeGitInspector{
		status: &initialStatus,
		diff: protocol.DiffReviewSnapshot{
			Target:  protocol.DiffTargetWorkingTree,
			Summary: updatedStatus,
			Files: []protocol.DiffFile{
				{
					Path:      "main.go",
					Status:    protocol.DiffStatusModified,
					Additions: 10,
					Deletions: 2,
					Hunks:     []protocol.DiffHunk{},
				},
			},
		},
	}

	var (
		bcastMu  sync.Mutex
		bcastOut []protocol.InnerEnvelope
	)
	fh := newFakeSessionHandle("sess_placeholder", "/tmp/work", "Pipi")
	fp := &fakeProvider{handle: fh}
	h := New(Options{
		HostID:       "host-m204",
		HostName:     "Mac",
		AllowedRoots: []string{"/tmp/work"},
		Store:        st,
		Provider:     fp,
		GitInspector: gitMock,
		Broadcaster: func(_ string, env protocol.InnerEnvelope) {
			bcastMu.Lock()
			bcastOut = append(bcastOut, env)
			bcastMu.Unlock()
		},
	})
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()
	h.SetDeviceOnline("ios-1", true)

	// 1. session.create 返回的 session.updated 包含初始 GitStatus。
	createEnv := mustNewEnvelope(t, "m_create", protocol.TypeSessionCreate, nil, 1000, protocol.SessionCreatePayload{
		Cwd:  "/tmp/work",
		Mode: protocol.SessionModeNormal,
	})
	createResps, err := h.HandleMessage(ctx, "ios-1", createEnv)
	if err != nil || len(createResps) != 2 {
		t.Fatalf("session.create failed: err=%v len=%d", err, len(createResps))
	}
	var createdSummary protocol.SessionSummary
	if decErr := createResps[1].DecodePayload(&createdSummary); decErr != nil {
		t.Fatalf("decode session.updated: %v", decErr)
	}
	if createdSummary.GitStatus == nil || createdSummary.GitStatus.Branch != "main" || createdSummary.GitStatus.ChangedFiles != 1 {
		t.Fatalf("expected initial gitStatus on create, got %+v", createdSummary.GitStatus)
	}
	sid := createdSummary.SessionID

	// 2. session.open_diff_review 返回 [ack(DiffReviewSnapshot), session.updated]。
	diffEnv := mustNewEnvelope(t, "m_diff_1", protocol.TypeSessionOpenDiffReview, &sid, 1001, protocol.SessionOpenDiffReviewPayload{
		Target: protocol.DiffTargetStaged,
	})
	diffResps, err := h.HandleMessage(ctx, "ios-1", diffEnv)
	if err != nil || len(diffResps) != 2 {
		t.Fatalf("session.open_diff_review failed: err=%v resps=%+v", err, diffResps)
	}
	if diffResps[0].Type != protocol.TypeAck || diffResps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("unexpected response types: %s, %s", diffResps[0].Type, diffResps[1].Type)
	}
	var ack protocol.AckPayload
	if decErr := diffResps[0].DecodePayload(&ack); decErr != nil {
		t.Fatalf("decode ack: %v", decErr)
	}
	var snap protocol.DiffReviewSnapshot
	if decErr := json.Unmarshal(ack.Data, &snap); decErr != nil {
		t.Fatalf("decode diff snapshot: %v", decErr)
	}
	if snap.Target != protocol.DiffTargetStaged || len(snap.Files) != 1 || snap.Summary.ChangedFiles != 2 {
		t.Fatalf("unexpected diff snapshot: %+v", snap)
	}

	// 3. 缺失 sessionId 返回 SESSION_NOT_FOUND。
	missingSID := "sess_missing"
	missingEnv := mustNewEnvelope(t, "m_diff_missing", protocol.TypeSessionOpenDiffReview, &missingSID, 1002, protocol.SessionOpenDiffReviewPayload{})
	missingResps, err := h.HandleMessage(ctx, "ios-1", missingEnv)
	if err != nil || len(missingResps) != 1 || missingResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error for missing session, got err=%v resps=%+v", err, missingResps)
	}
	var missingErr protocol.ErrorPayload
	if decErr := missingResps[0].DecodePayload(&missingErr); decErr != nil || missingErr.Code != protocol.ErrSessionNotFound {
		t.Fatalf("expected SESSION_NOT_FOUND, got %+v err=%v", missingErr, decErr)
	}

	// 4. 非法 target 映射为 REVIEW_ADAPTER_FAILED。
	gitMock.mu.Lock()
	gitMock.diffErr = plannotator.ErrInvalidDiffTarget
	gitMock.mu.Unlock()
	badEnv := mustNewEnvelope(t, "m_diff_bad", protocol.TypeSessionOpenDiffReview, &sid, 1003, protocol.SessionOpenDiffReviewPayload{Target: "bogus"})
	badResps, err := h.HandleMessage(ctx, "ios-1", badEnv)
	if err != nil || len(badResps) != 1 || badResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error for invalid target, got err=%v resps=%+v", err, badResps)
	}
	var badErr protocol.ErrorPayload
	if decErr := badResps[0].DecodePayload(&badErr); decErr != nil || badErr.Code != protocol.ErrReviewAdapterFailed {
		t.Fatalf("expected REVIEW_ADAPTER_FAILED, got %+v err=%v", badErr, decErr)
	}

	// 5. turn_end 事件触发异步 GitStatus 刷新并广播 session.updated。
	afterTurnStatus := updatedStatus
	afterTurnStatus.ChangedFiles = 3
	afterTurnStatus.Additions = 20
	gitMock.mu.Lock()
	gitMock.diffErr = nil
	gitMock.status = &afterTurnStatus
	gitMock.mu.Unlock()

	fh.events <- agent.NormalizedEvent{
		Kind: agent.EventKindSessionEvent,
		TS:   3000,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:  1,
			Kind: "turn_end",
			Data: json.RawMessage(`{"stopReason":"end_turn"}`),
		},
	}

	waitUntil(t, func() bool {
		bcastMu.Lock()
		defer bcastMu.Unlock()
		for _, ev := range bcastOut {
			if ev.Type != protocol.TypeSessionUpdated {
				continue
			}
			var s protocol.SessionSummary
			if decErr := ev.DecodePayload(&s); decErr == nil && s.GitStatus != nil && s.GitStatus.ChangedFiles == 3 {
				return true
			}
		}
		return false
	}, "turn_end refreshes gitStatus and broadcasts session.updated")
}

type mockResumeProvider struct {
	mu      sync.Mutex
	specs   []agent.SessionSpec
	handles []*fakeSessionHandle
}

func (m *mockResumeProvider) Kind() string { return agent.ProviderKindPiRPC }

func (m *mockResumeProvider) Start(_ context.Context, spec agent.SessionSpec) (agent.SessionHandle, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.specs = append(m.specs, spec)
	sid := spec.SessionID
	if sid == "" {
		sid = "sess_mock_resumed"
	}
	fh := newFakeSessionHandle(sid, spec.Cwd, filepath.Base(spec.Cwd))
	fh.summary.Mode = spec.Mode
	fh.summary.Title = spec.Title
	fh.summary.LatestSeq = spec.InitialSeq
	fh.summary.IsScratchpad = spec.Scratchpad
	fh.summary.UpdatedAt = 5000
	m.handles = append(m.handles, fh)
	return fh, nil
}

func (m *mockResumeProvider) ListActive() []protocol.SessionSummary { return nil }

func TestHubHistoricalSessionsListAttachAndResume(t *testing.T) {
	t.Parallel()
	ctx := context.Background()
	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "work")
	piSessionsDir := filepath.Join(tmp, "pi-sessions")
	if err := os.MkdirAll(allowedRoot, 0o700); err != nil {
		t.Fatalf("mkdir allowedRoot: %v", err)
	}
	if err := os.MkdirAll(piSessionsDir, 0o700); err != nil {
		t.Fatalf("mkdir piSessionsDir: %v", err)
	}
	resumeFile := filepath.Join(piSessionsDir, "hist-1.jsonl")
	if err := os.WriteFile(resumeFile, []byte("{}\n"), 0o600); err != nil {
		t.Fatalf("write resumeFile: %v", err)
	}

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	// 写入 1 条带 sessionFile 的历史会话（模拟进程崩溃前的 running 残留态 -> list 应归一化为 closed + resumable=true）。
	if err = st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   "sess_hist_resumable",
		Provider:    agent.ProviderKindPiRPC,
		Source:      protocol.SessionSourceRPC,
		Mode:        protocol.SessionModeNormal,
		Cwd:         allowedRoot,
		ProjectName: "work",
		Title:       "Resumable History",
		State:       protocol.SessionStateRunning,
		LatestSeq:   12,
		SessionFile: resumeFile,
		CreatedAt:   1000,
		UpdatedAt:   2000,
	}); err != nil {
		t.Fatalf("upsert resumable session: %v", err)
	}
	if err = st.AppendSessionEvent(ctx, store.SessionEventRecord{
		SessionID: "sess_hist_resumable",
		Seq:       12,
		Kind:      "user_message",
		DataJSON:  `{"text":"old msg","delivery":"prompt"}`,
		TS:        2000,
	}); err != nil {
		t.Fatalf("append event: %v", err)
	}

	// 写入 1 条无 sessionFile 的历史会话（应为 closed + resumable=false）。
	if err = st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   "sess_hist_readonly",
		Provider:    agent.ProviderKindPiRPC,
		Source:      protocol.SessionSourceRPC,
		Mode:        protocol.SessionModeNormal,
		Cwd:         allowedRoot,
		ProjectName: "work",
		Title:       "ReadOnly History",
		State:       protocol.SessionStateClosed,
		LatestSeq:   5,
		CreatedAt:   900,
		UpdatedAt:   1500,
	}); err != nil {
		t.Fatalf("upsert readonly session: %v", err)
	}

	prov := &mockResumeProvider{}
	h := New(Options{
		HostID:        "host-1",
		HostName:      "Mac",
		AllowedRoots:  []string{allowedRoot},
		PiSessionsDir: piSessionsDir,
		Store:         st,
		Provider:      prov,
		Now:           func() time.Time { return time.UnixMilli(5000) },
	})
	h.Start(ctx)
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	// 1. session.list 合并历史会话并正确归一化状态与 resumable。
	listEnv := mustNewEnvelope(t, "m_list_hist", protocol.TypeSessionList, nil, 3000, map[string]any{})
	listResps, err := h.HandleMessage(ctx, "ios-1", listEnv)
	if err != nil || len(listResps) != 1 {
		t.Fatalf("session.list failed: err=%v len=%d", err, len(listResps))
	}
	var snap protocol.SessionSnapshotPayload
	if decErr := listResps[0].DecodePayload(&snap); decErr != nil {
		t.Fatalf("decode snapshot: %v", decErr)
	}
	if len(snap.Sessions) != 2 {
		t.Fatalf("expected 2 historical sessions, got %+v", snap.Sessions)
	}
	if snap.Sessions[0].SessionID != "sess_hist_resumable" || snap.Sessions[0].State != protocol.SessionStateClosed || !snap.Sessions[0].Resumable {
		t.Fatalf("unexpected resumable summary: %+v", snap.Sessions[0])
	}
	if snap.Sessions[1].SessionID != "sess_hist_readonly" || snap.Sessions[1].State != protocol.SessionStateClosed || snap.Sessions[1].Resumable {
		t.Fatalf("unexpected readonly summary: %+v", snap.Sessions[1])
	}

	// 2. session.attach 可挂载 SQLite 历史会话并回放事件。
	resumableID := "sess_hist_resumable"
	attachEnv := mustNewEnvelope(t, "m_attach_hist", protocol.TypeSessionAttach, &resumableID, 3001, protocol.SessionAttachPayload{LastSeq: 0})
	attachResps, err := h.HandleMessage(ctx, "ios-1", attachEnv)
	if err != nil || len(attachResps) < 3 {
		t.Fatalf("session.attach historical failed: err=%v len=%d", err, len(attachResps))
	}
	if attachResps[0].Type != protocol.TypeAck || attachResps[1].Type != protocol.TypeSessionUpdated || attachResps[2].Type != protocol.TypeSessionEventsPage {
		t.Fatalf("unexpected attach sequence: %s %s %s", attachResps[0].Type, attachResps[1].Type, attachResps[2].Type)
	}

	// 3. 向不可恢复历史会话发送 prompt 必须返回 PI_START_FAILED（不可返回 SESSION_NOT_FOUND）。
	roID := "sess_hist_readonly"
	roPromptEnv := mustNewEnvelope(t, "m_prompt_ro", protocol.TypeSessionPrompt, &roID, 3002, protocol.SessionPromptPayload{Text: "hi"})
	roResps, err := h.HandleMessage(ctx, "ios-1", roPromptEnv)
	if err != nil || len(roResps) != 1 || roResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error for readonly prompt, got err=%v resps=%+v", err, roResps)
	}
	var roErr protocol.ErrorPayload
	if decErr := roResps[0].DecodePayload(&roErr); decErr != nil || roErr.Code != protocol.ErrPiStartFailed {
		t.Fatalf("expected PI_START_FAILED, got %+v err=%v", roErr, decErr)
	}

	// 4. 向可恢复历史会话发送 prompt 应透明唤醒原 sessionId 并携带 InitialSeq=12 与 TrustedResumeFile=true。
	resumePromptEnv := mustNewEnvelope(t, "m_prompt_res", protocol.TypeSessionPrompt, &resumableID, 3003, protocol.SessionPromptPayload{Text: "resume now"})
	resResps, err := h.HandleMessage(ctx, "ios-1", resumePromptEnv)
	if err != nil || len(resResps) < 2 {
		t.Fatalf("resume prompt failed: err=%v resps=%+v", err, resResps)
	}
	if resResps[0].Type != protocol.TypeAck || resResps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("unexpected resume response types: %s %s", resResps[0].Type, resResps[1].Type)
	}
	prov.mu.Lock()
	if len(prov.specs) != 1 {
		prov.mu.Unlock()
		t.Fatalf("expected 1 Start call, got %d", len(prov.specs))
	}
	gotSpec := prov.specs[0]
	prov.mu.Unlock()
	if gotSpec.SessionID != resumableID || !gotSpec.TrustedResumeFile || gotSpec.InitialSeq != 12 || gotSpec.ResumeSessionPath != resumeFile {
		t.Fatalf("unexpected resume spec: %+v", gotSpec)
	}
}

func TestHubAutoDeriveTitleAndLegacyBackfill(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "hub_titles.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	tmpRoot := t.TempDir()
	projectDir := filepath.Join(tmpRoot, "AIWork")
	if mkErr := os.MkdirAll(projectDir, 0o755); mkErr != nil {
		t.Fatalf("mkdir projectDir: %v", mkErr)
	}

	// 1. Seed a legacy closed session whose title was hardcoded to projectName "AIWork",
	// with a first user_message event in session_events.
	if upsertErr := st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   "sess_legacy_01",
		Provider:    agent.ProviderKindPiBridge,
		Source:      protocol.SessionSourceTerminal,
		Mode:        protocol.SessionModeNormal,
		Cwd:         projectDir,
		ProjectName: "AIWork",
		Title:       "AIWork",
		State:       protocol.SessionStateClosed,
		LatestSeq:   2,
		CreatedAt:   1000,
		UpdatedAt:   2000,
	}); upsertErr != nil {
		t.Fatalf("seed legacy session: %v", upsertErr)
	}
	if appendErr := st.AppendSessionEvent(ctx, store.SessionEventRecord{
		SessionID: "sess_legacy_01",
		Seq:       1,
		Kind:      "user_message",
		DataJSON:  `{"text":"/plan 修复会话列表重复显示项目名","delivery":"prompt"}`,
		TS:        2500,
	}); appendErr != nil {
		t.Fatalf("seed user_message event: %v", appendErr)
	}

	// 2. Seed an empty legacy session with no events -> should surface empty title (UI shows "新会话").
	if upsertErr := st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   "sess_empty_02",
		Provider:    agent.ProviderKindPiRPC,
		Source:      protocol.SessionSourceRPC,
		Mode:        protocol.SessionModeNormal,
		Cwd:         projectDir,
		ProjectName: "AIWork",
		Title:       "AIWork",
		State:       protocol.SessionStateClosed,
		LatestSeq:   0,
		CreatedAt:   900,
		UpdatedAt:   1900,
	}); upsertErr != nil {
		t.Fatalf("seed empty session: %v", upsertErr)
	}

	h := New(Options{
		HostID:       "host-1",
		HostName:     "mac",
		AllowedRoots: []string{tmpRoot},
		Store:        st,
	})
	defer func() {
		if closeErr := h.Close(ctx); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	listEnv := mustNewEnvelope(t, "m_list_titles", protocol.TypeSessionList, nil, 4000, struct{}{})
	listResps, err := h.HandleMessage(ctx, "ios-1", listEnv)
	if err != nil || len(listResps) != 1 {
		t.Fatalf("session.list failed: err=%v len=%d", err, len(listResps))
	}
	var snap protocol.SessionSnapshotPayload
	if decErr := listResps[0].DecodePayload(&snap); decErr != nil {
		t.Fatalf("decode snapshot: %v", decErr)
	}
	if len(snap.Sessions) != 2 {
		t.Fatalf("expected 2 sessions, got %d", len(snap.Sessions))
	}
	if snap.Sessions[0].Title != "修复会话列表重复显示项目名" {
		t.Fatalf("expected backfilled title, got %q", snap.Sessions[0].Title)
	}
	if snap.Sessions[1].Title != "" {
		t.Fatalf("expected empty title for zero-message legacy session, got %q", snap.Sessions[1].Title)
	}

	// Verify backfilled title was persisted back into SQLite.
	persisted, err := st.GetSessionByID(ctx, "sess_legacy_01")
	if err != nil || persisted.Title != "修复会话列表重复显示项目名" {
		t.Fatalf("expected persisted backfilled title, got %+v err=%v", persisted, err)
	}

	// 3. Live untitled session receives first user_message -> auto-derives title and keeps it across state updates.
	liveHandle := newFakeSessionHandle("sess_live_03", projectDir, "AIWork")
	liveHandle.summary.Title = ""
	h.RegisterExternalSession(liveHandle, "ck_live_03")
	liveHandle.events <- agent.NormalizedEvent{
		Kind: agent.EventKindSessionEvent,
		TS:   5000,
		SessionEvent: &protocol.SessionEventPayload{
			Seq:  1,
			Kind: "user_message",
			Data: json.RawMessage(`{"text":"帮我重构消息列表为 UICollectionView","delivery":"prompt"}`),
		},
	}
	liveHandle.events <- agent.NormalizedEvent{
		Kind: agent.EventKindSessionUpdated,
		TS:   5100,
		Summary: &protocol.SessionSummary{
			SessionID:   "sess_live_03",
			Provider:    agent.ProviderKindPiBridge,
			Source:      protocol.SessionSourceTerminal,
			Mode:        protocol.SessionModeNormal,
			Cwd:         projectDir,
			ProjectName: "AIWork",
			Title:       "AIWork", // default title from provider must NOT overwrite derived title
			State:       protocol.SessionStateIdle,
			LatestSeq:   1,
			UpdatedAt:   5100,
		},
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		h.mu.RLock()
		gotTitle := ""
		if ms, ok := h.sessions["sess_live_03"]; ok {
			gotTitle = ms.summary.Title
		}
		h.mu.RUnlock()
		if gotTitle == "帮我重构消息列表为 UICollectionView" {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for auto-derived live session title")
}

func TestHubSessionRenameActiveAndHistorical(t *testing.T) {
	ctx := context.Background()
	tmpRoot := t.TempDir()
	projectDir := filepath.Join(tmpRoot, "AIWork")
	if err := os.MkdirAll(projectDir, 0o750); err != nil {
		t.Fatalf("mkdir project dir: %v", err)
	}

	st, err := store.Open(filepath.Join(tmpRoot, "rename.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	// Seed a closed historical session in SQLite.
	if upsertErr := st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   "sess_hist_rename",
		Provider:    agent.ProviderKindPiRPC,
		Source:      protocol.SessionSourceRPC,
		Mode:        protocol.SessionModeNormal,
		Cwd:         projectDir,
		ProjectName: "AIWork",
		Title:       "旧历史标题",
		State:       protocol.SessionStateClosed,
		LatestSeq:   3,
		CreatedAt:   1000,
		UpdatedAt:   2000,
	}); upsertErr != nil {
		t.Fatalf("seed historical session: %v", upsertErr)
	}

	h := New(Options{
		HostID:       "host-1",
		HostName:     "mac",
		AllowedRoots: []string{tmpRoot},
		Store:        st,
	})
	defer func() {
		if closeErr := h.Close(ctx); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	// 1. Register an active session and rename it.
	liveHandle := newFakeSessionHandle("sess_active_rename", projectDir, "AIWork")
	liveHandle.summary.Title = ""
	h.RegisterExternalSession(liveHandle, "ck_active_rename")

	activeSID := "sess_active_rename"
	renameActiveEnv := mustNewEnvelope(t, "m_rename_active", protocol.TypeSessionRename, &activeSID, 3000, protocol.SessionRenamePayload{
		Title: "  重构   消息列表 \n",
	})
	resps, err := h.HandleMessage(ctx, "ios-1", renameActiveEnv)
	if err != nil {
		t.Fatalf("rename active session failed: %v", err)
	}
	if len(resps) != 2 || resps[0].Type != protocol.TypeAck || resps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("expected [ack, session.updated], got %+v", resps)
	}
	var updatedActive protocol.SessionSummary
	if decErr := resps[1].DecodePayload(&updatedActive); decErr != nil {
		t.Fatalf("decode active updated summary: %v", decErr)
	}
	if updatedActive.Title != "重构 消息列表" {
		t.Fatalf("expected normalized title, got %q", updatedActive.Title)
	}

	// Subsequent EventKindSessionUpdated carrying default projectName must NOT overwrite renamed title.
	liveHandle.events <- agent.NormalizedEvent{
		Kind: agent.EventKindSessionUpdated,
		TS:   3100,
		Summary: &protocol.SessionSummary{
			SessionID:   activeSID,
			Provider:    agent.ProviderKindPiBridge,
			Source:      protocol.SessionSourceTerminal,
			Mode:        protocol.SessionModeNormal,
			Cwd:         projectDir,
			ProjectName: "AIWork",
			Title:       "AIWork",
			State:       protocol.SessionStateIdle,
			LatestSeq:   2,
			UpdatedAt:   3100,
		},
	}
	deadline := time.Now().Add(1 * time.Second)
	for time.Now().Before(deadline) {
		h.mu.RLock()
		seq := uint64(0)
		title := ""
		if ms, ok := h.sessions[activeSID]; ok {
			seq = ms.summary.LatestSeq
			title = ms.summary.Title
		}
		h.mu.RUnlock()
		if seq == 2 {
			if title != "重构 消息列表" {
				t.Fatalf("renamed title was overwritten by default provider title: %q", title)
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	persistedActive, err := st.GetSessionByID(ctx, activeSID)
	if err != nil || persistedActive.Title != "重构 消息列表" {
		t.Fatalf("expected active title persisted in sqlite, got %+v err=%v", persistedActive, err)
	}

	// 2. Rename closed historical session in SQLite.
	histSID := "sess_hist_rename"
	renameHistEnv := mustNewEnvelope(t, "m_rename_hist", protocol.TypeSessionRename, &histSID, 4000, protocol.SessionRenamePayload{
		Title: "归档需求复盘",
	})
	histResps, err := h.HandleMessage(ctx, "ios-1", renameHistEnv)
	if err != nil {
		t.Fatalf("rename historical session failed: %v", err)
	}
	if len(histResps) != 2 || histResps[0].Type != protocol.TypeAck || histResps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("expected [ack, session.updated] for historical rename, got %+v", histResps)
	}
	var updatedHist protocol.SessionSummary
	if decErr := histResps[1].DecodePayload(&updatedHist); decErr != nil {
		t.Fatalf("decode historical updated summary: %v", decErr)
	}
	if updatedHist.Title != "归档需求复盘" {
		t.Fatalf("expected historical title updated, got %q", updatedHist.Title)
	}
	persistedHist, err := st.GetSessionByID(ctx, histSID)
	if err != nil || persistedHist.Title != "归档需求复盘" {
		t.Fatalf("expected historical title persisted in sqlite, got %+v err=%v", persistedHist, err)
	}

	// 3. Reject empty title.
	emptyEnv := mustNewEnvelope(t, "m_rename_empty", protocol.TypeSessionRename, &activeSID, 5000, protocol.SessionRenamePayload{
		Title: "   \n\t ",
	})
	emptyResps, err := h.HandleMessage(ctx, "ios-1", emptyEnv)
	if err != nil || len(emptyResps) != 1 || emptyResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error envelope for empty title, got %+v err=%v", emptyResps, err)
	}

	// 4. Reject unknown sessionId with SESSION_NOT_FOUND.
	missingSID := "sess_does_not_exist"
	missingEnv := mustNewEnvelope(t, "m_rename_missing", protocol.TypeSessionRename, &missingSID, 6000, protocol.SessionRenamePayload{
		Title: "新名称",
	})
	missingResps, err := h.HandleMessage(ctx, "ios-1", missingEnv)
	if err != nil || len(missingResps) != 1 || missingResps[0].Type != protocol.TypeError {
		t.Fatalf("expected error envelope for unknown session, got %+v err=%v", missingResps, err)
	}
	var errPayload protocol.ErrorPayload
	if decErr := missingResps[0].DecodePayload(&errPayload); decErr != nil {
		t.Fatalf("decode error payload: %v", decErr)
	}
	if errPayload.Code != protocol.ErrSessionNotFound {
		t.Fatalf("expected SESSION_NOT_FOUND, got %s", errPayload.Code)
	}
}
