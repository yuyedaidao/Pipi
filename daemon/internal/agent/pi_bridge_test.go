package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestNewPiBridgeProviderRejectsNonLoopback(t *testing.T) {
	badAddrs := []string{
		"",
		":19480",
		"0.0.0.0:19480",
		"192.168.1.10:19480",
		"example.com:19480",
	}
	for _, addr := range badAddrs {
		if _, err := NewPiBridgeProvider(PiBridgeOptions{
			ListenAddr: addr,
			Secret:     "test-secret",
		}); err == nil {
			t.Fatalf("expected non-loopback addr %q to be rejected", addr)
		}
	}

	if _, err := NewPiBridgeProvider(PiBridgeOptions{
		ListenAddr: "127.0.0.1:0",
		Secret:     "",
	}); err == nil {
		t.Fatal("expected empty bridge secret to be rejected")
	}
}

func TestPiBridgeProviderAuthAndIdempotentTakeover(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	const secret = "bridge-secret-0123456789abcdef"

	var (
		mu       sync.Mutex
		attached []SessionHandle
	)
	provider, err := NewPiBridgeProvider(PiBridgeOptions{
		ListenAddr:      "127.0.0.1:0",
		Secret:          secret,
		DisconnectGrace: 300 * time.Millisecond,
		OnSessionAttach: func(handle SessionHandle, _ string) {
			mu.Lock()
			attached = append(attached, handle)
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("NewPiBridgeProvider: %v", err)
	}
	if _, err = provider.StartListening(); err != nil {
		t.Fatalf("StartListening: %v", err)
	}
	serveDone := make(chan error, 1)
	go func() {
		serveDone <- provider.Serve(ctx)
	}()
	defer func() {
		cancel()
		if serveErr := <-serveDone; serveErr != nil && !errors.Is(serveErr, context.Canceled) {
			t.Logf("bridge serve exited: %v", serveErr)
		}
	}()

	wsURL := "ws://" + provider.Addr() + BridgeWSPath

	// 1. 缺失或错误 X-Pipi-Bridge-Secret 必须返回 401。
	if _, resp, dialErr := websocket.Dial(ctx, wsURL, nil); dialErr == nil {
		t.Fatal("expected unauthorized dial without secret to fail")
	} else if resp != nil && resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without secret, got %d", resp.StatusCode)
	}

	badHeaders := http.Header{BridgeSecretHeader: []string{"wrong-secret"}}
	if _, resp, dialErr := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: badHeaders}); dialErr == nil {
		t.Fatal("expected unauthorized dial with wrong secret to fail")
	} else if resp != nil && resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 with wrong secret, got %d", resp.StatusCode)
	}

	// 2. 携带合法密钥连接并注册终端会话。
	headers := http.Header{BridgeSecretHeader: []string{secret}}
	conn1, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial valid bridge ws: %v", err)
	}
	defer func() {
		if closeErr := conn1.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			t.Logf("close conn1: %v", closeErr)
		}
	}()

	clientKey := "sha256-session-file-abc123"
	reg1 := dialRegister(t, ctx, conn1, clientKey, "/tmp/demo-repo", "Demo Terminal")
	if reg1.Reused {
		t.Fatalf("expected first registration reused=false, got true")
	}
	if reg1.SessionID == "" {
		t.Fatal("expected non-empty sessionId")
	}
	if active := provider.ListActive(); len(active) != 1 || active[0].Source != protocol.SessionSourceTerminal {
		t.Fatalf("expected 1 active terminal session, got %+v", active)
	}

	// 3. 获取句柄并验证事件上报、阻塞 UI 请求过滤以及反向指令下发。
	mu.Lock()
	handle := attached[0]
	mu.Unlock()

	writeTestJSON(t, ctx, conn1, map[string]any{
		"type": "bridge.event",
		"kind": "turn_start",
		"data": map[string]any{},
	})
	writeTestJSON(t, ctx, conn1, map[string]any{
		"type": "bridge.event",
		"kind": "text_delta",
		"data": map[string]any{"delta": "hello from terminal"},
	})
	// 非阻塞 UI 类型必须被静默过滤。
	writeTestJSON(t, ctx, conn1, map[string]any{
		"type": "bridge.event",
		"uiRequest": map[string]any{
			"requestId": "ui-ignored",
			"kind":      "setStatus",
			"title":     "ignored",
		},
	})
	// 阻塞型 confirm 必须正常放行。
	writeTestJSON(t, ctx, conn1, map[string]any{
		"type": "bridge.event",
		"uiRequest": map[string]any{
			"requestId": "ui-confirm-1",
			"kind":      "confirm",
			"title":     "Run migration?",
			"message":   "Proceed with DB migration?",
		},
	})

	var sawDelta, sawUI bool
	deadline := time.After(2 * time.Second)
	for !sawDelta || !sawUI {
		select {
		case ev := <-handle.Events():
			if ev.Kind == EventKindSessionEvent && ev.SessionEvent != nil && ev.SessionEvent.Kind == "text_delta" {
				sawDelta = true
			}
			if ev.Kind == EventKindUIRequest && ev.UIRequest != nil {
				if ev.UIRequest.RequestID == "ui-ignored" {
					t.Fatal("non-blocking UI request should have been filtered")
				}
				if ev.UIRequest.RequestID == "ui-confirm-1" {
					sawUI = true
				}
			}
		case <-deadline:
			t.Fatalf("timed out waiting for bridge events (sawDelta=%v sawUI=%v)", sawDelta, sawUI)
		}
	}

	// 反向发送 RespondUI、Steer、FollowUp、Abort 并校验扩展侧收到对应 bridge.command。
	if err = handle.RespondUI(ctx, UIResponse{RequestID: "ui-confirm-1", Cancelled: false, Value: true}); err != nil {
		t.Fatalf("RespondUI: %v", err)
	}
	cmdUI := readTestCommand(t, ctx, conn1)
	if cmdUI.Action != "ui_response" || cmdUI.UIResponse == nil || cmdUI.UIResponse.RequestID != "ui-confirm-1" {
		t.Fatalf("unexpected ui_response command: %+v", cmdUI)
	}

	if err = handle.Steer(ctx, "focus on tests"); err != nil {
		t.Fatalf("Steer: %v", err)
	}
	cmdSteer := readTestCommand(t, ctx, conn1)
	if cmdSteer.Action != "steer" || cmdSteer.Text != "focus on tests" {
		t.Fatalf("unexpected steer command: %+v", cmdSteer)
	}

	if err = handle.FollowUp(ctx, "also update docs"); err != nil {
		t.Fatalf("FollowUp: %v", err)
	}
	cmdFollow := readTestCommand(t, ctx, conn1)
	if cmdFollow.Action != "follow_up" || cmdFollow.Text != "also update docs" {
		t.Fatalf("unexpected follow_up command: %+v", cmdFollow)
	}

	if err = handle.Abort(ctx); err != nil {
		t.Fatalf("Abort: %v", err)
	}
	cmdAbort := readTestCommand(t, ctx, conn1)
	if cmdAbort.Action != "abort" {
		t.Fatalf("unexpected abort command: %+v", cmdAbort)
	}

	// 4. 终端侧先完成 UI 交互（uiRequestResolved）应清除 pendingUIRequestId 并恢复 running 状态。
	writeTestJSON(t, ctx, conn1, map[string]any{
		"type": "bridge.event",
		"uiRequest": map[string]any{
			"requestId": "ui-terminal-resolved",
			"kind":      "select",
			"title":     "Permission Required",
			"options": []map[string]any{
				{"id": "key:y", "label": "(y) Yes"},
				{"id": "key:n", "label": "(n) No"},
			},
		},
	})
	waitUntil(t, 2*time.Second, func() bool {
		s := handle.Summary()
		return s.State == protocol.SessionStateWaitingUI && s.PendingUIRequestID != nil && *s.PendingUIRequestID == "ui-terminal-resolved"
	}, "session entered waiting_ui for ui-terminal-resolved")

	writeTestJSON(t, ctx, conn1, map[string]any{
		"type":              "bridge.event",
		"uiRequestResolved": "ui-terminal-resolved",
	})
	waitUntil(t, 2*time.Second, func() bool {
		s := handle.Summary()
		return s.State == protocol.SessionStateRunning && s.PendingUIRequestID == nil
	}, "session cleared pendingUIRequestId after uiRequestResolved")

	// 5. 同一 clientSessionKey 重新连接（如网络抖动）：幂等复用同一 sessionId 且不产生重复项。
	conn2, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial second bridge ws: %v", err)
	}
	defer func() {
		if closeErr := conn2.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			t.Logf("close conn2: %v", closeErr)
		}
	}()

	reg2 := dialRegister(t, ctx, conn2, clientKey, "/tmp/demo-repo", "Demo Terminal Updated")
	if !reg2.Reused || reg2.SessionID != reg1.SessionID {
		t.Fatalf("expected reused sessionId %q, got reused=%v id=%q", reg1.SessionID, reg2.Reused, reg2.SessionID)
	}
	if active := provider.ListActive(); len(active) != 1 {
		t.Fatalf("expected exactly 1 active session after reconnect, got %d", len(active))
	}

	// 5. 终端退出发送 bridge.unregister -> 立即清理。
	writeTestJSON(t, ctx, conn2, map[string]any{"type": "bridge.unregister", "reason": "session_shutdown"})
	waitUntil(t, 2*time.Second, func() bool {
		return len(provider.ListActive()) == 0
	}, "session removed after bridge.unregister")
}

