package hub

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
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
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
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type simMobileClient struct {
	t          *testing.T
	deviceID   string
	hostID     string
	ws         *websocket.Conn
	sess       *crypto.Session
	wireMu     *sync.Mutex
	wireFrames *[]string
	inbox      chan protocol.InnerEnvelope
	readErrCh  chan error
	cancelRead context.CancelFunc
}

func newSimMobileClient(
	t *testing.T,
	ctx context.Context,
	relayURL, deviceToken, deviceID, hostID string,
	sess *crypto.Session,
	wireMu *sync.Mutex,
	wireFrames *[]string,
) *simMobileClient {
	t.Helper()
	wsURL := "ws://" + strings.TrimPrefix(strings.TrimPrefix(relayURL, "http://"), "https://") + "/v1/ws"
	ws, resp, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{
			"Authorization": []string{"Bearer " + deviceToken},
		},
	})
	if err != nil {
		status := 0
		if resp != nil {
			status = resp.StatusCode
		}
		t.Fatalf("mobile dial relay ws failed (status=%d): %v", status, err)
	}
	ws.SetReadLimit(4 * 1024 * 1024)

	readCtx, cancel := context.WithCancel(context.Background())
	c := &simMobileClient{
		t:          t,
		deviceID:   deviceID,
		hostID:     hostID,
		ws:         ws,
		sess:       sess,
		wireMu:     wireMu,
		wireFrames: wireFrames,
		inbox:      make(chan protocol.InnerEnvelope, 128),
		readErrCh:  make(chan error, 1),
		cancelRead: cancel,
	}

	go func() {
		for {
			msgType, data, readErr := ws.Read(readCtx)
			if readErr != nil {
				c.readErrCh <- readErr
				return
			}
			if msgType != websocket.MessageText {
				continue
			}
			c.recordWire(string(data))

			var outer protocol.OuterE2EEEnvelope
			if err := json.Unmarshal(data, &outer); err != nil {
				continue
			}
			if outer.Kind != protocol.OuterKindE2EE {
				continue
			}
			inner, openErr := c.sess.OpenInner(readCtx, outer)
			if openErr != nil {
				c.readErrCh <- fmt.Errorf("mobile OpenInner failed: %w", openErr)
				return
			}
			c.inbox <- inner
		}
	}()

	return c
}

func (c *simMobileClient) recordWire(raw string) {
	c.wireMu.Lock()
	*c.wireFrames = append(*c.wireFrames, raw)
	c.wireMu.Unlock()
}

func (c *simMobileClient) Send(ctx context.Context, id string, msgType protocol.MessageType, sessionID *string, payload any) {
	c.t.Helper()
	inner, err := protocol.NewInnerEnvelope(id, msgType, sessionID, time.Now().UnixMilli(), payload)
	if err != nil {
		c.t.Fatalf("build inner envelope %q: %v", msgType, err)
	}
	outer, err := c.sess.SealInner(inner)
	if err != nil {
		c.t.Fatalf("mobile SealInner %q: %v", msgType, err)
	}
	raw, err := json.Marshal(outer)
	if err != nil {
		c.t.Fatalf("marshal outer envelope: %v", err)
	}
	c.recordWire(string(raw))
	if err := c.ws.Write(ctx, websocket.MessageText, raw); err != nil {
		c.t.Fatalf("mobile ws write %q: %v", msgType, err)
	}
}

func (c *simMobileClient) WaitFor(timeout time.Duration, pred func(protocol.InnerEnvelope) bool) protocol.InnerEnvelope {
	c.t.Helper()
	deadline := time.After(timeout)
	for {
		select {
		case env := <-c.inbox:
			if pred(env) {
				return env
			}
		case err := <-c.readErrCh:
			c.t.Fatalf("mobile reader failed while waiting for envelope: %v", err)
		case <-deadline:
			c.t.Fatalf("timed out waiting for expected inner envelope after %s", timeout)
		}
	}
}

func (c *simMobileClient) Close() {
	c.cancelRead()
	if err := c.ws.Close(websocket.StatusNormalClosure, "test done"); err != nil {
		return
	}
}

