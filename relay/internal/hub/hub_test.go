package hub

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

const (
	hubHostPub   = "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo"
	hubDevicePub = "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08"
)

type syncBuf struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuf) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuf) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func setupHubTest(t *testing.T) (*store.Store, *Hub, *httptest.Server, string, string, *syncBuf) {
	t.Helper()
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	t.Cleanup(func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	})

	ctx := context.Background()
	_, hostToken, err := st.RegisterOrVerifyHost(ctx, "host-1", "MacBook-Pro", "darwin", hubHostPub, "", 1700000000000)
	if err != nil {
		t.Fatalf("register host: %v", err)
	}
	deviceToken, err := st.UpsertPairedDevice(ctx, "host-1", "dev-1", "iPhone", "com.wyq.pipi", hubDevicePub, 1700000000100)
	if err != nil {
		t.Fatalf("pair device: %v", err)
	}

	logBuf := &syncBuf{}
	logger := slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	h := New(st, Options{
		MaxFrameBytes: 64 * 1024,
		PingInterval:  100 * time.Millisecond,
		PongTimeout:   500 * time.Millisecond,
		Now:           func() time.Time { return time.UnixMilli(1700000055555) },
		Logger:        logger,
	})
	mux := http.NewServeMux()
	h.RegisterRoutes(mux)
	ts := httptest.NewServer(mux)
	t.Cleanup(func() {
		h.CloseAll()
		ts.Close()
	})
	return st, h, ts, hostToken, deviceToken, logBuf
}

func dialWS(t *testing.T, baseURL, token string) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	wsURL := "ws" + strings.TrimPrefix(baseURL, "http") + "/v1/ws"
	hdr := http.Header{}
	if token != "" {
		hdr.Set("Authorization", "Bearer "+token)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: hdr})
}

func TestHubRejectsUnauthorizedWS(t *testing.T) {
	_, _, ts, _, _, _ := setupHubTest(t)

	_, resp, err := dialWS(t, ts.URL, "invalid-token")
	if err == nil {
		t.Fatal("expected dial with invalid token to fail")
	}
	if resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected HTTP 401 before WS upgrade, got %+v", resp)
	}
}

func TestHubBlindForwardingAndZeroKnowledgeLogs(t *testing.T) {
	_, _, ts, hostToken, deviceToken, logBuf := setupHubTest(t)

	hostConn, _, err := dialWS(t, ts.URL, hostToken)
	if err != nil {
		t.Fatalf("dial host ws: %v", err)
	}
	defer func() {
		if closeErr := hostConn.CloseNow(); closeErr != nil {
			return
		}
	}()

	devConn, _, err := dialWS(t, ts.URL, deviceToken)
	if err != nil {
		t.Fatalf("dial device ws: %v", err)
	}
	defer func() {
		if closeErr := devConn.CloseNow(); closeErr != nil {
			return
		}
	}()

	// 等待两个连接完成注册。
	secretCipher := "SUPER_OPAQUE_E2EE_CIPHERTEXT_SAMPLE_0123456789abcdef"
	c2hRaw := `{"v":1,"kind":"e2ee","from":"dev-1","to":"host-1","epoch":1,"counter":1,"ciphertext":"` + secretCipher + `"}`

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	if err = devConn.Write(ctx, websocket.MessageText, []byte(c2hRaw)); err != nil {
		t.Fatalf("device write: %v", err)
	}
	msgType, got, err := hostConn.Read(ctx)
	if err != nil {
		t.Fatalf("host read: %v", err)
	}
	if msgType != websocket.MessageText || string(got) != c2hRaw {
		t.Fatalf("expected exact verbatim blind forward %q, got %q", c2hRaw, string(got))
	}

	// 反向 h2c 盲转。
	h2cRaw := `{"v":1,"kind":"e2ee","from":"host-1","to":"dev-1","epoch":2,"counter":7,"ciphertext":"H2C_OPAQUE_PAYLOAD_987654321"}`
	if err = hostConn.Write(ctx, websocket.MessageText, []byte(h2cRaw)); err != nil {
		t.Fatalf("host write: %v", err)
	}
	_, gotDev, err := devConn.Read(ctx)
	if err != nil {
		t.Fatalf("device read: %v", err)
	}
	if string(gotDev) != h2cRaw {
		t.Fatalf("expected verbatim h2c frame %q, got %q", h2cRaw, string(gotDev))
	}

	// 日志脱敏校验：绝不打印密文或令牌。
	logs := logBuf.String()
	for _, secret := range []string{secretCipher, "H2C_OPAQUE_PAYLOAD_987654321", hostToken, deviceToken} {
		if strings.Contains(logs, secret) {
			t.Fatalf("secret leaked in hub logs: %q", secret)
		}
	}
}

