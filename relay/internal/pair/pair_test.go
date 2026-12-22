package pair

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

const (
	pairTestHostPub   = "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo"
	pairTestDevicePub = "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08"
	pairTestProof     = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
)

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func newPairTestEnv(t *testing.T) (*store.Store, *Service, *httptest.Server, *fakeClock, *lockedBuffer) {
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

	clk := &fakeClock{now: time.Date(2026, 12, 21, 12, 0, 0, 0, time.UTC)}
	logBuf := &lockedBuffer{}
	logger := slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))

	svc := NewService(st, Options{
		TTL:          5 * time.Minute,
		MaxAttempts:  3,
		PollTimeout:  2 * time.Second,
		ClaimTimeout: 2 * time.Second,
		Now:          clk.Now,
		Logger:       logger,
	})
	mux := http.NewServeMux()
	svc.RegisterRoutes(mux)
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return st, svc, ts, clk, logBuf
}

func closeBody(t *testing.T, body io.Closer) {
	t.Helper()
	if err := body.Close(); err != nil {
		t.Errorf("close response body: %v", err)
	}
}

func postJSON(t *testing.T, url, bearer string, body any) *http.Response {
	t.Helper()
	raw, err := json.Marshal(body)
	if err != nil {
		t.Fatalf("marshal body: %v", err)
	}
	req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http post %s: %v", url, err)
	}
	return resp
}

func TestPairFullHandshakeSingleUseAndLogRedaction(t *testing.T) {
	st, _, ts, _, logBuf := newPairTestEnv(t)

	pairCodeHash := sha256Hex("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

	// 1. Host 创建一次性配对槽位。
	createResp := postJSON(t, ts.URL+"/v1/pair/create", "", CreateRequest{
		HostID:       "host-alpha",
		HostName:     "MacBook-Pro",
		OS:           "darwin",
		HostPubKey:   pairTestHostPub,
		PairCodeHash: pairCodeHash,
	})
	defer closeBody(t, createResp.Body)
	if createResp.StatusCode != http.StatusCreated {
		body, readErr := io.ReadAll(createResp.Body)
		if readErr != nil {
			t.Fatalf("expected 201, got %d (read body err: %v)", createResp.StatusCode, readErr)
		}
		t.Fatalf("expected 201, got %d: %s", createResp.StatusCode, string(body))
	}
	var created CreateResponse
	if err := json.NewDecoder(createResp.Body).Decode(&created); err != nil {
		t.Fatalf("decode create response: %v", err)
	}
	if created.RelayHostToken == "" || created.SlotID == "" {
		t.Fatalf("expected non-empty relayHostToken and slotId, got %+v", created)
	}

	// 2. 并发启动 iOS POST /v1/pair/claim 与宿主机 GET /v1/pair/poll -> POST /v1/pair/confirm。
	type claimResult struct {
		status int
		resp   ClaimResponse
	}
	claimCh := make(chan claimResult, 1)
	go func() {
		r := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
			HostID:       "host-alpha",
			PairCodeHash: pairCodeHash,
			DeviceID:     "ios-pro",
			DeviceName:   "iPhone 16 Pro",
			BundleID:     "com.wyq.pipi",
			DevicePubKey: pairTestDevicePub,
			Proof:        pairTestProof,
		})
		defer closeBody(t, r.Body)
		var cr ClaimResponse
		if decErr := json.NewDecoder(r.Body).Decode(&cr); decErr != nil {
			t.Errorf("decode claim response: %v", decErr)
		}
		claimCh <- claimResult{status: r.StatusCode, resp: cr}
	}()

	// 宿主机长轮询获取 claim。
	pollReq, err := http.NewRequest(http.MethodGet, ts.URL+"/v1/pair/poll?slotId="+created.SlotID, nil)
	if err != nil {
		t.Fatalf("new poll req: %v", err)
	}
	pollReq.Header.Set("Authorization", "Bearer "+created.RelayHostToken)
	pollResp, err := http.DefaultClient.Do(pollReq)
	if err != nil {
		t.Fatalf("poll request: %v", err)
	}
	defer closeBody(t, pollResp.Body)
	if pollResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 poll, got %d", pollResp.StatusCode)
	}
	var polled PollResponse
	if err = json.NewDecoder(pollResp.Body).Decode(&polled); err != nil {
		t.Fatalf("decode poll: %v", err)
	}
	if polled.Status != "claimed" || polled.Claim == nil || polled.Claim.DeviceID != "ios-pro" || polled.Claim.Proof != pairTestProof {
		t.Fatalf("unexpected poll result: %+v", polled)
	}

	// 宿主机校验 proof 通过后确认配对。
	confirmResp := postJSON(t, ts.URL+"/v1/pair/confirm", created.RelayHostToken, ConfirmRequest{
		SlotID:   created.SlotID,
		DeviceID: "ios-pro",
		Approved: true,
	})
	defer closeBody(t, confirmResp.Body)
	if confirmResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 confirm, got %d", confirmResp.StatusCode)
	}

	// iOS 收到 relayDeviceToken。
	cr := <-claimCh
	if cr.status != http.StatusOK || cr.resp.RelayDeviceToken == "" {
		t.Fatalf("expected 200 claim with deviceToken, got status=%d resp=%+v", cr.status, cr.resp)
	}

	// 验证新签发的设备令牌可通过 store 鉴权。
	ident, err := st.AuthenticateToken(t.Context(), cr.resp.RelayDeviceToken)
	if err != nil || ident.Role != store.RoleDevice || ident.DeviceID != "ios-pro" {
		t.Fatalf("expected valid device token, got ident=%+v err=%v", ident, err)
	}

	// 单次消费验证：再次 claim 同一槽位必须返回 PAIR_CODE_INVALID。
	replayResp := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
		HostID:       "host-alpha",
		PairCodeHash: pairCodeHash,
		DeviceID:     "ios-other",
		DeviceName:   "Other",
		BundleID:     "com.wyq.pipi",
		DevicePubKey: pairTestDevicePub,
		Proof:        pairTestProof,
	})
	defer closeBody(t, replayResp.Body)
	if replayResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 after single-use consumption, got %d", replayResp.StatusCode)
	}

	// 严格日志脱敏断言：令牌、pairCodeHash 与 proof 绝不能出现在任何日志中。
	logs := logBuf.String()
	for _, secret := range []string{created.RelayHostToken, cr.resp.RelayDeviceToken, pairCodeHash, pairTestProof} {
		if strings.Contains(logs, secret) {
			t.Fatalf("sensitive value leaked in pair logs: %q", secret)
		}
	}
}

