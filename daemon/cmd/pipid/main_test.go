package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

func TestRunVersion(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"version"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("expected exit code 0, got %d (stderr=%q)", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), "pipid ") {
		t.Fatalf("unexpected version output: %q", stdout.String())
	}
}

func TestRunHelp(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"help"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("expected exit code 0, got %d", code)
	}
	if !strings.Contains(stdout.String(), "Usage: pipid") {
		t.Fatalf("unexpected help output: %q", stdout.String())
	}
}

func TestRunUnknownCommand(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"nonexistent"}, &stdout, &stderr)
	if code != 2 {
		t.Fatalf("expected exit code 2, got %d", code)
	}
	if !strings.Contains(stderr.String(), "unknown subcommand") {
		t.Fatalf("expected unknown subcommand message, got %q", stderr.String())
	}
}

func TestCLIPairDevicesAndDoctorEndToEnd(t *testing.T) {
	// 1. 准备测试目录与可执行假 pi/plannotator 二进制。
	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.toml")
	fakePi := filepath.Join(tmpDir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o700); err != nil {
		t.Fatalf("write fake pi: %v", err)
	}

	// 生成模拟 iPhone 端密钥对。
	iphoneKP, err := crypto.GenerateKeyPair()
	if err != nil {
		t.Fatalf("generate iphone kp: %v", err)
	}

	// 2. 启动内存模拟 pipi-relay，验证 pair -> devices list/revoke -> doctor 全闭环。
	var (
		mu             sync.Mutex
		revokedOnRelay string
		confirmed      bool
		mintedHostTok  = "ppr_h_mock_relay_host_token_xyz"
	)

	// 提前预置 config.toml，以便测试能从 stdout 读取或用真实 pairCode 构造合法 proof。
	cfg, hostKP, err := config.LoadOrInit(cfgPath)
	if err != nil {
		t.Fatalf("LoadOrInit: %v", err)
	}
	cfg.Paths.PiBinary = fakePi
	cfg.Paths.AllowedRoots = []string{tmpDir}

	// 用带自定义 HTTP 处理器的 httptest.Server 模拟中继。
	var capturedPairCodeHash string
	var createdSlotID = "pair_slot_e2e"
	var claimProofCh = make(chan string, 1)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		if encErr := json.NewEncoder(w).Encode(transport.HealthzResponse{
			OK:          true,
			Version:     "0.1.0-test",
			APNsEnabled: true,
			TS:          time.Now().UnixMilli(),
		}); encErr != nil {
			t.Errorf("encode healthz: %v", encErr)
		}
	})
	mux.HandleFunc("POST /v1/pair/create", func(w http.ResponseWriter, r *http.Request) {
		var req transport.CreatePairRequest
		if decErr := json.NewDecoder(r.Body).Decode(&req); decErr != nil {
			t.Errorf("decode pair create: %v", decErr)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		mu.Lock()
		capturedPairCodeHash = req.PairCodeHash
		mu.Unlock()
		w.WriteHeader(http.StatusCreated)
		if encErr := json.NewEncoder(w).Encode(transport.CreatePairResponse{
			SlotID:         createdSlotID,
			HostID:         req.HostID,
			ExpiresAt:      time.Now().Add(5 * time.Minute).UnixMilli(),
			RelayHostToken: mintedHostTok,
		}); encErr != nil {
			t.Errorf("encode pair create: %v", encErr)
		}
	})
	mux.HandleFunc("GET /v1/pair/poll", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+mintedHostTok {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		proof := <-claimProofCh
		if encErr := json.NewEncoder(w).Encode(transport.PollPairResponse{
			Status:    "claimed",
			SlotID:    createdSlotID,
			ExpiresAt: time.Now().Add(5 * time.Minute).UnixMilli(),
			Claim: &transport.PairClaimView{
				DeviceID:     "ios-e2e-1",
				DeviceName:   "iPhone 16 Pro",
				BundleID:     "com.wyq.pipi",
				DevicePubKey: iphoneKP.PublicKeyBase64URL(),
				Proof:        proof,
				ClaimedAt:    time.Now().UnixMilli(),
			},
		}); encErr != nil {
			t.Errorf("encode poll: %v", encErr)
		}
	})
	mux.HandleFunc("POST /v1/pair/confirm", func(w http.ResponseWriter, r *http.Request) {
		var req transport.ConfirmPairRequest
		if decErr := json.NewDecoder(r.Body).Decode(&req); decErr != nil {
			t.Errorf("decode confirm: %v", decErr)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if req.Approved {
			mu.Lock()
			confirmed = true
			mu.Unlock()
		}
		if encErr := json.NewEncoder(w).Encode(transport.ConfirmPairResponse{
			OK:       true,
			HostID:   cfg.Host.ID,
			DeviceID: req.DeviceID,
		}); encErr != nil {
			t.Errorf("encode confirm: %v", encErr)
		}
	})
	mux.HandleFunc("POST /v1/devices/revoke", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			DeviceID string `json:"deviceId"`
		}
		if decErr := json.NewDecoder(r.Body).Decode(&req); decErr != nil {
			t.Errorf("decode revoke: %v", decErr)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		mu.Lock()
		revokedOnRelay = req.DeviceID
		mu.Unlock()
		if encErr := json.NewEncoder(w).Encode(map[string]any{"ok": true}); encErr != nil {
			t.Errorf("encode revoke: %v", encErr)
		}
	})

	relayTS := httptest.NewServer(mux)
	defer relayTS.Close()

	cfg.Relay.URL = relayTS.URL
	if err := config.SaveConfig(cfgPath, cfg); err != nil {
		t.Fatalf("save test config: %v", err)
	}

	// 3. 测试 waitAndCompletePair 完整 E2EE 握手（使用已知 pairCode 模拟真实 iPhone 扫码计算 proof）。
	pairCode, err := crypto.GeneratePairCode()
	if err != nil {
		t.Fatalf("generate pairCode: %v", err)
	}
	proof, err := crypto.ComputePairingProof(pairCode, cfg.Host.ID, "ios-e2e-1", iphoneKP.PublicKeyBase64URL())
	if err != nil {
		t.Fatalf("compute proof: %v", err)
	}
	claimProofCh <- proof

	client, err := transport.NewRelayClient(relayTS.URL, relayTS.Client())
	if err != nil {
		t.Fatalf("new relay client: %v", err)
	}
	pairCodeHash, err := crypto.HashPairCode(pairCode)
	if err != nil {
		t.Fatalf("hash pairCode: %v", err)
	}
	slotResp, err := client.CreatePairSlot(context.Background(), transport.CreatePairRequest{
		HostID:       cfg.Host.ID,
		HostName:     cfg.Host.Name,
		OS:           "darwin",
		HostPubKey:   hostKP.PublicKeyBase64URL(),
		PairCodeHash: pairCodeHash,
	}, "")
	if err != nil {
		t.Fatalf("CreatePairSlot: %v", err)
	}
	if err := config.SaveRelayToken(cfg.Relay.TokenPath, slotResp.RelayHostToken); err != nil {
		t.Fatalf("SaveRelayToken: %v", err)
	}

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	var pairOut, pairErr bytes.Buffer
	testLogger := slog.New(slog.NewTextHandler(io.Discard, nil))
	code := waitAndCompletePair(
		context.Background(),
		client,
		st,
		cfg,
		hostKP,
		pairCode,
		slotResp.SlotID,
		slotResp.RelayHostToken,
		testLogger,
		&pairOut,
		&pairErr,
	)
	if closeErr := st.Close(); closeErr != nil {
		t.Fatalf("close store: %v", closeErr)
	}
	if code != 0 || !strings.Contains(pairOut.String(), "Paired successfully") {
		t.Fatalf("waitAndCompletePair failed: code=%d stdout=%q stderr=%q", code, pairOut.String(), pairErr.String())
	}

	mu.Lock()
	if !confirmed || capturedPairCodeHash != pairCodeHash {
		mu.Unlock()
		t.Fatalf("expected relay confirm=true and matching pairCodeHash")
	}
	mu.Unlock()

	// 验证两端派生的 E2EE 密钥一致（模拟 iPhone 加密，宿主机从 SQLite 恢复密钥解密）。
	stCheck, err := store.Open(cfg.DBPath())
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	devRec, err := stCheck.GetPairedDevice(context.Background(), "ios-e2e-1")
	if err != nil {
		t.Fatalf("get paired device: %v", err)
	}
	if closeErr := stCheck.Close(); closeErr != nil {
		t.Fatalf("close store check: %v", closeErr)
	}
	hostKeys, err := devRec.SessionKeys()
	if err != nil {
		t.Fatalf("host SessionKeys: %v", err)
	}
	iphoneKeys, err := crypto.DeriveSessionKeys(iphoneKP.PrivateKey(), hostKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("iphone DeriveSessionKeys: %v", err)
	}
	if hostKeys != iphoneKeys {
		t.Fatal("derived E2EE session keys mismatch between host SQLite and iPhone")
	}

	// 4. 测试 `pipid doctor` 全绿自检。
	var docOut, docErr bytes.Buffer
	docCode := run([]string{"doctor", "--config", cfgPath}, &docOut, &docErr)
	if docCode != 0 || !strings.Contains(docOut.String(), "Doctor passed") {
		t.Fatalf("doctor failed: code=%d stdout=%q stderr=%q", docCode, docOut.String(), docErr.String())
	}
	if strings.Contains(docOut.String(), mintedHostTok) {
		t.Fatalf("doctor leaked relayHostToken: %s", docOut.String())
	}

	// 5. 测试 `pipid devices list` 与 `pipid devices revoke`。
	var listOut, listErr bytes.Buffer
	if c := run([]string{"devices", "list", "--config", cfgPath}, &listOut, &listErr); c != 0 || !strings.Contains(listOut.String(), "ios-e2e-1") {
		t.Fatalf("devices list failed: code=%d out=%q err=%q", c, listOut.String(), listErr.String())
	}

	var revOut, revErr bytes.Buffer
	if c := run([]string{"devices", "revoke", "--config", cfgPath, "ios-e2e-1"}, &revOut, &revErr); c != 0 || !strings.Contains(revOut.String(), "relaySynced=true") {
		t.Fatalf("devices revoke failed: code=%d out=%q err=%q", c, revOut.String(), revErr.String())
	}
	mu.Lock()
	if revokedOnRelay != "ios-e2e-1" {
		mu.Unlock()
		t.Fatalf("expected relay revoke for ios-e2e-1, got %q", revokedOnRelay)
	}
	mu.Unlock()

	// 吊销后默认 list 不再展示，--all 展示为 revoked。
	var listAfter, listAfterErr bytes.Buffer
	if c := run([]string{"devices", "list", "--config", cfgPath, "--all"}, &listAfter, &listAfterErr); c != 0 || !strings.Contains(listAfter.String(), "revoked") {
		t.Fatalf("devices list --all failed: code=%d out=%q err=%q", c, listAfter.String(), listAfterErr.String())
	}
}
