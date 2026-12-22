package push

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

func TestTrigger_StandalonePlannotator_Dedup_RateLimit_AndScrubbing(t *testing.T) {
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
	if err = st.UpsertPairedDevice(context.Background(), "dev-ios-1", "iPhone", "com.wyq.pipi", "pubkey1", keys, 1000); err != nil {
		t.Fatalf("seed device: %v", err)
	}
	if err = st.UpsertPairedDevice(context.Background(), "dev-ios-revoked", "Old", "com.wyq.pipi", "pubkey2", keys, 1001); err != nil {
		t.Fatalf("seed revoked device: %v", err)
	}
	if _, err = st.RevokePairedDevice(context.Background(), "dev-ios-revoked", 1002); err != nil {
		t.Fatalf("revoke device: %v", err)
	}

	var (
		mu       sync.Mutex
		received []protocol.PushNotifyRequest
		lastAuth string
	)
	relayHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/push/notify" || r.Method != http.MethodPost {
			http.NotFound(w, r)
			return
		}
		var req protocol.PushNotifyRequest
		dec := json.NewDecoder(r.Body)
		dec.DisallowUnknownFields()
		if decErr := dec.Decode(&req); decErr != nil {
			http.Error(w, decErr.Error(), http.StatusBadRequest)
			return
		}
		mu.Lock()
		lastAuth = r.Header.Get("Authorization")
		received = append(received, req)
		mu.Unlock()
		if encErr := json.NewEncoder(w).Encode(map[string]any{"sent": 1}); encErr != nil {
			t.Errorf("encode relay push resp: %v", encErr)
		}
	})

	sender, err := NewHTTPRelaySender("https://relay.pipi.example.com", "host-secret-token", &http.Client{
		Transport: handlerRT{h: relayHandler},
	})
	if err != nil {
		t.Fatalf("NewHTTPRelaySender failed: %v", err)
	}

	currentTime := time.UnixMilli(1797600000000)
	trig := NewTrigger(TriggerOptions{
		HostID:            "host-1",
		HostName:          "MacBook\nInjectedLine",
		Sender:            sender,
		DedupStore:        st,
		DeviceLister:      st,
		DedupTTL:          30 * time.Second,
		RateLimitWindow:   time.Minute,
		RateLimitMax:      3,
		LongTaskThreshold: 30 * time.Second,
		Now:               func() time.Time { return currentTime },
	})

	// 1. 独立 Plannotator 审批（sessionId == nil）应成功触发并清洗控制字符，且排除已吊销设备。
	outcome, err := trig.NotifyPlannotatorOpened(context.Background(), "My\tProject\nSecretCode", nil, "pn-501-19441")
	if err != nil || outcome != OutcomeSent {
		t.Fatalf("expected OutcomeSent, got %q err=%v", outcome, err)
	}

	mu.Lock()
	if lastAuth != "Bearer host-secret-token" {
		t.Fatalf("unexpected Authorization header: %q", lastAuth)
	}
	if len(received) != 1 {
		t.Fatalf("expected 1 push request, got %d", len(received))
	}
	req := received[0]
	mu.Unlock()

	if req.Event != EventPlannotatorOpened || req.SessionID != nil || req.ReviewID == nil || *req.ReviewID != "pn-501-19441" {
		t.Fatalf("unexpected standalone push payload: %+v", req)
	}
	if len(req.TargetDeviceIDs) != 1 || req.TargetDeviceIDs[0] != "dev-ios-1" {
		t.Fatalf("expected only active device dev-ios-1, got %v", req.TargetDeviceIDs)
	}
	if strings.ContainsAny(req.HostName, "\n\r\t") || strings.ContainsAny(req.ProjectName, "\n\r\t") {
		t.Fatalf("control characters were not scrubbed: host=%q project=%q", req.HostName, req.ProjectName)
	}

	// 2. 30 秒内同 reviewId 重复触发应被 SQLite push_dedup 拦截。
	currentTime = currentTime.Add(10 * time.Second)
	outcome, err = trig.NotifyPlannotatorOpened(context.Background(), "MyProject", nil, "pn-501-19441")
	if err != nil || outcome != OutcomeDeduped {
		t.Fatalf("expected OutcomeDeduped, got %q err=%v", outcome, err)
	}

	// 3. 短任务正常结束不打扰用户；异常报错无论耗时均发送。
	outcome, err = trig.NotifyTaskFinished(context.Background(), "Pipi", "sess_1", false, 5*time.Second)
	if err != nil || outcome != OutcomeShortTask {
		t.Fatalf("expected OutcomeShortTask, got %q err=%v", outcome, err)
	}
	outcome, err = trig.NotifyTaskFinished(context.Background(), "Pipi", "sess_1", true, 2*time.Second)
	if err != nil || outcome != OutcomeSent {
		t.Fatalf("expected OutcomeSent on task error, got %q err=%v", outcome, err)
	}

	// 4. 触发第 3 次（UI Request），达到限频上限 3 后第 4 次返回 OutcomeRateLimited。
	outcome, err = trig.NotifyUIRequest(context.Background(), "Pipi", "sess_1", "ui_1")
	if err != nil || outcome != OutcomeSent {
		t.Fatalf("expected OutcomeSent for ui_request, got %q err=%v", outcome, err)
	}
	outcome, err = trig.NotifyTaskFinished(context.Background(), "Pipi", "sess_2", false, 45*time.Second)
	if err != nil || outcome != OutcomeRateLimited {
		t.Fatalf("expected OutcomeRateLimited on 4th push in window, got %q err=%v", outcome, err)
	}
}

func TestSanitizeLabel(t *testing.T) {
	t.Parallel()

	long := strings.Repeat("中", 80)
	got := SanitizeLabel(long, "Fallback")
	if len([]rune(got)) != maxScrubbedLabelRunes {
		t.Fatalf("expected 64 runes, got %d", len([]rune(got)))
	}
	if got := SanitizeLabel("\n\r\t", "Fallback"); got != "Fallback" {
		t.Fatalf("expected fallback for control-only label, got %q", got)
	}
}

type handlerRT struct {
	h http.Handler
}

func (rt handlerRT) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.h.ServeHTTP(rec, req)
	resp := rec.Result()
	resp.Request = req
	return resp, nil
}