// TestM1ServerEndToEndWithRealPipiRelay 启动真实 pipi-relay 进程，端到端验证 M1 服务端完整闭环：
//   - E2EE 配对握手（/v1/pair/create -> claim -> poll -> proof 校验 -> confirm）；
//   - 托管 Pi RPC 会话创建、发任务、流式事件、阻塞型 extension_ui_request/response（非阻塞过滤）；
//   - 关联会话（sessionId != nil, plan -> /api/deny）与独立跨 Agent（sessionId == nil, annotate -> /api/feedback）
//     Plannotator 原生审批（review.fetch / review.deny / review.approve）；
//   - 宿主机重启后持久化 send_epoch / recv_epoch 防重放拦截（REPLAY_DETECTED）与客户端自增 epoch 恢复；
//   - 传输线外层密文帧、pipi-relay 进程日志与 relay.db 磁盘三层零明文铁证核查。
func TestM1ServerEndToEndWithRealPipiRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	// 1. 现场编译并启动真实 pipi-relay 进程（监听本地随机空闲端口）。
	relayURL, relayDBPath, relayLogs, stopRelay := startRealPipiRelayProcess(t, ctx)
	defer stopRelay()

	relayClient, err := transport.NewRelayClient(relayURL, &http.Client{Timeout: 10 * time.Second})
	if err != nil {
		t.Fatalf("NewRelayClient: %v", err)
	}
	hz, err := relayClient.Healthz(ctx)
	if err != nil || !hz.OK {
		t.Fatalf("real pipi-relay /healthz failed: resp=%+v err=%v logs=%s", hz, err, relayLogs.String())
	}

	// 2. 通过真实 pipi-relay 完成端到端 E2EE 配对握手。
	const (
		hostID     = "host-e2e-m107"
		hostName   = "MacBook-E2E"
		deviceID   = "ios-e2e-m107"
		deviceName = "iPhone 16 Pro"
		bundleID   = "com.wyq.pipi"
	)
	hostKP, err := crypto.GenerateKeyPair()
	if err != nil {
		t.Fatalf("generate host kp: %v", err)
	}
	iphoneKP, err := crypto.GenerateKeyPair()
	if err != nil {
		t.Fatalf("generate iphone kp: %v", err)
	}
	pairCode, err := crypto.GeneratePairCode()
	if err != nil {
		t.Fatalf("generate pairCode: %v", err)
	}
	pairCodeHash, err := crypto.HashPairCode(pairCode)
	if err != nil {
		t.Fatalf("hash pairCode: %v", err)
	}

	slotResp, err := relayClient.CreatePairSlot(ctx, transport.CreatePairRequest{
		HostID:       hostID,
		HostName:     hostName,
		OS:           "darwin",
		HostPubKey:   hostKP.PublicKeyBase64URL(),
		PairCodeHash: pairCodeHash,
	}, "")
	if err != nil {
		t.Fatalf("CreatePairSlot against real relay: %v", err)
	}
	if slotResp.RelayHostToken == "" {
		t.Fatal("expected relayHostToken from real pipi-relay")
	}
	hostToken := slotResp.RelayHostToken

	// 模拟 iPhone 并发调用真实 POST /v1/pair/claim（该接口阻塞等待宿主机 confirm）。
	proof, err := crypto.ComputePairingProof(pairCode, hostID, deviceID, iphoneKP.PublicKeyBase64URL())
	if err != nil {
		t.Fatalf("ComputePairingProof: %v", err)
	}
	type claimResult struct {
		deviceToken string
		err         error
	}
	claimDone := make(chan claimResult, 1)
	go func() {
		body, marshalErr := json.Marshal(map[string]any{
			"hostId":       hostID,
			"pairCodeHash": pairCodeHash,
			"deviceId":     deviceID,
			"deviceName":   deviceName,
			"bundleId":     bundleID,
			"devicePubKey": iphoneKP.PublicKeyBase64URL(),
			"proof":        proof,
		})
		if marshalErr != nil {
			claimDone <- claimResult{err: marshalErr}
			return
		}
		req, reqErr := http.NewRequestWithContext(ctx, http.MethodPost, relayURL+"/v1/pair/claim", bytes.NewReader(body))
		if reqErr != nil {
			claimDone <- claimResult{err: reqErr}
			return
		}
		req.Header.Set("Content-Type", "application/json")
		resp, doErr := (&http.Client{Timeout: 15 * time.Second}).Do(req)
		if doErr != nil {
			claimDone <- claimResult{err: doErr}
			return
		}
		defer func() {
			if closeErr := resp.Body.Close(); closeErr != nil {
				return
			}
		}()
		raw, readErr := io.ReadAll(resp.Body)
		if readErr != nil {
			claimDone <- claimResult{err: readErr}
			return
		}
		if resp.StatusCode != http.StatusOK {
			claimDone <- claimResult{err: fmt.Errorf("claim status=%d body=%s", resp.StatusCode, string(raw))}
			return
		}
		var out struct {
			RelayDeviceToken string `json:"relayDeviceToken"`
		}
		if decErr := json.Unmarshal(raw, &out); decErr != nil {
			claimDone <- claimResult{err: decErr}
			return
		}
		claimDone <- claimResult{deviceToken: out.RelayDeviceToken}
	}()

	// 宿主机长轮询 GET /v1/pair/poll 收到移动端 claim 后校验 proof 并持久化 E2EE 密钥。
	var claimed *transport.PairClaimView
	for i := 0; i < 10; i++ {
		pollResp, pollErr := relayClient.PollPairSlot(ctx, slotResp.SlotID, hostToken)
		if pollErr != nil {
			t.Fatalf("PollPairSlot: %v", pollErr)
		}
		if pollResp.Status == "claimed" && pollResp.Claim != nil {
			claimed = pollResp.Claim
			break
		}
	}
	if claimed == nil {
		t.Fatal("did not receive pair claim from real pipi-relay")
	}
	if verifyErr := crypto.VerifyPairingProof(pairCode, hostID, claimed.DeviceID, claimed.DevicePubKey, claimed.Proof); verifyErr != nil {
		t.Fatalf("VerifyPairingProof: %v", verifyErr)
	}

	devPub, err := crypto.ParsePublicKeyBase64URL(claimed.DevicePubKey)
	if err != nil {
		t.Fatalf("ParsePublicKeyBase64URL: %v", err)
	}
	hostKeys, err := crypto.DeriveSessionKeys(hostKP.PrivateKey(), devPub, pairCode)
	if err != nil {
		t.Fatalf("host DeriveSessionKeys: %v", err)
	}
	iphoneKeys, err := crypto.DeriveSessionKeys(iphoneKP.PrivateKey(), hostKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("iphone DeriveSessionKeys: %v", err)
	}
	if hostKeys != iphoneKeys {
		t.Fatal("derived session keys mismatch between host and mobile")
	}

	daemonDir := t.TempDir()
	daemonDBPath := filepath.Join(daemonDir, "pipid.db")
	st, err := store.Open(daemonDBPath)
	if err != nil {
		t.Fatalf("open daemon store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close daemon store: %v", closeErr)
		}
	}()

	if upsertErr := st.UpsertPairedDevice(ctx, deviceID, deviceName, bundleID, claimed.DevicePubKey, hostKeys, time.Now().UnixMilli()); upsertErr != nil {
		t.Fatalf("UpsertPairedDevice: %v", upsertErr)
	}
	if _, confirmErr := relayClient.ConfirmPairSlot(ctx, transport.ConfirmPairRequest{
		SlotID:   slotResp.SlotID,
		DeviceID: deviceID,
		Approved: true,
	}, hostToken); confirmErr != nil {
		t.Fatalf("ConfirmPairSlot: %v", confirmErr)
	}

	claimRes := <-claimDone
	if claimRes.err != nil || claimRes.deviceToken == "" {
		t.Fatalf("mobile /v1/pair/claim failed: err=%v token=%q", claimRes.err, claimRes.deviceToken)
	}
	deviceToken := claimRes.deviceToken

	// 3. 准备敏感业务哨兵文案，用于最终验证中继零明文。
	const (
		secretPrompt         = "SECRET_PROMPT_MARKER_9911"
		secretAssistantReply = "SECRET_ASSISTANT_REPLY_8822"
		secretUIPrompt       = "SECRET_UI_PROMPT_7733"
		secretLinkedPlan     = "SECRET_LINKED_PLAN_6644"
		secretStandalonePlan = "SECRET_STANDALONE_PLAN_5555"
		secretCommentText    = "SECRET_COMMENT_TEXT_4466"
		secretApproveNote    = "SECRET_APPROVE_NOTE_3377"
	)

	// 准备托管工作目录与假 pi --mode rpc 脚本。
	workDir := filepath.Join(daemonDir, "workspace", "pipi-demo")
	if err = os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatalf("mkdir workDir: %v", err)
	}
	fakePi := writeFakePiScript(t, daemonDir, secretAssistantReply, secretUIPrompt)

	// 准备两个真实本机 127.0.0.1 Plannotator HTTP 测试服务：
	//   - linkedSrv: 关联会话审批（mode="plan"，验证 /api/plan、/api/deny、/api/approve）
	//   - standaloneSrv: 独立跨 Agent 审批（mode="annotate"，验证 /api/plan、/api/feedback、/api/approve）
	linkedPlanHits := &plannotatorMockState{
		mode:          "plan",
		serverSession: "srv-linked-01",
		planRevision:  1,
		planMarkdown:  "# Linked Plan\n\n" + secretLinkedPlan,
		filePath:      filepath.Join(workDir, "plan.md"),
	}
	linkedSrv := newMockPlannotatorHTTPServer(t, linkedPlanHits)
	defer linkedSrv.Close()

	standalonePlanHits := &plannotatorMockState{
		mode:          "annotate",
		serverSession: "srv-standalone-01",
		planRevision:  3,
		planMarkdown:  "# External Claude Code Plan\n\n" + secretStandalonePlan,
		filePath:      "/tmp/external-claude-project/design.md",
	}
	standaloneSrv := newMockPlannotatorHTTPServer(t, standalonePlanHits)
	defer standaloneSrv.Close()

	// 构造可动态切换的 Plannotator Discover 列表。
	var (
		discoverMu      sync.Mutex
		discoverEntries []plannotator.SessionEntry
	)
	setDiscoverEntries := func(entries []plannotator.SessionEntry) {
		discoverMu.Lock()
		discoverEntries = append([]plannotator.SessionEntry(nil), entries...)
		discoverMu.Unlock()
	}

	var (
		hubMu   sync.RWMutex
		hubInst *Hub
	)
	watcher := plannotator.NewWatcher(plannotator.WatcherOptions{
		ActiveInterval: 30 * time.Millisecond,
		IdleInterval:   60 * time.Millisecond,
		Discover: func(_ context.Context) ([]plannotator.SessionEntry, error) {
			discoverMu.Lock()
			defer discoverMu.Unlock()
			out := make([]plannotator.SessionEntry, len(discoverEntries))
			copy(out, discoverEntries)
			return out, nil
		},
		IsBusy: func() bool {
			hubMu.RLock()
			h := hubInst
			hubMu.RUnlock()
			return h != nil && h.HasActiveWork()
		},
		MatchSession: func(entry plannotator.SessionEntry) *string {
			hubMu.RLock()
			h := hubInst
			hubMu.RUnlock()
			if h == nil {
				return nil
			}
			return h.MatchPlannotatorSession(entry)
		},
	})

	adapter, err := plannotator.NewAdapter(plannotator.AdapterOptions{Lookup: watcher})
	if err != nil {
		t.Fatalf("NewAdapter: %v", err)
	}

	// 将推送触发器也对接真实 pipi-relay 的 /v1/push/notify，顺便验证真实中继白名单校验无误。
	pushSender, err := push.NewHTTPRelaySender(relayURL, hostToken, &http.Client{Timeout: 5 * time.Second})
	if err != nil {
		t.Fatalf("NewHTTPRelaySender: %v", err)
	}
	pushTrigger := push.NewTrigger(push.TriggerOptions{
		HostID:       hostID,
		HostName:     hostName,
		Sender:       pushSender,
		DedupStore:   st,
		DeviceLister: st,
	})
	pushNotifier := PushTriggerAdapter{
		PlannotatorOpened: func(pctx context.Context, projectName string, sessionID *string, reviewID string) (string, error) {
			o, pErr := pushTrigger.NotifyPlannotatorOpened(pctx, projectName, sessionID, reviewID)
			return string(o), pErr
		},
		UIRequest: func(pctx context.Context, projectName, sessionID, requestID string) (string, error) {
			o, pErr := pushTrigger.NotifyUIRequest(pctx, projectName, sessionID, requestID)
			return string(o), pErr
		},
		TaskFinished: func(pctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error) {
			o, pErr := pushTrigger.NotifyTaskFinished(pctx, projectName, sessionID, isError, duration)
			return string(o), pErr
		},
	}

	sleepGuard := power.NewSleepGuard(power.Options{
		Enabled:   true,
		IdleGrace: 50 * time.Millisecond,
		Factory: func() (power.Assertion, error) {
			return noopAssertion{}, nil
		},
	})
	provider := agent.NewPiRPCProvider(agent.PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{filepath.Join(daemonDir, "workspace")},
		ShutdownGrace: 100 * time.Millisecond,
	})

	h := New(Options{
		HostID:               hostID,
		HostName:             hostName,
		AllowedRoots:         []string{filepath.Join(daemonDir, "workspace")},
		PlannotatorAvailable: true,
		Store:                st,
		Provider:             provider,
		Watcher:              watcher,
		Adapter:              adapter,
		Push:                 pushNotifier,
		SleepGuard:           sleepGuard,
	})
	hubMu.Lock()
	hubInst = h
	hubMu.Unlock()

	runCtx1, cancelRun1 := context.WithCancel(ctx)
	connected1 := make(chan struct{}, 1)
	runner1, err := NewRunner(RunnerOptions{
		HostID:         hostID,
		HostToken:      hostToken,
		Hub:            h,
		Store:          st,
		Dialer:         relayClient,
		PingInterval:   5 * time.Second,
		PongTimeout:    10 * time.Second,
		InitialBackoff: 50 * time.Millisecond,
		MaxBackoff:     200 * time.Millisecond,
		OnConnected: func() {
			select {
			case connected1 <- struct{}{}:
			default:
			}
		},
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatalf("NewRunner: %v", err)
	}

	h.Start(runCtx1)
	watcherDone := make(chan error, 1)
	go func() {
		watcherDone <- watcher.Run(runCtx1)
	}()
	runner1Done := make(chan error, 1)
	go func() {
		runner1Done <- runner1.Run(runCtx1)
	}()

	select {
	case <-connected1:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for pipid runner1 to connect to real pipi-relay")
	}

	// 4. 启动模拟 iPhone E2EE 客户端连接真实 pipi-relay /v1/ws。
	var (
		wireMu     sync.Mutex
		wireFrames []string
	)
	mobileEpochStore := crypto.NewMemoryEpochStore()
	mobileSess, err := crypto.NewSession(crypto.SessionConfig{
		Role:    crypto.RoleClient,
		LocalID: deviceID,
		PeerID:  hostID,
		Keys:    iphoneKeys,
		Store:   mobileEpochStore,
	})
	if err != nil {
		t.Fatalf("mobile NewSession: %v", err)
	}
	if _, err = mobileSess.AdvanceSendEpoch(ctx); err != nil {
		t.Fatalf("mobile AdvanceSendEpoch: %v", err)
	}

	mobile := newSimMobileClient(t, ctx, relayURL, deviceToken, deviceID, hostID, mobileSess, &wireMu, &wireFrames)
	defer mobile.Close()

	// 5. host.hello -> host.status。
	mobile.Send(ctx, "msg_hello_1", protocol.TypeHostHello, nil, protocol.HostHelloPayload{
		DeviceID:   deviceID,
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	statusEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		return e.Type == protocol.TypeHostStatus
	})
	var statusPayload protocol.HostStatusPayload
	if err = statusEnv.DecodePayload(&statusPayload); err != nil {
		t.Fatalf("decode host.status: %v", err)
	}
	if statusPayload.HostID != hostID || !statusPayload.PlannotatorAvailable {
		t.Fatalf("unexpected host.status: %+v", statusPayload)
	}

	// 6. session.create -> ack + session.updated。
	mobile.Send(ctx, "msg_create_1", protocol.TypeSessionCreate, nil, protocol.SessionCreatePayload{
		Cwd:   workDir,
		Title: "M1-07 E2E Task",
		Mode:  "normal",
	})
	ackCreate := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeAck {
			return false
		}
		var ack protocol.AckPayload
		return e.DecodePayload(&ack) == nil && ack.ReplyTo == "msg_create_1"
	})
	if ackCreate.SessionID == nil || !strings.HasPrefix(*ackCreate.SessionID, "sess_") {
		t.Fatalf("expected created sessionId with sess_ prefix, got %v", ackCreate.SessionID)
	}
	sessionID := *ackCreate.SessionID

	// 7. session.prompt -> text_delta + 阻塞型 extension_ui_request -> session.ui_response -> turn_end。
	mobile.Send(ctx, "msg_prompt_1", protocol.TypeSessionPrompt, &sessionID, protocol.SessionPromptPayload{
		Text: secretPrompt,
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeSessionEvent {
			return false
		}
		var ev protocol.SessionEventPayload
		if e.DecodePayload(&ev) != nil || ev.Kind != "text_delta" {
			return false
		}
		return strings.Contains(string(ev.Data), secretAssistantReply)
	})
	uiReqEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		return e.Type == protocol.TypeSessionUIRequest && e.SessionID != nil && *e.SessionID == sessionID
	})
	var uiReq protocol.SessionUIRequestPayload
	if err = uiReqEnv.DecodePayload(&uiReq); err != nil {
		t.Fatalf("decode ui_request: %v", err)
	}
	if uiReq.RequestID != "ui_confirm_e2e" || uiReq.Kind != "confirm" || !strings.Contains(uiReq.Message, secretUIPrompt) {
		t.Fatalf("unexpected ui_request payload: %+v", uiReq)
	}

	mobile.Send(ctx, "msg_ui_resp_1", protocol.TypeSessionUIResponse, &sessionID, protocol.SessionUIResponsePayload{
		RequestID: uiReq.RequestID,
		Cancelled: false,
		Value:     true,
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeSessionEvent {
			return false
		}
		var ev protocol.SessionEventPayload
		return e.DecodePayload(&ev) == nil && ev.Kind == "turn_end"
	})

	// 8. 关联会话 Plannotator 审阅闭环（sessionId != nil, mode="plan" -> /api/deny & /api/approve）。
	linkedPort := extractPort(t, linkedSrv.URL)
	standalonePort := extractPort(t, standaloneSrv.URL)

	setDiscoverEntries([]plannotator.SessionEntry{
		{
			PID:     41001,
			Port:    linkedPort,
			URL:     linkedSrv.URL,
			Mode:    "plan",
			Label:   "关联计划审阅",
			Project: "pipi-demo",
			Target:  filepath.Join(workDir, "plan.md"),
		},
		{
			PID:     42002,
			Port:    standalonePort,
			URL:     standaloneSrv.URL,
			Mode:    "annotate",
			Label:   "外部独立跨 Agent 审阅",
			Project: "external-claude-project",
			Target:  "/tmp/external-claude-project/design.md",
		},
	})
	watcher.NotifyBusy()

	linkedReviewID := fmt.Sprintf("pn-41001-%d", linkedPort)
	standaloneReviewID := fmt.Sprintf("pn-42002-%d", standalonePort)

	// 等待两个 plannotator.opened（一个关联 sessionID，一个独立 sessionId == nil）。
	gotLinkedOpened := false
	gotStandaloneOpened := false
	for !gotLinkedOpened || !gotStandaloneOpened {
		ev := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
			return e.Type == protocol.TypePlannotatorOpened
		})
		var op protocol.PlannotatorOpenedPayload
		if err = ev.DecodePayload(&op); err != nil {
			t.Fatalf("decode plannotator.opened: %v", err)
		}
		switch op.ReviewID {
		case linkedReviewID:
			if op.SessionID == nil || *op.SessionID != sessionID {
				t.Fatalf("linked review expected sessionId=%q, got %v", sessionID, op.SessionID)
			}
			gotLinkedOpened = true
		case standaloneReviewID:
			if op.SessionID != nil {
				t.Fatalf("standalone review expected sessionId=nil, got %q", *op.SessionID)
			}
			gotStandaloneOpened = true
		}
	}

	// session.list 快照必须同时包含托管会话、关联审阅与独立审阅（sessionId == nil）。
	mobile.Send(ctx, "msg_list_1", protocol.TypeSessionList, nil, struct{}{})
	snapEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		return e.Type == protocol.TypeSessionSnapshot
	})
	var snap protocol.SessionSnapshotPayload
	if err = snapEnv.DecodePayload(&snap); err != nil {
		t.Fatalf("decode session.snapshot: %v", err)
	}
	if len(snap.Sessions) != 1 || len(snap.Reviews) != 2 {
		t.Fatalf("expected 1 session and 2 reviews in snapshot, got sessions=%d reviews=%d", len(snap.Sessions), len(snap.Reviews))
	}

	// 8a. 关联会话 review.fetch -> review.detail -> review.deny (/api/deny) -> review.approve (/api/approve)。
	mobile.Send(ctx, "msg_fetch_linked", protocol.TypeReviewFetch, nil, protocol.ReviewFetchPayload{
		ReviewID: linkedReviewID,
	})
	linkedDetailEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeReviewDetail {
			return false
		}
		var d protocol.ReviewDetailPayload
		return e.DecodePayload(&d) == nil && d.ReplyTo == "msg_fetch_linked"
	})
	var linkedDetail protocol.ReviewDetailPayload
	if err = linkedDetailEnv.DecodePayload(&linkedDetail); err != nil {
		t.Fatalf("decode linked review.detail: %v", err)
	}
	if !strings.Contains(linkedDetail.Markdown, secretLinkedPlan) || linkedDetail.Mode != "plan" {
		t.Fatalf("unexpected linked review.detail: %+v", linkedDetail)
	}

	mobile.Send(ctx, "msg_deny_linked", protocol.TypeReviewDeny, nil, protocol.ReviewDenyPayload{
		ReviewID: linkedReviewID,
		Summary:  "请补充测试",
		Comments: []protocol.ReviewComment{
			{BlockID: "b_01", Quote: "Linked Plan", Comment: secretCommentText},
		},
		Answers: []protocol.ReviewAnswer{
			{Question: "是否保留兼容层？", Selected: []string{"是"}},
		},
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeAck {
			return false
		}
		var ack protocol.AckPayload
		return e.DecodePayload(&ack) == nil && ack.ReplyTo == "msg_deny_linked"
	})
	if linkedPlanHits.getDenyCount() != 1 || linkedPlanHits.getFeedbackCount() != 0 {
		t.Fatalf("expected linked plan mode to hit /api/deny=1 /api/feedback=0, got deny=%d feedback=%d",
			linkedPlanHits.getDenyCount(), linkedPlanHits.getFeedbackCount())
	}

	approveNote := secretApproveNote
	mobile.Send(ctx, "msg_approve_linked", protocol.TypeReviewApprove, nil, protocol.ReviewApprovePayload{
		ReviewID: linkedReviewID,
		Note:     &approveNote,
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeAck {
			return false
		}
		var ack protocol.AckPayload
		return e.DecodePayload(&ack) == nil && ack.ReplyTo == "msg_approve_linked"
	})
	if linkedPlanHits.getApproveCount() != 1 {
		t.Fatalf("expected linked /api/approve=1, got %d", linkedPlanHits.getApproveCount())
	}

	// 9. 独立跨 Agent 审阅（sessionId == nil, mode="annotate" -> /api/feedback & /api/approve）。
	mobile.Send(ctx, "msg_fetch_standalone", protocol.TypeReviewFetch, nil, protocol.ReviewFetchPayload{
		ReviewID: standaloneReviewID,
	})
	standaloneDetailEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeReviewDetail {
			return false
		}
		var d protocol.ReviewDetailPayload
		return e.DecodePayload(&d) == nil && d.ReplyTo == "msg_fetch_standalone"
	})
	var standaloneDetail protocol.ReviewDetailPayload
	if err = standaloneDetailEnv.DecodePayload(&standaloneDetail); err != nil {
		t.Fatalf("decode standalone review.detail: %v", err)
	}
	if !strings.Contains(standaloneDetail.Markdown, secretStandalonePlan) || standaloneDetail.Mode != "annotate" {
		t.Fatalf("unexpected standalone review.detail: %+v", standaloneDetail)
	}

	mobile.Send(ctx, "msg_deny_standalone", protocol.TypeReviewDeny, nil, protocol.ReviewDenyPayload{
		ReviewID: standaloneReviewID,
		Summary:  "独立审阅批注退回",
		Comments: []protocol.ReviewComment{
			{BlockID: "b_02", Quote: "External", Comment: secretCommentText},
		},
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeAck {
			return false
		}
		var ack protocol.AckPayload
		return e.DecodePayload(&ack) == nil && ack.ReplyTo == "msg_deny_standalone"
	})
	if standalonePlanHits.getFeedbackCount() != 1 || standalonePlanHits.getDenyCount() != 0 {
		t.Fatalf("expected standalone annotate mode to hit /api/feedback=1 /api/deny=0, got feedback=%d deny=%d",
			standalonePlanHits.getFeedbackCount(), standalonePlanHits.getDenyCount())
	}

	mobile.Send(ctx, "msg_approve_standalone", protocol.TypeReviewApprove, nil, protocol.ReviewApprovePayload{
		ReviewID: standaloneReviewID,
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeAck {
			return false
		}
		var ack protocol.AckPayload
		return e.DecodePayload(&ack) == nil && ack.ReplyTo == "msg_approve_standalone"
	})
	if standalonePlanHits.getApproveCount() != 1 {
		t.Fatalf("expected standalone /api/approve=1, got %d", standalonePlanHits.getApproveCount())
	}

	// 清空发现列表，验证关联与独立两个 plannotator.closed 广播。
	setDiscoverEntries(nil)
	gotLinkedClosed := false
	gotStandaloneClosed := false
	for !gotLinkedClosed || !gotStandaloneClosed {
		ev := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
			return e.Type == protocol.TypePlannotatorClosed
		})
		var cl protocol.PlannotatorClosedPayload
		if err = ev.DecodePayload(&cl); err != nil {
			t.Fatalf("decode plannotator.closed: %v", err)
		}
		if cl.ReviewID == linkedReviewID {
			gotLinkedClosed = true
		}
		if cl.ReviewID == standaloneReviewID {
			if cl.SessionID != nil {
				t.Fatalf("standalone closed expected sessionId=nil, got %q", *cl.SessionID)
			}
			gotStandaloneClosed = true
		}
	}

	// Cold-start only the mobile client. Keep pipid and its relay connection alive.
	mobile.Close()
	persistedSend, persistedRecv := mobileEpochStore.Epochs(hostID)
	if persistedSend == 0 || persistedRecv == 0 {
		t.Fatalf("expected persisted mobile epochs, got send=%d recv=%d", persistedSend, persistedRecv)
	}
	mobileSess, err = crypto.NewSession(crypto.SessionConfig{
		Role:               crypto.RoleClient,
		LocalID:            deviceID,
		PeerID:             hostID,
		Keys:               iphoneKeys,
		PersistedSendEpoch: persistedSend,
		PersistedRecvEpoch: persistedRecv,
		Store:              mobileEpochStore,
	})
	if err != nil {
		t.Fatalf("recreate mobile session: %v", err)
	}
	if _, err = mobileSess.AdvanceSendEpoch(ctx); err != nil {
		t.Fatalf("advance mobile epoch after cold start: %v", err)
	}
	mobile = newSimMobileClient(t, ctx, relayURL, deviceToken, deviceID, hostID, mobileSess, &wireMu, &wireFrames)
	defer mobile.Close()
	mobile.Send(ctx, "msg_hello_mobile_restart", protocol.TypeHostHello, nil, protocol.HostHelloPayload{
		DeviceID:   deviceID,
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		return e.Type == protocol.TypeHostStatus
	})
	_, hostEpochBeforeRestart := mobileEpochStore.Epochs(hostID)
	device, lookupErr := st.GetPairedDevice(ctx, deviceID)
	if lookupErr != nil {
		t.Fatalf("read durable host epoch after mobile cold start: %v", lookupErr)
	}
	if hostEpochBeforeRestart <= persistedRecv || device.SendEpoch != hostEpochBeforeRestart {
		t.Fatalf("expected fresh persisted host epoch, previous=%d current=%d durable=%d", persistedRecv, hostEpochBeforeRestart, device.SendEpoch)
	}
	if hostEpochBeforeRestart < 1 {
		t.Fatalf("expected host epoch >= 1 before restart, got %d", hostEpochBeforeRestart)
	}

	// 10. 模拟宿主机进程重启：以同一 SQLite 数据库重启 Runner，验证持久化 epoch 递增与跨重启防重放。
	cancelRun1()
	if runErr := <-runner1Done; runErr != nil && !errors.Is(runErr, context.Canceled) {
		t.Fatalf("runner1 exited unexpectedly: %v", runErr)
	}
	watcher.Close()
	if watchErr := <-watcherDone; watchErr != nil && !errors.Is(watchErr, context.Canceled) {
		t.Fatalf("watcher exited unexpectedly: %v", watchErr)
	}
	if err = h.Close(context.Background()); err != nil {
		t.Fatalf("hub1 Close: %v", err)
	}

	h2 := New(Options{
		HostID:       hostID,
		HostName:     hostName,
		AllowedRoots: []string{filepath.Join(daemonDir, "workspace")},
		Store:        st,
	})
	runCtx2, cancelRun2 := context.WithCancel(ctx)
	connected2 := make(chan struct{}, 1)
	runner2, err := NewRunner(RunnerOptions{
		HostID:         hostID,
		HostToken:      hostToken,
		Hub:            h2,
		Store:          st,
		Dialer:         relayClient,
		PingInterval:   5 * time.Second,
		PongTimeout:    10 * time.Second,
		InitialBackoff: 50 * time.Millisecond,
		MaxBackoff:     200 * time.Millisecond,
		OnConnected: func() {
			select {
			case connected2 <- struct{}{}:
			default:
			}
		},
	})
	if err != nil {
		t.Fatalf("NewRunner2: %v", err)
	}
	runner2Done := make(chan error, 1)
	go func() {
		runner2Done <- runner2.Run(runCtx2)
	}()
	select {
	case <-connected2:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for restarted runner2 to connect")
	}

	// 10a. 模拟移动端尚未自增 send_epoch（仍停留在旧代际）发帧 -> 宿主机重启后必须拒绝并返回 REPLAY_DETECTED，
	//      且宿主机返回该帧时使用的 send_epoch 必须严格大于重启前！
	mobile.Send(ctx, "msg_stale_epoch", protocol.TypeHostHello, nil, protocol.HostHelloPayload{
		DeviceID:   deviceID,
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	replayErrEnv := mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		if e.Type != protocol.TypeError {
			return false
		}
		var errP protocol.ErrorPayload
		return e.DecodePayload(&errP) == nil && errP.Code == protocol.ErrReplayDetected
	})
	if replayErrEnv.Type != protocol.TypeError {
		t.Fatalf("expected REPLAY_DETECTED error envelope, got %+v", replayErrEnv)
	}
	if got := mobileSess.Snapshot().LastRecvEpoch; got <= hostEpochBeforeRestart {
		t.Fatalf("expected host send_epoch to advance after restart (> %d), got %d", hostEpochBeforeRestart, got)
	}

	// 10b. 模拟移动端按 PROTOCOL.md §7 推进 send_epoch += 1 后重新发送 host.hello -> 恢复正常通信。
	if _, err = mobileSess.AdvanceSendEpoch(ctx); err != nil {
		t.Fatalf("mobile AdvanceSendEpoch after replay: %v", err)
	}
	mobile.Send(ctx, "msg_fresh_epoch", protocol.TypeHostHello, nil, protocol.HostHelloPayload{
		DeviceID:   deviceID,
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	_ = mobile.WaitFor(5*time.Second, func(e protocol.InnerEnvelope) bool {
		return e.Type == protocol.TypeHostStatus
	})

	cancelRun2()
	if runErr := <-runner2Done; runErr != nil && !errors.Is(runErr, context.Canceled) {
		t.Fatalf("runner2 exited unexpectedly: %v", runErr)
	}
	if err = h2.Close(context.Background()); err != nil {
		t.Fatalf("hub2 Close: %v", err)
	}

	// 11. 三层零明文铁证核查：传输线密文帧 + pipi-relay 进程日志 + relay.db 磁盘字节。
	sensitiveMarkers := []string{
		secretPrompt,
		secretAssistantReply,
		secretUIPrompt,
		secretLinkedPlan,
		secretStandalonePlan,
		secretCommentText,
		secretApproveNote,
		pairCode,
		hostToken,
		deviceToken,
	}

	wireMu.Lock()
	allWire := strings.Join(wireFrames, "\n")
	wireCount := len(wireFrames)
	wireMu.Unlock()
	if wireCount < 10 {
		t.Fatalf("expected >= 10 captured wire frames, got %d", wireCount)
	}
	for _, secret := range sensitiveMarkers {
		if strings.Contains(allWire, secret) {
			t.Fatalf("ZERO-KNOWLEDGE VIOLATION: plaintext marker %q leaked on relay websocket wire", secret)
		}
	}

	logsText := relayLogs.String()
	for _, secret := range sensitiveMarkers {
		if strings.Contains(logsText, secret) {
			t.Fatalf("ZERO-KNOWLEDGE VIOLATION: sensitive marker %q leaked in pipi-relay logs", secret)
		}
	}

	// 停止 pipi-relay 进程使 SQLite WAL 刷盘后核查 relay.db 及潜在 WAL 文件零明文。
	stopRelay()
	for _, suffix := range []string{"", "-wal", "-shm"} {
		dbBytes, readErr := os.ReadFile(relayDBPath + suffix)
		if readErr != nil {
			if os.IsNotExist(readErr) {
				continue
			}
			t.Fatalf("read relay db file %s: %v", relayDBPath+suffix, readErr)
		}
		for _, secret := range sensitiveMarkers {
			if bytes.Contains(dbBytes, []byte(secret)) {
				t.Fatalf("ZERO-KNOWLEDGE VIOLATION: sensitive marker %q persisted in %s", secret, relayDBPath+suffix)
			}
		}
	}
}

var (
	buildRelayOnce sync.Once
	builtRelayBin  string
	buildRelayErr  error
)

func buildRealRelayBinary(t *testing.T) string {
	t.Helper()
	buildRelayOnce.Do(func() {
		relayModuleDir, err := filepath.Abs(filepath.Join("..", "..", "..", "relay"))
		if err != nil {
			buildRelayErr = fmt.Errorf("resolve relay module dir: %w", err)
			return
		}
		tmpDir, err := os.MkdirTemp("", "pipi-relay-e2e-bin-*")
		if err != nil {
			buildRelayErr = fmt.Errorf("create temp bin dir: %w", err)
			return
		}
		binPath := filepath.Join(tmpDir, "pipi-relay")
		// #nosec G204 -- 测试内编译本仓库固定模块 ./cmd/pipi-relay
		cmd := exec.Command("go", "build", "-o", binPath, "./cmd/pipi-relay")
		cmd.Dir = relayModuleDir
		cmd.Env = append(os.Environ(), "CGO_ENABLED=0")
		if out, err := cmd.CombinedOutput(); err != nil {
			buildRelayErr = fmt.Errorf("build pipi-relay failed: %w\n%s", err, string(out))
			return
		}
		builtRelayBin = binPath
	})
	if buildRelayErr != nil {
		t.Fatalf("%v", buildRelayErr)
	}
	return builtRelayBin
}

func startRealPipiRelayProcess(t *testing.T, ctx context.Context) (string, string, *syncBuffer, func()) {
	t.Helper()
	binPath := buildRealRelayBinary(t)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("allocate free port for pipi-relay: %v", err)
	}
	addr := ln.Addr().String()
	if closeErr := ln.Close(); closeErr != nil {
		t.Fatalf("release temp listener: %v", closeErr)
	}

	relayDir := t.TempDir()
	dataDir := filepath.Join(relayDir, "data")
	cfgPath := filepath.Join(relayDir, "relay.toml")
	relayURL := "http://" + addr
	cfgContent := fmt.Sprintf(`[server]
listen = %q
public_url = %q
data_dir = %q

[limits]
pair_ttl_seconds = 300
pair_max_attempts = 3
max_frame_bytes = 4194304

[apns]
enabled = false
bundle_id = "com.wyq.pipi"
`, addr, relayURL, dataDir)
	if err := os.WriteFile(cfgPath, []byte(cfgContent), 0o600); err != nil {
		t.Fatalf("write relay config: %v", err)
	}

	logs := &syncBuffer{}
	procCtx, procCancel := context.WithCancel(ctx)
	// #nosec G204 -- binPath 为本测试刚刚编译的仓库内 pipi-relay 二进制
	cmd := exec.CommandContext(procCtx, binPath, "--config", cfgPath)
	cmd.Stdout = logs
	cmd.Stderr = logs
	if err := cmd.Start(); err != nil {
		procCancel()
		t.Fatalf("start pipi-relay process: %v", err)
	}

	var stopOnce sync.Once
	stop := func() {
		stopOnce.Do(func() {
			procCancel()
			if waitErr := cmd.Wait(); waitErr != nil && procCtx.Err() == nil {
				t.Logf("pipi-relay exited with error: %v", waitErr)
			}
		})
	}

	// 等待真实 pipi-relay /healthz 就绪。
	httpClient := &http.Client{Timeout: 500 * time.Millisecond}
	deadline := time.Now().Add(5 * time.Second)
	ready := false
	for time.Now().Before(deadline) {
		resp, reqErr := httpClient.Get(relayURL + "/healthz")
		if reqErr == nil {
			if closeErr := resp.Body.Close(); closeErr != nil {
				t.Logf("close healthz body: %v", closeErr)
			}
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(30 * time.Millisecond)
	}
	if !ready {
		stop()
		t.Fatalf("pipi-relay did not become healthy in time; logs:\n%s", logs.String())
	}

	return relayURL, filepath.Join(dataDir, "relay.db"), logs, stop
}

func writeFakePiScript(t *testing.T, dir, assistantReply, uiPrompt string) string {
	t.Helper()
	scriptPath := filepath.Join(dir, "fake-pi-e2e.sh")
	script := fmt.Sprintf(`#!/bin/sh
echo '{"type":"extension_ui_request","id":"nb_status","method":"setStatus","statusKey":"lsp"}'
while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      echo '{"id":"req_state","type":"response","command":"get_state","success":true,"data":{"model":{"id":"claude-sonnet-4-5","contextWindow":200000},"thinkingLevel":"high","isStreaming":false}}'
      ;;
    *'"type":"prompt"'*)
      echo '{"type":"turn_start"}'
      echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":%q}}'
      echo '{"type":"extension_ui_request","id":"ui_confirm_e2e","method":"confirm","title":"确认执行","message":%q}'
      ;;
    *'"type":"extension_ui_response"'*)
      echo '{"type":"turn_end","stopReason":"end_turn"}'
      ;;
  esac
done
`, assistantReply, uiPrompt)
	if err := os.WriteFile(scriptPath, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake pi script: %v", err)
	}
	return scriptPath
}

type plannotatorMockState struct {
	mu            sync.Mutex
	mode          string
	serverSession string
	planRevision  int
	planMarkdown  string
	filePath      string
	denyCount     int
	feedbackCount int
	approveCount  int
}

func (s *plannotatorMockState) getDenyCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.denyCount
}