func TestPiBridgeProviderRestartPersistenceReuse(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	const (
		secret    = "restart-secret-abcdef"
		clientKey = "sha256-restart-key-01"
	)

	// 模拟 SQLite 持久化记录：pipid 重启后通过 LookupSession 返回旧 sessionId 与 latestSeq=12。
	persistedID := "sess_br_persisted01"
	provider, err := NewPiBridgeProvider(PiBridgeOptions{
		ListenAddr:      "127.0.0.1:0",
		Secret:          secret,
		DisconnectGrace: 100 * time.Millisecond,
		LookupSession: func(_ context.Context, key string) (*BridgeSessionLookupResult, error) {
			if key == clientKey {
				return &BridgeSessionLookupResult{SessionID: persistedID, LatestSeq: 12}, nil
			}
			return nil, errors.New("not found")
		},
	})
	if err != nil {
		t.Fatalf("NewPiBridgeProvider: %v", err)
	}
	if _, err = provider.StartListening(); err != nil {
		t.Fatalf("StartListening: %v", err)
	}
	serveDone := make(chan error, 1)
	go func() {
		serveDone <- provider.Serve(ctx)
	}()
	defer func() {
		cancel()
		if serveErr := <-serveDone; serveErr != nil && !errors.Is(serveErr, context.Canceled) {
			t.Logf("bridge serve exited: %v", serveErr)
		}
	}()

	headers := http.Header{BridgeSecretHeader: []string{secret}}
	conn, _, err := websocket.Dial(ctx, "ws://"+provider.Addr()+BridgeWSPath, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial bridge ws: %v", err)
	}
	defer func() {
		if closeErr := conn.Close(websocket.StatusNormalClosure, ""); closeErr != nil {
			t.Logf("close conn: %v", closeErr)
		}
	}()

	reg := dialRegister(t, ctx, conn, clientKey, "/tmp/demo-repo", "Restarted Session")
	if !reg.Reused || reg.SessionID != persistedID || reg.LatestSeq != 12 {
		t.Fatalf("expected persisted reuse (id=%q seq=12), got %+v", persistedID, reg)
	}

	// 新事件应从 seq=13 继续严格递增。
	writeTestJSON(t, ctx, conn, map[string]any{
		"type": "bridge.event",
		"kind": "text_delta",
		"data": map[string]any{"delta": "after restart"},
	})
	waitUntil(t, 2*time.Second, func() bool {
		active := provider.ListActive()
		return len(active) == 1 && active[0].LatestSeq == 13
	}, "latestSeq advanced to 13 after restart")

	// 模拟异常断连（无 unregister）超时后自动回收。
	if closeErr := conn.Close(websocket.StatusAbnormalClosure, "crash"); closeErr != nil {
		t.Logf("close conn abnormal: %v", closeErr)
	}
	waitUntil(t, 2*time.Second, func() bool {
		return len(provider.ListActive()) == 0
	}, "session closed after disconnect grace timeout")
}

