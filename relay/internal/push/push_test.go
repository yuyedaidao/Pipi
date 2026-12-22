package push

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"log/slog"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

const (
	pushHostPub   = "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo"
	pushDevicePub = "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08"
)

type lockedLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *lockedLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

func (l *lockedLog) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.String()
}

type testClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *testClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

// generateTestP8File 动态生成测试用 P-256 PKCS#8 .p8 文件，源码中不嵌入任何私钥字面量。
func generateTestP8File(t *testing.T, perm os.FileMode) string {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate p256 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal pkcs8: %v", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{
		Type:  "PRIVATE KEY",
		Bytes: der,
	})
	path := filepath.Join(t.TempDir(), "test_apns.p8")
	if err := os.WriteFile(path, pemBytes, perm); err != nil {
		t.Fatalf("write temp p8: %v", err)
	}
	if err := os.Chmod(path, perm); err != nil {
		t.Fatalf("chmod temp p8: %v", err)
	}
	return path
}

func verifyES256JWT(t *testing.T, jwt string, pub *ecdsa.PublicKey, wantKeyID, wantTeamID string) int64 {
	t.Helper()
	parts := strings.Split(jwt, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3 JWT segments, got %d", len(parts))
	}

	hdrBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		t.Fatalf("decode header: %v", err)
	}
	var hdr map[string]string
	if err = json.Unmarshal(hdrBytes, &hdr); err != nil {
		t.Fatalf("unmarshal header: %v", err)
	}
	if hdr["alg"] != "ES256" || hdr["kid"] != wantKeyID {
		t.Fatalf("unexpected jwt header: %+v", hdr)
	}

	claimsBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode claims: %v", err)
	}
	var claims struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
	}
	if err = json.Unmarshal(claimsBytes, &claims); err != nil {
		t.Fatalf("unmarshal claims: %v", err)
	}
	if claims.Iss != wantTeamID {
		t.Fatalf("expected iss=%q, got %q", wantTeamID, claims.Iss)
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		t.Fatalf("decode sig: %v", err)
	}
	if len(sigBytes) != 64 {
		t.Fatalf("expected 64-byte raw ES256 signature, got %d", len(sigBytes))
	}
	r := new(big.Int).SetBytes(sigBytes[:32])
	s := new(big.Int).SetBytes(sigBytes[32:])
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.Verify(pub, digest[:], r, s) {
		t.Fatal("ES256 JWT signature verification failed")
	}
	return claims.Iat
}

func TestSignerPermissionsES256And45MinuteCache(t *testing.T) {
	// 0644 过宽权限必须被拒绝。
	openKeyPath := generateTestP8File(t, 0o644)
	if _, err := LoadSignerFromFile(openKeyPath, "KEY1234567", "TEAM123456", nil); err == nil {
		t.Fatal("expected error for 0644 .p8 file permissions")
	}

	// 0600 合法权限加载成功，验证 ES256 签名与 45 分钟缓存刷新。
	keyPath := generateTestP8File(t, 0o600)
	clk := &testClock{now: time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)}
	signer, err := LoadSignerFromFile(keyPath, "KEY1234567", "TEAM123456", clk.Now)
	if err != nil {
		t.Fatalf("load 0600 signer: %v", err)
	}

	if signer.String() != "[REDACTED APNs Signer]" {
		t.Fatalf("unexpected String() output: %q", signer.String())
	}

	tok1, err := signer.Token()
	if err != nil {
		t.Fatalf("first token: %v", err)
	}
	iat1 := verifyES256JWT(t, tok1, signer.PublicKey(), "KEY1234567", "TEAM123456")

	// 44 分 59 秒后仍复用缓存 JWT。
	clk.Advance(44*time.Minute + 59*time.Second)
	tok2, err := signer.Token()
	if err != nil {
		t.Fatalf("cached token: %v", err)
	}
	if tok2 != tok1 {
		t.Fatal("expected JWT to stay cached within 45 minutes")
	}

	// 满 45 分钟后自动刷新并签发新 iat。
	clk.Advance(time.Second)
	tok3, err := signer.Token()
	if err != nil {
		t.Fatalf("refreshed token: %v", err)
	}
	if tok3 == tok1 {
		t.Fatal("expected JWT to refresh after 45 minutes")
	}
	iat3 := verifyES256JWT(t, tok3, signer.PublicKey(), "KEY1234567", "TEAM123456")
	if iat3 <= iat1 {
		t.Fatalf("expected refreshed iat > initial iat: %d vs %d", iat3, iat1)
	}
}

