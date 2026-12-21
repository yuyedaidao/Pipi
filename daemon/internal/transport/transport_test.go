package transport

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestRelayClientHTTPAndWS(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(HealthzResponse{
			OK:          true,
			Version:     "0.1.0-test",
			APNsEnabled: true,
			TS:          123456,
		}); err != nil {
			t.Errorf("encode healthz: %v", err)
		}
	})
	mux.HandleFunc("POST /v1/devices/revoke", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok-1" {
			w.WriteHeader(http.StatusUnauthorized)
			if err := json.NewEncoder(w).Encode(map[string]string{"code": "UNAUTHORIZED", "message": "bad token"}); err != nil {
				t.Errorf("encode err: %v", err)
			}
			return
		}
		w.WriteHeader(http.StatusOK)
		if err := json.NewEncoder(w).Encode(map[string]any{"ok": true}); err != nil {
			t.Errorf("encode ok: %v", err)
		}
	})
	mux.HandleFunc("GET /v1/ws", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok-1" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Errorf("accept ws: %v", err)
			return
		}
		defer func() {
			if closeErr := ws.CloseNow(); closeErr != nil {
				return
			}
		}()
		msgType, data, err := ws.Read(r.Context())
		if err != nil {
			return
		}
		if err := ws.Write(r.Context(), msgType, data); err != nil {
			t.Errorf("echo ws: %v", err)
		}
	})

	ts := httptest.NewServer(mux)
	defer ts.Close()

	client, err := NewRelayClient(ts.URL, ts.Client())
	if err != nil {
		t.Fatalf("NewRelayClient: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	hz, err := client.Healthz(ctx)
	if err != nil || !hz.OK || hz.Version != "0.1.0-test" {
		t.Fatalf("unexpected healthz: %+v err=%v", hz, err)
	}

	if err := client.RevokeDevice(ctx, "dev-1", "tok-1"); err != nil {
		t.Fatalf("RevokeDevice valid: %v", err)
	}
	err = client.RevokeDevice(ctx, "dev-1", "bad-tok")
	var apiErr *RelayAPIError
	if !errors.As(err, &apiErr) || apiErr.Code != "UNAUTHORIZED" {
		t.Fatalf("expected RelayAPIError UNAUTHORIZED, got %v", err)
	}

	// 验证出站 WS 帧收发。
	wsConn, err := client.DialWS(ctx, "tok-1")
	if err != nil {
		t.Fatalf("DialWS: %v", err)
	}
	defer func() {
		if closeErr := wsConn.Close("done"); closeErr != nil {
			return
		}
	}()

	env := protocol.OuterE2EEEnvelope{
		V:          1,
		Kind:       protocol.OuterKindE2EE,
		From:       "host-1",
		To:         "dev-1",
		Epoch:      1,
		Counter:    1,
		Ciphertext: "YWJjZA",
	}
	if err := wsConn.SendEnvelope(ctx, env); err != nil {
		t.Fatalf("SendEnvelope: %v", err)
	}
	raw, err := wsConn.ReadRawFrame(ctx)
	if err != nil {
		t.Fatalf("ReadRawFrame: %v", err)
	}
	var got protocol.OuterE2EEEnvelope
	if err := json.Unmarshal(raw, &got); err != nil || got != env {
		t.Fatalf("expected echoed envelope %+v, got %+v err=%v", env, got, err)
	}
}