func TestHubReturnsHostOfflineWithLastSeenAt(t *testing.T) {
	_, h, ts, hostToken, deviceToken, _ := setupHubTest(t)

	// 宿主机短暂上线后断开，落盘 lastSeenAt=1700000055555。
	hostConn, _, err := dialWS(t, ts.URL, hostToken)
	if err != nil {
		t.Fatalf("dial host: %v", err)
	}
	if closeErr := hostConn.Close(websocket.StatusNormalClosure, "bye"); closeErr != nil {
		t.Fatalf("close host ws: %v", closeErr)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		hostsOnline, _ := h.Stats()
		if hostsOnline == 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	devConn, _, err := dialWS(t, ts.URL, deviceToken)
	if err != nil {
		t.Fatalf("dial device: %v", err)
	}
	defer func() {
		if closeErr := devConn.CloseNow(); closeErr != nil {
			return
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	frame := `{"v":1,"kind":"e2ee","from":"dev-1","to":"host-1","epoch":1,"counter":1,"ciphertext":"YWJjZA"}`
	if err = devConn.Write(ctx, websocket.MessageText, []byte(frame)); err != nil {
		t.Fatalf("device write: %v", err)
	}

	_, respRaw, err := devConn.Read(ctx)
	if err != nil {
		t.Fatalf("device read HOST_OFFLINE: %v", err)
	}
	var ctrl ControlErrorFrame
	if err := json.Unmarshal(respRaw, &ctrl); err != nil {
		t.Fatalf("unmarshal control frame: %v", err)
	}
	if ctrl.Code != "HOST_OFFLINE" || ctrl.HostID != "host-1" || ctrl.LastSeenAt == nil || *ctrl.LastSeenAt != 1700000055555 {
		t.Fatalf("unexpected HOST_OFFLINE control frame: %+v (raw=%s)", ctrl, string(respRaw))
	}
}

func TestHubRejectsSpoofedRoutingAndKicksRevokedDevice(t *testing.T) {
	_, h, ts, hostToken, deviceToken, _ := setupHubTest(t)

	hostConn, _, err := dialWS(t, ts.URL, hostToken)
	if err != nil {
		t.Fatalf("dial host: %v", err)
	}
	defer func() {
		if closeErr := hostConn.CloseNow(); closeErr != nil {
			return
		}
	}()

	devConn, _, err := dialWS(t, ts.URL, deviceToken)
	if err != nil {
		t.Fatalf("dial device: %v", err)
	}
	defer func() {
		if closeErr := devConn.CloseNow(); closeErr != nil {
			return
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	// 伪造目标 hostId 必须被 UNAUTHORIZED 拦截。
	spoofed := `{"v":1,"kind":"e2ee","from":"dev-1","to":"other-host","epoch":1,"counter":1,"ciphertext":"YWJjZA"}`
	if err = devConn.Write(ctx, websocket.MessageText, []byte(spoofed)); err != nil {
		t.Fatalf("write spoofed: %v", err)
	}
	_, raw, err := devConn.Read(ctx)
	if err != nil {
		t.Fatalf("read spoof response: %v", err)
	}
	var ctrl ControlErrorFrame
	if unmarshalErr := json.Unmarshal(raw, &ctrl); unmarshalErr != nil {
		t.Fatalf("unmarshal spoof ctrl: %v", unmarshalErr)
	}
	if ctrl.Code != "UNAUTHORIZED" {
		t.Fatalf("expected UNAUTHORIZED for spoofed target, got %+v", ctrl)
	}

	// 携带非白名单外层字段必须被 INVALID_FRAME 拦截。
	badExtra := `{"v":1,"kind":"e2ee","from":"dev-1","to":"host-1","epoch":1,"counter":1,"ciphertext":"YWJjZA","plaintext":"leak"}`
	if err = devConn.Write(ctx, websocket.MessageText, []byte(badExtra)); err != nil {
		t.Fatalf("write bad extra: %v", err)
	}
	_, raw2, err := devConn.Read(ctx)
	if err != nil {
		t.Fatalf("read bad extra response: %v", err)
	}
	var ctrl2 ControlErrorFrame
	if unmarshalErr := json.Unmarshal(raw2, &ctrl2); unmarshalErr != nil {
		t.Fatalf("unmarshal bad extra ctrl: %v", unmarshalErr)
	}
	if ctrl2.Code != "INVALID_FRAME" {
		t.Fatalf("expected INVALID_FRAME for extra field, got %+v", ctrl2)
	}

	// 主动吊销：设备端必须先收到 UNAUTHORIZED 控制帧，随后连接被关闭；在线宿主机也应收到 UNAUTHORIZED 通知。
	h.DisconnectDevice("host-1", "dev-1")

	_, revokeRaw, err := devConn.Read(ctx)
	if err != nil {
		t.Fatalf("expected UNAUTHORIZED control frame before close, got err=%v", err)
	}
	var revokeCtrl ControlErrorFrame
	if unmarshalErr := json.Unmarshal(revokeRaw, &revokeCtrl); unmarshalErr != nil {
		t.Fatalf("unmarshal device revoke ctrl: %v", unmarshalErr)
	}
	if revokeCtrl.Code != "UNAUTHORIZED" || revokeCtrl.DeviceID != "dev-1" {
		t.Fatalf("unexpected device revoke control frame: %+v", revokeCtrl)
	}
	if _, _, closeErr := devConn.Read(ctx); closeErr == nil {
		t.Fatal("expected device ws to close after DisconnectDevice")
	}

	_, hostRaw, err := hostConn.Read(ctx)
	if err != nil {
		t.Fatalf("expected host to receive UNAUTHORIZED notification on device revoke: %v", err)
	}
	var hostCtrl ControlErrorFrame
	if unmarshalErr := json.Unmarshal(hostRaw, &hostCtrl); unmarshalErr != nil {
		t.Fatalf("unmarshal host revoke ctrl: %v", unmarshalErr)
	}
	if hostCtrl.Code != "UNAUTHORIZED" || hostCtrl.DeviceID != "dev-1" {
		t.Fatalf("unexpected host revoke control frame: %+v", hostCtrl)
	}
}