func TestPairDestroyedAfterThreeFailedAttempts(t *testing.T) {
	_, _, ts, _, _ := newPairTestEnv(t)

	goodHash := sha256Hex("good-secret-pair-code")
	badHash := sha256Hex("wrong-pair-code")

	createResp := postJSON(t, ts.URL+"/v1/pair/create", "", CreateRequest{
		HostID:       "host-attempts",
		HostName:     "MacBook-Pro",
		OS:           "darwin",
		HostPubKey:   pairTestHostPub,
		PairCodeHash: goodHash,
	})
	defer closeBody(t, createResp.Body)
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201, got %d", createResp.StatusCode)
	}

	// 连续 3 次错误 pairCodeHash 后槽位必须立即销毁。
	for attempt := 1; attempt <= 3; attempt++ {
		r := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
			HostID:       "host-attempts",
			PairCodeHash: badHash,
			DeviceID:     "ios-attacker",
			DeviceName:   "Attacker",
			BundleID:     "com.wyq.pipi",
			DevicePubKey: pairTestDevicePub,
			Proof:        pairTestProof,
		})
		var errBody map[string]string
		if decErr := json.NewDecoder(r.Body).Decode(&errBody); decErr != nil {
			t.Fatalf("decode error body: %v", decErr)
		}
		closeBody(t, r.Body)
		if r.StatusCode != http.StatusForbidden || errBody["code"] != "PAIR_CODE_INVALID" {
			t.Fatalf("attempt %d: expected 403 PAIR_CODE_INVALID, got %d %+v", attempt, r.StatusCode, errBody)
		}
	}

	// 第 4 次即使提供正确的 pairCodeHash，槽位也已被销毁。
	afterDestroy := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
		HostID:       "host-attempts",
		PairCodeHash: goodHash,
		DeviceID:     "ios-legit",
		DeviceName:   "Legit",
		BundleID:     "com.wyq.pipi",
		DevicePubKey: pairTestDevicePub,
		Proof:        pairTestProof,
	})
	defer closeBody(t, afterDestroy.Body)
	if afterDestroy.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 after slot destroyed on 3rd failure, got %d", afterDestroy.StatusCode)
	}
}

