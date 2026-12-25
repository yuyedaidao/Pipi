package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/relay/internal/hub"
	"github.com/yuyedaidao/Pipi/relay/internal/pair"
	"github.com/yuyedaidao/Pipi/relay/internal/push"
)

func TestRunVersionFlag(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"--version"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("expected exit code 0, got %d (stderr=%q)", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), "pipi-relay ") {
		t.Fatalf("unexpected version output: %q", stdout.String())
	}
}

func TestRunVersionSubcommand(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"version"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("expected exit code 0, got %d (stderr=%q)", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), Version) {
		t.Fatalf("expected version %q in output %q", Version, stdout.String())
	}
}

func TestRunInvalidFlag(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"--unknown-flag"}, &stdout, &stderr)
	if code != 2 {
		t.Fatalf("expected exit code 2 for invalid flag, got %d", code)
	}
}

func TestParseConfigValidAndStrictValidation(t *testing.T) {
	const sample = `
[server]
listen = "127.0.0.1:18443"
public_url = "https://relay.pipi.example.com"
data_dir = "/var/lib/pipi-relay"

[limits]
pair_ttl_seconds = 300
pair_max_attempts = 3
max_frame_bytes = 4194304

[apns]
enabled = true
bundle_id = "com.wyq.pipi"
team_id = "1234567890"
key_id = "ABC123DEFG"
key_path = "/etc/pipi-relay/keys/apns.p8"
`
	cfg, err := ParseConfig([]byte(sample))
	if err != nil {
		t.Fatalf("parse valid config: %v", err)
	}
	if cfg.Server.Listen != "127.0.0.1:18443" || cfg.Limits.MaxFrameBytes != 4194304 || !cfg.APNs.Enabled {
		t.Fatalf("unexpected parsed config: %+v", cfg)
	}

	// 未知字段必须被拒绝。
	if _, err := ParseConfig([]byte("[server]\nunknown_key = 1\n")); err == nil {
		t.Fatal("expected error for unknown config field")
	}

	// apns.enabled=true 但缺少 key_path 必须被拒绝。
	if _, err := ParseConfig([]byte("[apns]\nenabled = true\nbundle_id = \"com.wyq.pipi\"\n")); err == nil {
		t.Fatal("expected error for incomplete apns config")
	}
}

func TestRunWithContextGracefulShutdown(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	var stdout, stderr bytes.Buffer
	done := make(chan int, 1)
	go func() {
		done <- runWithContext(ctx, []string{
			"--listen", "127.0.0.1:0",
			"--data-dir", t.TempDir(),
		}, &stdout, &stderr)
	}()

	// 等待服务启动后取消上下文触发优雅退出。
	time.Sleep(100 * time.Millisecond)
	cancel()

	select {
	case code := <-done:
		if code != 0 {
			t.Fatalf("expected clean exit code 0, got %d (stderr=%s)", code, stderr.String())
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for graceful shutdown")
	}
}

type stubSender struct {
	mu    sync.Mutex
	calls int
}

func (s *stubSender) Send(_ context.Context, _, _, _ string, _ push.APNsPayload) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls++
	return nil
}

type safeLogBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *safeLogBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *safeLogBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestRelayEndToEndPairRoutePushAndRevoke(t *testing.T) {
	cfg := DefaultConfig()
	cfg.Server.DataDir = t.TempDir()
	sender := &stubSender{}
	logBuf := &safeLogBuffer{}

	srv, err := NewRelayServer(cfg, ServerOptions{
		DBPath:          ":memory:",
		Logger:          slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug})),
		PushSender:      sender,
		PairPollTimeout: 2 * time.Second,
		ClaimTimeout:    2 * time.Second,
		PingInterval:    200 * time.Millisecond,
		PongTimeout:     time.Second,
	})
	if err != nil {
		t.Fatalf("new relay server: %v", err)
	}
	defer func() {
		if closeErr := srv.Close(); closeErr != nil {
			t.Errorf("close relay server: %v", closeErr)
		}
	}()

	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	closeBody := func(resp *http.Response) {
		if closeErr := resp.Body.Close(); closeErr != nil {
			t.Errorf("close body: %v", closeErr)
		}
	}

	// 1. /healthz 健康检查。
	hzResp, err := http.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatalf("get healthz: %v", err)
	}
	var hz map[string]any
	if decErr := json.NewDecoder(hzResp.Body).Decode(&hz); decErr != nil {
		t.Fatalf("decode healthz: %v", decErr)
	}
	closeBody(hzResp)
	if hzResp.StatusCode != http.StatusOK || hz["ok"] != true {
		t.Fatalf("unexpected healthz: %d %+v", hzResp.StatusCode, hz)
	}

	// 2. 完成配对（create -> poll + claim -> confirm）。
	pairSum := sha256.Sum256([]byte("e2e-pair-secret"))
	pairHash := hex.EncodeToString(pairSum[:])

	postJSON := func(path, bearer string, payload any) *http.Response {
		raw, marshalErr := json.Marshal(payload)
		if marshalErr != nil {
			t.Fatalf("marshal %s: %v", path, marshalErr)
		}
		req, reqBuildErr := http.NewRequest(http.MethodPost, ts.URL+path, bytes.NewReader(raw))
		if reqBuildErr != nil {
			t.Fatalf("new request %s: %v", path, reqBuildErr)
		}
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		resp, reqErr := http.DefaultClient.Do(req)
		if reqErr != nil {
			t.Fatalf("post %s: %v", path, reqErr)
		}
		return resp
	}

	createResp := postJSON("/v1/pair/create", "", pair.CreateRequest{
		HostID:       "host-e2e",
		HostName:     "MacBook-Pro",
		OS:           "darwin",
		HostPubKey:   "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
		PairCodeHash: pairHash,
	})
	var created pair.CreateResponse
	if decErr := json.NewDecoder(createResp.Body).Decode(&created); decErr != nil {
		t.Fatalf("decode create resp: %v", decErr)
	}
	closeBody(createResp)

	claimDone := make(chan pair.ClaimResponse, 1)
	go func() {
		r := postJSON("/v1/pair/claim", "", pair.ClaimRequest{
			HostID:       "host-e2e",
			PairCodeHash: pairHash,
			DeviceID:     "ios-e2e",
			DeviceName:   "iPhone",
			BundleID:     "com.wyq.pipi",
			DevicePubKey: "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08",
			Proof:        "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
		})
		var cr pair.ClaimResponse
		if decErr := json.NewDecoder(r.Body).Decode(&cr); decErr != nil {
			t.Errorf("decode claim resp: %v", decErr)
		}
		closeBody(r)
		claimDone <- cr
	}()

	pollReq, err := http.NewRequest(http.MethodGet, ts.URL+"/v1/pair/poll?slotId="+created.SlotID, nil)
	if err != nil {
		t.Fatalf("new poll req: %v", err)
	}
	pollReq.Header.Set("Authorization", "Bearer "+created.RelayHostToken)
	pr, err := http.DefaultClient.Do(pollReq)
	if err != nil {
		t.Fatalf("poll: %v", err)
	}
	closeBody(pr)

	confirmResp := postJSON("/v1/pair/confirm", created.RelayHostToken, pair.ConfirmRequest{
		SlotID:   created.SlotID,
		DeviceID: "ios-e2e",
		Approved: true,
	})
	closeBody(confirmResp)

	claimed := <-claimDone
	if claimed.RelayDeviceToken == "" {
		t.Fatal("expected non-empty relayDeviceToken")
	}

	// 3. 建立设备与宿主机 WS 并完成 E2EE 密文盲转。
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/v1/ws"
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	hostWS, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + created.RelayHostToken}},
	})
	if err != nil {
		t.Fatalf("dial host ws: %v", err)
	}
	defer func() {
		if closeErr := hostWS.CloseNow(); closeErr != nil {
			return
		}
	}()

	devWS, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + claimed.RelayDeviceToken}},
	})
	if err != nil {
		t.Fatalf("dial dev ws: %v", err)
	}
	defer func() {
		if closeErr := devWS.CloseNow(); closeErr != nil {
			return
		}
	}()

	e2eeFrame := `{"v":1,"kind":"e2ee","from":"ios-e2e","to":"host-e2e","epoch":1,"counter":1,"ciphertext":"E2E_OPAQUE_CIPHERTEXT_XYZ"}`
	if err = devWS.Write(ctx, websocket.MessageText, []byte(e2eeFrame)); err != nil {
		t.Fatalf("dev write: %v", err)
	}
	_, gotFrame, err := hostWS.Read(ctx)
	if err != nil || string(gotFrame) != e2eeFrame {
		t.Fatalf("expected blind-forwarded frame, got %q err=%v", string(gotFrame), err)
	}

	// 4. 注册 APNs 并触发脱敏推送。
	apnsTok := "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
	regResp := postJSON("/v1/push/register", claimed.RelayDeviceToken, push.RegisterRequest{
		DeviceID:    "ios-e2e",
		DeviceToken: apnsTok,
		BundleID:    "com.wyq.pipi",
		APNsEnv:     "sandbox",
	})
	closeBody(regResp)
	if regResp.StatusCode != http.StatusOK {
		t.Fatalf("push register failed: %d", regResp.StatusCode)
	}

	sessID := "sess_e2e"
	revID := "pn-e2e"
	notifyResp := postJSON("/v1/push/notify", created.RelayHostToken, push.NotifyRequest{
		HostID:          "host-e2e",
		TargetDeviceIDs: []string{"ios-e2e"},
		Event:           push.EventPlannotatorOpened,
		HostName:        "MacBook-Pro",
		ProjectName:     "Pipi",
		SessionID:       &sessID,
		ReviewID:        &revID,
	})
	closeBody(notifyResp)
	if notifyResp.StatusCode != http.StatusOK || sender.calls != 1 {
		t.Fatalf("expected push notify 200 and 1 APNs call, got status=%d calls=%d", notifyResp.StatusCode, sender.calls)
	}

	// 5. 吊销设备：在线 WS 先收到 UNAUTHORIZED 控制帧再立即断开，同时宿主机收到通知，后续鉴权与推送注册均失败。
	revokeResp := postJSON("/v1/devices/revoke", created.RelayHostToken, map[string]string{"deviceId": "ios-e2e"})
	closeBody(revokeResp)
	if revokeResp.StatusCode != http.StatusOK {
		t.Fatalf("revoke failed: %d", revokeResp.StatusCode)
	}
	_, devRevokeRaw, devReadErr := devWS.Read(ctx)
	if devReadErr != nil {
		t.Fatalf("expected UNAUTHORIZED control frame before close, got %v", devReadErr)
	}
	var devRevokeCtrl hub.ControlErrorFrame
	if unmarshalErr := json.Unmarshal(devRevokeRaw, &devRevokeCtrl); unmarshalErr != nil {
		t.Fatalf("unmarshal dev revoke ctrl: %v", unmarshalErr)
	}
	if devRevokeCtrl.Code != "UNAUTHORIZED" || devRevokeCtrl.DeviceID != "ios-e2e" {
		t.Fatalf("unexpected dev revoke control frame: %+v", devRevokeCtrl)
	}
	if _, _, opErr := devWS.Read(ctx); opErr == nil {
		t.Fatal("expected revoked device WS to disconnect after UNAUTHORIZED frame")
	}

	// 在线宿主机也应立即收到设备吊销的 UNAUTHORIZED 通知。
	_, hostNotifyRaw, hostNotifyErr := hostWS.Read(ctx)
	if hostNotifyErr != nil {
		t.Fatalf("host read revoke notification: %v", hostNotifyErr)
	}
	var hostNotifyCtrl hub.ControlErrorFrame
	if unmarshalErr := json.Unmarshal(hostNotifyRaw, &hostNotifyCtrl); unmarshalErr != nil {
		t.Fatalf("unmarshal host revoke notification: %v", unmarshalErr)
	}
	if hostNotifyCtrl.Code != "UNAUTHORIZED" || hostNotifyCtrl.DeviceID != "ios-e2e" {
		t.Fatalf("unexpected host revoke notification: %+v", hostNotifyCtrl)
	}

	// 二次吊销保持幂等（HTTP 200, revoked=false）。
	revokeAgainResp := postJSON("/v1/devices/revoke", created.RelayHostToken, map[string]string{"deviceId": "ios-e2e"})
	var revokeAgainBody struct {
		OK      bool `json:"ok"`
		Revoked bool `json:"revoked"`
	}
	if err = json.NewDecoder(revokeAgainResp.Body).Decode(&revokeAgainBody); err != nil {
		t.Fatalf("decode idempotent revoke: %v", err)
	}
	closeBody(revokeAgainResp)
	if revokeAgainResp.StatusCode != http.StatusOK || !revokeAgainBody.OK || revokeAgainBody.Revoked {
		t.Fatalf("expected idempotent revoke ok=true revoked=false, got status=%d body=%+v", revokeAgainResp.StatusCode, revokeAgainBody)
	}

	// 已吊销设备再次注册 APNs 必须返回 401 UNAUTHORIZED。
	reRegResp := postJSON("/v1/push/register", claimed.RelayDeviceToken, map[string]string{
		"deviceToken": apnsTok,
		"bundleId":    "com.wyq.pipi",
		"apnsEnv":     "sandbox",
	})
	closeBody(reRegResp)
	if reRegResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for revoked device push register, got %d", reRegResp.StatusCode)
	}

	// 宿主机向已吊销设备发帧会收到 UNAUTHORIZED 控制错误。
	h2cFrame := `{"v":1,"kind":"e2ee","from":"host-e2e","to":"ios-e2e","epoch":1,"counter":2,"ciphertext":"YWJjZA"}`
	if err = hostWS.Write(ctx, websocket.MessageText, []byte(h2cFrame)); err != nil {
		t.Fatalf("host write to revoked dev: %v", err)
	}
	_, ctrlRaw, err := hostWS.Read(ctx)
	if err != nil {
		t.Fatalf("host read control err: %v", err)
	}
	var ctrl hub.ControlErrorFrame
	if unmarshalErr := json.Unmarshal(ctrlRaw, &ctrl); unmarshalErr != nil {
		t.Fatalf("unmarshal ctrl err: %v", unmarshalErr)
	}
	if ctrl.Code != "UNAUTHORIZED" {
		t.Fatalf("expected UNAUTHORIZED when sending to revoked device, got %+v", ctrl)
	}

	// 6. 全流程日志零敏感信息泄露断言。
	logs := logBuf.String()
	for _, secret := range []string{
		created.RelayHostToken,
		claimed.RelayDeviceToken,
		pairHash,
		"E2E_OPAQUE_CIPHERTEXT_XYZ",
		apnsTok,
	} {
		if strings.Contains(logs, secret) {
			t.Fatalf("sensitive value leaked in relay logs: %q", secret)
		}
	}
}