func (s *plannotatorMockState) getFeedbackCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.feedbackCount
}

func (s *plannotatorMockState) getApproveCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.approveCount
}

func newMockPlannotatorHTTPServer(t *testing.T, st *plannotatorMockState) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/plan", func(w http.ResponseWriter, _ *http.Request) {
		st.mu.Lock()
		resp := map[string]any{
			"mode":          st.mode,
			"plan":          st.planMarkdown,
			"filePath":      st.filePath,
			"serverSession": st.serverSession,
			"planRevision":  st.planRevision,
		}
		st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if encErr := json.NewEncoder(w).Encode(resp); encErr != nil {
			t.Errorf("encode /api/plan: %v", encErr)
		}
	})
	mux.HandleFunc("POST /api/deny", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		st.mu.Lock()
		st.denyCount++
		st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if encErr := json.NewEncoder(w).Encode(map[string]any{"ok": true}); encErr != nil {
			t.Errorf("encode /api/deny: %v", encErr)
		}
	})
	mux.HandleFunc("POST /api/feedback", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		st.mu.Lock()
		st.feedbackCount++
		st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if encErr := json.NewEncoder(w).Encode(map[string]any{"ok": true}); encErr != nil {
			t.Errorf("encode /api/feedback: %v", encErr)
		}
	})
	mux.HandleFunc("POST /api/approve", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		st.mu.Lock()
		st.approveCount++
		st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if encErr := json.NewEncoder(w).Encode(map[string]any{"ok": true}); encErr != nil {
			t.Errorf("encode /api/approve: %v", encErr)
		}
	})
	return httptest.NewServer(mux)
}