func TestPairSlotExpiresAfterFiveMinutes(t *testing.T) {
	_, svc, ts, clk, _ := newPairTestEnv(t)

	hash := sha256Hex("ttl-test-code")
	createResp := postJSON(t, ts.URL+"/v1/pair/create", "", CreateRequest{
		HostID:       "host-ttl",
		HostName:     "Linux-Box",
		OS:           "linux",
		HostPubKey:   pairTestHostPub,
		PairCodeHash: hash,
	})
	var created CreateResponse
	if decErr := json.NewDecoder(createResp.Body).Decode(&created); decErr != nil {
		t.Fatalf("decode created: %v", decErr)
	}
	closeBody(t, createResp.Body)

	// 推进时钟至 5 分钟整（达到 TTL）。
	clk.Advance(5 * time.Minute)

	// Claim 返回 PAIR_CODE_INVALID。
	claimResp := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
		HostID:       "host-ttl",
		PairCodeHash: hash,
		DeviceID:     "ios-1",
		DeviceName:   "iPhone",
		BundleID:     "com.wyq.pipi",
		DevicePubKey: pairTestDevicePub,
		Proof:        pairTestProof,
	})
	defer closeBody(t, claimResp.Body)
	if claimResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for expired slot, got %d", claimResp.StatusCode)
	}

	// 再建一个槽位验证 SweepExpired 后台清理。
	create2 := postJSON(t, ts.URL+"/v1/pair/create", created.RelayHostToken, CreateRequest{
		HostID:       "host-ttl",
		HostName:     "Linux-Box",
		OS:           "linux",
		HostPubKey:   pairTestHostPub,
		PairCodeHash: hash,
	})
	closeBody(t, create2.Body)
	clk.Advance(5*time.Minute + time.Second)
	if removed := svc.SweepExpired(); removed != 1 {
		t.Fatalf("expected SweepExpired to remove 1 slot, got %d", removed)
	}
}

func TestPairProofRejectionCountsTowardMaxAttempts(t *testing.T) {
	_, _, ts, _, _ := newPairTestEnv(t)
	hash := sha256Hex("proof-reject-code")

	createResp := postJSON(t, ts.URL+"/v1/pair/create", "", CreateRequest{
		HostID:       "host-proof",
		HostName:     "MacBook-Pro",
		OS:           "darwin",
		HostPubKey:   pairTestHostPub,
		PairCodeHash: hash,
	})
	var created CreateResponse
	if decErr := json.NewDecoder(createResp.Body).Decode(&created); decErr != nil {
		t.Fatalf("decode created: %v", decErr)
	}
	closeBody(t, createResp.Body)

	for i := 1; i <= 3; i++ {
		done := make(chan int, 1)
		go func() {
			r := postJSON(t, ts.URL+"/v1/pair/claim", "", ClaimRequest{
				HostID:       "host-proof",
				PairCodeHash: hash,
				DeviceID:     "ios-bad-proof",
				DeviceName:   "iPhone",
				BundleID:     "com.wyq.pipi",
				DevicePubKey: pairTestDevicePub,
				Proof:        pairTestProof,
			})
			closeBody(t, r.Body)
			done <- r.StatusCode
		}()

		pollReq, reqErr := http.NewRequest(http.MethodGet, ts.URL+"/v1/pair/poll?slotId="+created.SlotID, nil)
		if reqErr != nil {
			t.Fatalf("build poll request %d: %v", i, reqErr)
		}
		pollReq.Header.Set("Authorization", "Bearer "+created.RelayHostToken)
		pr, err := http.DefaultClient.Do(pollReq)
		if err != nil {
			t.Fatalf("poll %d: %v", i, err)
		}
		closeBody(t, pr.Body)

		cr := postJSON(t, ts.URL+"/v1/pair/confirm", created.RelayHostToken, ConfirmRequest{
			SlotID:   created.SlotID,
			DeviceID: "ios-bad-proof",
			Approved: false,
		})
		var cbody ConfirmResponse
		if decErr := json.NewDecoder(cr.Body).Decode(&cbody); decErr != nil {
			t.Fatalf("decode confirm body: %v", decErr)
		}
		closeBody(t, cr.Body)

		if status := <-done; status != http.StatusForbidden {
			t.Fatalf("reject %d: expected claim status 403, got %d", i, status)
		}
		wantDestroyed := i == 3
		if cbody.Destroyed != wantDestroyed {
			t.Fatalf("reject %d: expected destroyed=%v, got %v", i, wantDestroyed, cbody.Destroyed)
		}
	}
}