func TestBuildAPNsPayloadMatchesGoldenVector(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "protocol", "test-vectors", "protocol_frames.json"))
	if err != nil {
		t.Fatalf("read protocol_frames.json: %v", err)
	}
	var vec struct {
		APNsPayload json.RawMessage `json:"apnsPayload"`
	}
	if err = json.Unmarshal(raw, &vec); err != nil {
		t.Fatalf("unmarshal golden vector: %v", err)
	}

	sessID := "sess_abc123"
	revID := "pn-abc123"
	got, err := BuildAPNsPayload(NotifyRequest{
		HostID:          "9a1f2b3c-1111-4222-8333-444455556666",
		TargetDeviceIDs: []string{"ios-1"},
		Event:           EventPlannotatorOpened,
		HostName:        "MacBook-Pro",
		ProjectName:     "Pipi",
		SessionID:       &sessID,
		ReviewID:        &revID,
		RequestID:       nil,
	})
	if err != nil {
		t.Fatalf("BuildAPNsPayload: %v", err)
	}

	gotBytes, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal got payload: %v", err)
	}

	var wantMap, gotMap map[string]any
	if err := json.Unmarshal(vec.APNsPayload, &wantMap); err != nil {
		t.Fatalf("unmarshal want map: %v", err)
	}
	if err := json.Unmarshal(gotBytes, &gotMap); err != nil {
		t.Fatalf("unmarshal got map: %v", err)
	}
	if !reflect.DeepEqual(wantMap, gotMap) {
		t.Fatalf("APNs payload mismatch vs golden vector:\nwant: %s\ngot:  %s", string(vec.APNsPayload), string(gotBytes))
	}
}