func dialRegister(t *testing.T, ctx context.Context, conn *websocket.Conn, clientKey, cwd, title string) bridgeRegisteredFrame {
	t.Helper()
	writeTestJSON(t, ctx, conn, map[string]any{
		"type":             "bridge.register",
		"clientSessionKey": clientKey,
		"pid":              12345,
		"cwd":              cwd,
		"title":            title,
		"model":            "deepseek/deepseek-v4.1",
		"thinkingLevel":    "high",
		"state":            "idle",
		"sessionFile":      "/tmp/pi-sessions/bridge-demo.jsonl",
	})

	rctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	_, raw, err := conn.Read(rctx)
	if err != nil {
		t.Fatalf("read bridge.registered: %v", err)
	}
	var reg bridgeRegisteredFrame
	if err := json.Unmarshal(raw, &reg); err != nil {
		t.Fatalf("unmarshal bridge.registered: %v", err)
	}
	if reg.Type != "bridge.registered" {
		t.Fatalf("expected bridge.registered, got %s", string(raw))
	}
	return reg
}

func readTestCommand(t *testing.T, ctx context.Context, conn *websocket.Conn) bridgeCommandFrame {
	t.Helper()
	rctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	_, raw, err := conn.Read(rctx)
	if err != nil {
		t.Fatalf("read bridge.command: %v", err)
	}
	var cmd bridgeCommandFrame
	if err := json.Unmarshal(raw, &cmd); err != nil {
		t.Fatalf("unmarshal bridge.command: %v", err)
	}
	if cmd.Type != "bridge.command" {
		t.Fatalf("expected bridge.command, got %s", string(raw))
	}
	return cmd
}

func writeTestJSON(t *testing.T, ctx context.Context, conn *websocket.Conn, payload any) {
	t.Helper()
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal json: %v", err)
	}
	wctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if err := conn.Write(wctx, websocket.MessageText, raw); err != nil {
		t.Fatalf("write ws json: %v", err)
	}
}

func waitUntil(t *testing.T, timeout time.Duration, cond func() bool, desc string) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for: %s", desc)
}