func extractPort(t *testing.T, rawURL string) int {
	t.Helper()
	trimmed := strings.TrimPrefix(strings.TrimPrefix(rawURL, "http://"), "https://")
	_, portStr, err := net.SplitHostPort(trimmed)
	if err != nil {
		t.Fatalf("split host port %q: %v", rawURL, err)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		t.Fatalf("parse port %q: %v", portStr, err)
	}
	return port
}

func TestRunnerControlFramesAndRevokedDeviceEviction(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	h := New(Options{HostID: "host-ctrl", HostName: "HostCtrl", Store: st})
	h.SetDeviceOnline("dev-1", true)

	// 仅测试控制帧处理逻辑（无需真正拨号）。
	rc, err := transport.NewRelayClient("http://127.0.0.1:18443", nil)
	if err != nil {
		t.Fatalf("NewRelayClient: %v", err)
	}
	runner, err := NewRunner(RunnerOptions{
		HostID:    "host-ctrl",
		HostToken: "tok_test",
		Hub:       h,
		Store:     st,
		Dialer:    rc,
	})
	if err != nil {
		t.Fatalf("NewRunner: %v", err)
	}

	// 收到 DEVICE_OFFLINE 控制帧后，应立即在 Hub 中标记设备离线。
	rawOffline, marshalErr := json.Marshal(relayControlErrorFrame{
		V:        1,
		Kind:     "control",
		Type:     "error",
		Code:     "DEVICE_OFFLINE",
		HostID:   "host-ctrl",
		DeviceID: "dev-1",
		Message:  "offline",
	})
	if marshalErr != nil {
		t.Fatalf("marshal control frame: %v", marshalErr)
	}
	runner.handleRawFrame(ctx, nil, rawOffline)
	if h.HasOnlineDevice() {
		t.Fatal("expected dev-1 to be marked offline after DEVICE_OFFLINE control frame")
	}

	// 收到已吊销设备的入站帧必须被静默拒绝且不标记在线。
	hostKP, kpErr := crypto.GenerateKeyPair()
	if kpErr != nil {
		t.Fatalf("generate host kp: %v", kpErr)
	}
	devKP, devKpErr := crypto.GenerateKeyPair()
	if devKpErr != nil {
		t.Fatalf("generate dev kp: %v", devKpErr)
	}
	pairCode, codeErr := crypto.GeneratePairCode()
	if codeErr != nil {
		t.Fatalf("generate pairCode: %v", codeErr)
	}
	keys, deriveErr := crypto.DeriveSessionKeys(hostKP.PrivateKey(), devKP.PublicKey(), pairCode)
	if deriveErr != nil {
		t.Fatalf("derive keys: %v", deriveErr)
	}
	if upsertErr := st.UpsertPairedDevice(ctx, "dev-revoked", "OldPhone", "com.wyq.pipi", devKP.PublicKeyBase64URL(), keys, time.Now().UnixMilli()); upsertErr != nil {
		t.Fatalf("UpsertPairedDevice: %v", upsertErr)
	}
	if _, revErr := st.RevokePairedDevice(ctx, "dev-revoked", time.Now().UnixMilli()); revErr != nil {
		t.Fatalf("RevokePairedDevice: %v", revErr)
	}
	devSess, err := crypto.NewSession(crypto.SessionConfig{
		Role:    crypto.RoleClient,
		LocalID: "dev-revoked",
		PeerID:  "host-ctrl",
		Keys:    keys,
	})
	if err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, advErr := devSess.AdvanceSendEpoch(ctx); advErr != nil {
		t.Fatalf("AdvanceSendEpoch: %v", advErr)
	}
	inner, innerErr := protocol.NewInnerEnvelope("msg_rev", protocol.TypeHostHello, nil, time.Now().UnixMilli(), protocol.HostHelloPayload{
		DeviceID:   "dev-revoked",
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	if innerErr != nil {
		t.Fatalf("NewInnerEnvelope: %v", innerErr)
	}
	outer, err := devSess.SealInner(inner)
	if err != nil {
		t.Fatalf("SealInner: %v", err)
	}
	rawOuter, rawErr := json.Marshal(outer)
	if rawErr != nil {
		t.Fatalf("marshal outer: %v", rawErr)
	}
	runner.handleRawFrame(ctx, nil, rawOuter)
	if h.HasOnlineDevice() {
		t.Fatal("revoked device frame must be rejected and not mark device online")
	}

	// 确认取消上下文时 Runner.Run 优雅退出返回 context.Canceled。
	cctx, ccancel := context.WithCancel(context.Background())
	ccancel()
	if err := runner.Run(cctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled from Run, got %v", err)
	}
}