func TestPushGatewayHTTP2Routing410CleanupScrubbingDedupAndRateLimit(t *testing.T) {
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	ctx := context.Background()
	_, hostToken, err := st.RegisterOrVerifyHost(ctx, "host-1", "MacBook-Pro", "darwin", pushHostPub, "", 1000)
	if err != nil {
		t.Fatalf("register host: %v", err)
	}
	devSandboxTok, err := st.UpsertPairedDevice(ctx, "host-1", "dev-sandbox", "iPhone-Dev", "com.wyq.pipi", pushDevicePub, 1000)
	if err != nil {
		t.Fatalf("pair sandbox dev: %v", err)
	}
	devProdTok, err := st.UpsertPairedDevice(ctx, "host-1", "dev-prod", "iPhone-Prod", "com.wyq.pipi", pushDevicePub, 1000)
	if err != nil {
		t.Fatalf("pair prod dev: %v", err)
	}

	clk := &testClock{now: time.Date(2026, 12, 21, 12, 0, 0, 0, time.UTC)}
	keyPath := generateTestP8File(t, 0o600)
	signer, err := LoadSignerFromFile(keyPath, "ABC123DEFG", "1234567890", clk.Now)
	if err != nil {
		t.Fatalf("load signer: %v", err)
	}

	var sandboxHits, prodHits atomic.Int32
	var return410OnProd atomic.Bool

	// 模拟真实 TLS HTTP/2 Sandbox APNs 服务器。
	sandboxAPNs := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Errorf("expected HTTP/2 on sandbox APNs, got %s", r.Proto)
		}
		if r.Header.Get("apns-topic") != "com.wyq.pipi" || r.Header.Get("apns-push-type") != "alert" {
			t.Errorf("missing required APNs headers: %+v", r.Header)
		}
		auth := strings.TrimPrefix(r.Header.Get("authorization"), "bearer ")
		verifyES256JWT(t, auth, signer.PublicKey(), "ABC123DEFG", "1234567890")
		sandboxHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	sandboxAPNs.EnableHTTP2 = true
	sandboxAPNs.StartTLS()
	defer sandboxAPNs.Close()

	// 模拟真实 TLS HTTP/2 Production APNs 服务器（支持触发 HTTP 410）。
	prodAPNs := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Errorf("expected HTTP/2 on production APNs, got %s", r.Proto)
		}
		prodHits.Add(1)
		if return410OnProd.Load() {
			w.WriteHeader(http.StatusGone)
			if _, werr := w.Write([]byte(`{"reason":"Unregistered"}`)); werr != nil {
				t.Errorf("write 410 body: %v", werr)
			}
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	prodAPNs.EnableHTTP2 = true
	prodAPNs.StartTLS()
	defer prodAPNs.Close()

	// 为测试 HTTP/2 客户端挂载两个测试服务器的 TLS 证书池。
	baseTr, ok := sandboxAPNs.Client().Transport.(*http.Transport)
	if !ok {
		t.Fatal("expected *http.Transport from httptest server")
	}
	clientTr := baseTr.Clone()
	clientTr.ForceAttemptHTTP2 = true
	clientTr.TLSClientConfig.RootCAs.AddCert(prodAPNs.Certificate())

	apnsClient, err := NewAPNsClient(signer, APNsClientOptions{
		SandboxURL:    sandboxAPNs.URL,
		ProductionURL: prodAPNs.URL,
		HTTPClient:    &http.Client{Transport: clientTr, Timeout: 5 * time.Second},
	})
	if err != nil {
		t.Fatalf("new apns client: %v", err)
	}

	logBuf := &lockedLog{}
	logger := slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	svc := NewService(st, apnsClient, Options{
		ExpectedBundleID: "com.wyq.pipi",
		DedupWindow:      30 * time.Second,
		RateLimitWindow:  time.Minute,
		RateLimitMax:     2,
		Now:              clk.Now,
		Logger:           logger,
	})
	mux := http.NewServeMux()
	svc.RegisterRoutes(mux)
	relayTS := httptest.NewServer(mux)
	defer relayTS.Close()

	post := func(path, bearer string, rawBody string) *http.Response {
		req, opErr := http.NewRequest(http.MethodPost, relayTS.URL+path, strings.NewReader(rawBody))
		if opErr != nil {
			t.Fatalf("new req: %v", opErr)
		}
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		resp, doErr := http.DefaultClient.Do(req)
		if doErr != nil {
			t.Fatalf("do req %s: %v", path, doErr)
		}
		return resp
	}

	sandboxDevToken := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	prodDevToken := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

	closeBody := func(c io.Closer) {
		if closeErr := c.Close(); closeErr != nil {
			t.Errorf("close body: %v", closeErr)
		}
	}

	// 1. 注册 Sandbox 与 Production 设备 Token。
	r1 := post("/v1/push/register", devSandboxTok, `{"deviceId":"dev-sandbox","deviceToken":"`+sandboxDevToken+`","bundleId":"com.wyq.pipi","apnsEnv":"sandbox"}`)
	closeBody(r1.Body)
	if r1.StatusCode != http.StatusOK {
		t.Fatalf("register sandbox failed: %d", r1.StatusCode)
	}
	r2 := post("/v1/push/register", devProdTok, `{"deviceId":"dev-prod","deviceToken":"`+prodDevToken+`","bundleId":"com.wyq.pipi","apnsEnv":"production"}`)
	closeBody(r2.Body)
	if r2.StatusCode != http.StatusOK {
		t.Fatalf("register prod failed: %d", r2.StatusCode)
	}

	// 2. 强制脱敏白名单校验：携带非白名单字段（body/plan/code）或控制字符必须拒绝。
	badBodies := []string{
		`{"hostId":"host-1","targetDeviceIds":["dev-sandbox"],"event":"plannotator_opened","hostName":"Mac","projectName":"Pipi","sessionId":"sess_1","reviewId":"pn-1","requestId":null,"body":"secret plan markdown"}`,
		`{"hostId":"host-1","targetDeviceIds":["dev-sandbox"],"event":"plannotator_opened","hostName":"Mac\nSELECT * FROM secrets","projectName":"Pipi","sessionId":"sess_1","reviewId":"pn-1","requestId":null}`,
		`{"hostId":"host-1","targetDeviceIds":["dev-sandbox"],"event":"custom_unlisted","hostName":"Mac","projectName":"Pipi","sessionId":"sess_1","reviewId":"pn-1","requestId":null}`,
	}
	for i, bad := range badBodies {
		rb := post("/v1/push/notify", hostToken, bad)
		body, readErr := io.ReadAll(rb.Body)
		closeBody(rb.Body)
		if readErr != nil {
			t.Fatalf("read bad body %d: %v", i, readErr)
		}
		if rb.StatusCode != http.StatusBadRequest {
			t.Fatalf("bad body %d: expected 400, got %d (%s)", i, rb.StatusCode, string(body))
		}
	}

	// 3. 合法推送：分别命中 Sandbox 与 Production HTTP/2 网关。
	validNotify := `{"hostId":"host-1","targetDeviceIds":["dev-sandbox","dev-prod"],"event":"plannotator_opened","hostName":"MacBook-Pro","projectName":"Pipi","sessionId":"sess_1","reviewId":"pn-1","requestId":null}`
	rn := post("/v1/push/notify", hostToken, validNotify)
	var nr NotifyResponse
	if decErr := json.NewDecoder(rn.Body).Decode(&nr); decErr != nil {
		t.Fatalf("decode notify resp: %v", decErr)
	}
	closeBody(rn.Body)
	if rn.StatusCode != http.StatusOK || nr.Sent != 2 || sandboxHits.Load() != 1 || prodHits.Load() != 1 {
		t.Fatalf("expected 2 sent across sandbox+prod, got status=%d resp=%+v hits=(%d,%d)", rn.StatusCode, nr, sandboxHits.Load(), prodHits.Load())
	}

	// 4. 去重验证：30 秒内重复触发同一事件必须被 deduped。
	rnDup := post("/v1/push/notify", hostToken, validNotify)
	var nrDup NotifyResponse
	if decErr := json.NewDecoder(rnDup.Body).Decode(&nrDup); decErr != nil {
		t.Fatalf("decode dup resp: %v", decErr)
	}
	closeBody(rnDup.Body)
	if nrDup.Deduped != 2 || nrDup.Sent != 0 {
		t.Fatalf("expected 2 deduped, got %+v", nrDup)
	}

	// 5. 限频验证（RateLimitMax=2/1m）：第 2 个不同事件成功，第 3 个触发 rateLimited。
	notify2 := `{"hostId":"host-1","targetDeviceIds":["dev-sandbox"],"event":"ui_request","hostName":"MacBook-Pro","projectName":"Pipi","sessionId":"sess_1","reviewId":null,"requestId":"ui_1"}`
	rn2 := post("/v1/push/notify", hostToken, notify2)
	var nr2 NotifyResponse
	if decErr := json.NewDecoder(rn2.Body).Decode(&nr2); decErr != nil {
		t.Fatalf("decode notify2 resp: %v", decErr)
	}
	closeBody(rn2.Body)
	if nr2.Sent != 1 {
		t.Fatalf("expected 2nd push within quota to succeed, got %+v", nr2)
	}

	notify3 := `{"hostId":"host-1","targetDeviceIds":["dev-sandbox"],"event":"task_done","hostName":"MacBook-Pro","projectName":"Pipi","sessionId":"sess_1","reviewId":null,"requestId":null}`
	rn3 := post("/v1/push/notify", hostToken, notify3)
	var nr3 NotifyResponse
	if decErr := json.NewDecoder(rn3.Body).Decode(&nr3); decErr != nil {
		t.Fatalf("decode notify3 resp: %v", decErr)
	}
	closeBody(rn3.Body)
	if nr3.RateLimited != 1 || nr3.Sent != 0 {
		t.Fatalf("expected 3rd push to be rateLimited, got %+v", nr3)
	}

	// 6. HTTP 410 自动清理失效 Token：推进时钟解除去重/限频，Production 返回 410 后自动删除 SQLite 记录。
	clk.Advance(2 * time.Minute)
	return410OnProd.Store(true)
	notify410 := `{"hostId":"host-1","targetDeviceIds":["dev-prod"],"event":"task_error","hostName":"MacBook-Pro","projectName":"Pipi","sessionId":"sess_2","reviewId":null,"requestId":null}`
	rn410 := post("/v1/push/notify", hostToken, notify410)
	var nr410 NotifyResponse
	if decErr := json.NewDecoder(rn410.Body).Decode(&nr410); decErr != nil {
		t.Fatalf("decode notify410 resp: %v", decErr)
	}
	closeBody(rn410.Body)
	if nr410.Invalidated != 1 || nr410.Sent != 0 {
		t.Fatalf("expected invalidated=1 on HTTP 410, got %+v", nr410)
	}

	// 验证失效 Token 已被清理，不再查询到。
	remaining, err := st.GetPushRegistrations(ctx, "host-1", []string{"dev-prod"})
	if err != nil || len(remaining) != 0 {
		t.Fatalf("expected dev-prod registration deleted after 410, got %d (err=%v)", len(remaining), err)
	}

	// 7. 日志脱敏强校验：deviceToken、Bearer Token 与 JWT 均不可出现在日志中。
	logs := logBuf.String()
	jwt, jwtErr := signer.Token()
	if jwtErr != nil {
		t.Fatalf("obtain jwt for redaction check: %v", jwtErr)
	}
	for _, secret := range []string{sandboxDevToken, prodDevToken, hostToken, devSandboxTok, devProdTok, jwt} {
		if strings.Contains(logs, secret) {
			t.Fatalf("sensitive secret leaked into push logs: %q", secret)
		}
	}
}
