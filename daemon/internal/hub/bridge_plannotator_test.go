package hub

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/plannotator"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestHubBridgePlannotatorEndToEnd_TerminalAndLightweightRPC(t *testing.T) {
	t.Parallel()

	var approvedCount atomic.Int32
	planSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set(plannotator.PlannotatorServerHeader, "1")
		switch r.URL.Path {
		case "/api/plan":
			if err := json.NewEncoder(w).Encode(map[string]any{
				"plan":          "# Bridge Plan\n\nDirect Pi extension review.",
				"mode":          "plan",
				"serverSession": "srv-bridge-plan-1",
				"projectRoot":   "/Users/wyq/Work/Project/2026/Pipi",
			}); err != nil {
				t.Errorf("encode plan: %v", err)
			}
		case "/api/approve":
			approvedCount.Add(1)
			if err := json.NewEncoder(w).Encode(map[string]any{"ok": true}); err != nil {
				t.Errorf("encode approve: %v", err)
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer planSrv.Close()

	watcher := plannotator.NewWatcher(plannotator.WatcherOptions{
		BridgeDisconnectGrace: 80 * time.Millisecond,
		Now:                   func() time.Time { return time.UnixMilli(1797600300000) },
	})
	defer watcher.Close()

	adapter, err := plannotator.NewAdapter(plannotator.AdapterOptions{
		Lookup: watcher,
		OnDeadReview: func(reviewID string) {
			watcher.EvictReview(reviewID)
		},
	})
	if err != nil {
		t.Fatalf("NewAdapter: %v", err)
	}

	var (
		hMu     sync.RWMutex
		h       *Hub
		bcastMu sync.Mutex
		bcast   []protocol.InnerEnvelope
	)

	bridgeSecret := "bridge-secret-plannotator-test"
	bridgeProvider, err := agent.NewPiBridgeProvider(agent.PiBridgeOptions{
		ListenAddr: "127.0.0.1:0",
		Secret:     bridgeSecret,
		OnSessionAttach: func(handle agent.SessionHandle, clientSessionKey string) {
			hMu.RLock()
			hubRef := h
			hMu.RUnlock()
			if hubRef != nil {
				hubRef.RegisterExternalSession(handle, clientSessionKey)
			}
		},
		OnPlannotatorOpened: func(pctx context.Context, ownerID string, ev agent.BridgePlannotatorOpened) error {
			hMu.RLock()
			hubRef := h
			hMu.RUnlock()
			var sessionID *string
			if hubRef != nil && ev.SessionID != "" {
				sessionID = hubRef.ValidateSessionID(ev.SessionID)
			}
			return watcher.RegisterBridgeReview(pctx, plannotator.BridgeReviewRegistration{
				OwnerID:   ownerID,
				ReviewID:  ev.ReviewID,
				Action:    ev.Action,
				URL:       ev.URL,
				Cwd:       ev.Cwd,
				Project:   ev.Project,
				Title:     ev.Title,
				SessionID: sessionID,
				PID:       ev.PID,
				OpenedAt:  ev.OpenedAt,
			})
		},
		OnPlannotatorClosed: func(_ string, reviewID string) {
			watcher.UnregisterBridgeReview(reviewID)
		},
		OnConnectionClosed: func(ownerID string) {
			watcher.ScheduleOwnerDisconnect(ownerID, 0)
		},
	})
	if err != nil {
		t.Fatalf("NewPiBridgeProvider: %v", err)
	}

	if _, listenErr := bridgeProvider.StartListening(); listenErr != nil {
		t.Fatalf("StartListening: %v", listenErr)
	}

	hubInst := New(Options{
		HostID:               "host-bridge-pn",
		HostName:             "MacBook",
		AllowedRoots:         []string{t.TempDir()},
		PlannotatorAvailable: true,
		BridgeProvider:       bridgeProvider,
		Watcher:              watcher,
		Adapter:              adapter,
		Broadcaster: func(_ string, env protocol.InnerEnvelope) {
			bcastMu.Lock()
			bcast = append(bcast, env)
			bcastMu.Unlock()
		},
	})
	hMu.Lock()
	h = hubInst
	hMu.Unlock()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go func() {
		if serveErr := bridgeProvider.Serve(ctx); serveErr != nil && ctx.Err() == nil {
			t.Errorf("bridge serve: %v", serveErr)
		}
	}()
	hubInst.Start(ctx)
	hubInst.SetDeviceOnline("dev-ios-1", true)
	defer func() {
		if closeErr := bridgeProvider.Close(context.Background()); closeErr != nil {
			t.Errorf("close bridge: %v", closeErr)
		}
		if closeErr := hubInst.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	wsURL := "ws://" + bridgeProvider.Addr() + agent.BridgeWSPath
	dialOpts := &websocket.DialOptions{
		HTTPHeader: http.Header{agent.BridgeSecretHeader: []string{bridgeSecret}},
	}

	// 1. 轻量 RPC 连接（不发送 bridge.register），上报伪造 sessionId 应降级为独立审批（sessionId == nil）。
	lightConn, resp, err := websocket.Dial(ctx, wsURL, dialOpts)
	if err != nil {
		t.Fatalf("dial lightweight bridge ws: %v", err)
	}
	if resp != nil && resp.Body != nil {
		if closeErr := resp.Body.Close(); closeErr != nil {
			t.Errorf("close dial resp body: %v", closeErr)
		}
	}
	defer func() {
		if closeErr := lightConn.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			t.Logf("close lightConn: %v", closeErr)
		}
	}()

	openedFrame, err := json.Marshal(map[string]any{
		"type":      "bridge.plannotator_opened",
		"reviewId":  "pn-light-01",
		"action":    "plan-review",
		"url":       planSrv.URL,
		"sessionId": "sess_forged_does_not_exist",
		"openedAt":  1797600300000,
	})
	if err != nil {
		t.Fatalf("marshal openedFrame: %v", err)
	}
	if writeErr := lightConn.Write(ctx, websocket.MessageText, openedFrame); writeErr != nil {
		t.Fatalf("write openedFrame: %v", writeErr)
	}

	// 等待 Hub 广播 plannotator.opened。
	deadline := time.Now().Add(2 * time.Second)
	var gotOpened *protocol.PlannotatorOpenedPayload
	for time.Now().Before(deadline) && gotOpened == nil {
		bcastMu.Lock()
		for _, env := range bcast {
			if env.Type == protocol.TypePlannotatorOpened {
				var p protocol.PlannotatorOpenedPayload
				if decErr := env.DecodePayload(&p); decErr == nil && p.ReviewID == "pn-light-01" {
					gotOpened = &p
					break
				}
			}
		}
		bcastMu.Unlock()
		if gotOpened == nil {
			time.Sleep(15 * time.Millisecond)
		}
	}
	if gotOpened == nil {
		t.Fatal("timed out waiting for Hub broadcast of plannotator.opened")
	}
	if gotOpened.SessionID != nil {
		t.Fatalf("forged sessionId must degrade to standalone nil, got %q", *gotOpened.SessionID)
	}
	if gotOpened.Title != "Bridge Plan" {
		t.Fatalf("expected probed title 'Bridge Plan', got %q", gotOpened.Title)
	}

	// 2. 手机端调用 review.fetch 与 review.approve 跑通闭环。
	fetchEnv, err := protocol.NewInnerEnvelope("msg_fetch_1", protocol.TypeReviewFetch, nil, 1797600301000, protocol.ReviewFetchPayload{
		ReviewID: "pn-light-01",
	})
	if err != nil {
		t.Fatalf("build fetchEnv: %v", err)
	}
	fetchReplies, err := hubInst.HandleMessage(ctx, "dev-ios-1", fetchEnv)
	if err != nil || len(fetchReplies) != 1 || fetchReplies[0].Type != protocol.TypeReviewDetail {
		t.Fatalf("expected review.detail reply, got err=%v replies=%+v", err, fetchReplies)
	}

	approveEnv, err := protocol.NewInnerEnvelope("msg_approve_1", protocol.TypeReviewApprove, nil, 1797600302000, protocol.ReviewApprovePayload{
		ReviewID: "pn-light-01",
	})
	if err != nil {
		t.Fatalf("build approveEnv: %v", err)
	}
	approveReplies, err := hubInst.HandleMessage(ctx, "dev-ios-1", approveEnv)
	if err != nil || len(approveReplies) != 1 || approveReplies[0].Type != protocol.TypeAck {
		t.Fatalf("expected ack reply for approve, got err=%v replies=%+v", err, approveReplies)
	}
	if approvedCount.Load() != 1 {
		t.Fatalf("expected upstream /api/approve called once, got %d", approvedCount.Load())
	}
}
