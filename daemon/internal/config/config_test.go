package config

import (
	"bytes"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadOrInitAndStrict0600Permissions(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config.toml")

	// 首次运行自动初始化 config.toml 与 host.key（均 0600）。
	cfg1, kp1, err := LoadOrInit(cfgPath)
	if err != nil {
		t.Fatalf("LoadOrInit first time: %v", err)
	}
	if cfg1.Host.ID == "" || kp1.PublicKeyBase64URL() == "" {
		t.Fatalf("expected non-empty hostId and hostPubKey")
	}
	for _, p := range []string{cfgPath, cfg1.Host.KeyPath} {
		if permErr := CheckPrivateFilePerms(p); permErr != nil {
			t.Fatalf("expected 0600 on %s: %v", p, permErr)
		}
	}

	// 二次加载复用同一 hostId 与静态 X25519 公钥。
	cfg2, kp2, err := LoadOrInit(cfgPath)
	if err != nil {
		t.Fatalf("LoadOrInit second time: %v", err)
	}
	if cfg2.Host.ID != cfg1.Host.ID || kp2.PublicKeyBase64URL() != kp1.PublicKeyBase64URL() {
		t.Fatal("expected stable hostId and hostPubKey across reloads")
	}

	// 放宽 config.toml 权限至 0644 必须报错拒绝。
	if err = os.Chmod(cfgPath, 0o644); err != nil {
		t.Fatalf("chmod 0644: %v", err)
	}
	if _, _, opErr := LoadOrInit(cfgPath); opErr == nil {
		t.Fatal("expected error for 0644 config.toml")
	}
	if err = os.Chmod(cfgPath, 0o600); err != nil {
		t.Fatalf("restore 0600: %v", err)
	}

	// 放宽 host.key 权限至 0644 必须报错拒绝。
	if err = os.Chmod(cfg1.Host.KeyPath, 0o644); err != nil {
		t.Fatalf("chmod key 0644: %v", err)
	}
	if _, _, opErr := LoadOrInit(cfgPath); opErr == nil {
		t.Fatal("expected error for 0644 host.key")
	}

	// RelayToken 0600 读写与权限校验。
	if err = SaveRelayToken(cfg1.Relay.TokenPath, "ppr_h_secret_token_value"); err != nil {
		t.Fatalf("SaveRelayToken: %v", err)
	}
	tok, err := LoadRelayToken(cfg1.Relay.TokenPath)
	if err != nil || tok != "ppr_h_secret_token_value" {
		t.Fatalf("LoadRelayToken: got %q err=%v", tok, err)
	}
	if err = os.Chmod(cfg1.Relay.TokenPath, 0o644); err != nil {
		t.Fatalf("chmod token 0644: %v", err)
	}
	if _, loadErr := LoadRelayToken(cfg1.Relay.TokenPath); loadErr == nil {
		t.Fatal("expected error for 0644 relay.token")
	}

	// BridgeSecret 0600 自动生成、幂等复用与权限校验。
	secret1, err := LoadOrGenerateBridgeSecret(cfg1.Bridge.SecretPath)
	if err != nil || len(secret1) != 64 {
		t.Fatalf("LoadOrGenerateBridgeSecret first time: len=%d err=%v", len(secret1), err)
	}
	if permErr := CheckPrivateFilePerms(cfg1.Bridge.SecretPath); permErr != nil {
		t.Fatalf("expected 0600 on bridge.secret: %v", permErr)
	}
	secret2, err := LoadOrGenerateBridgeSecret(cfg1.Bridge.SecretPath)
	if err != nil || secret2 != secret1 {
		t.Fatalf("expected stable bridge secret across reloads, got %q != %q err=%v", secret2, secret1, err)
	}
	if err = os.Chmod(cfg1.Bridge.SecretPath, 0o644); err != nil {
		t.Fatalf("chmod bridge.secret 0644: %v", err)
	}
	if _, err := LoadOrGenerateBridgeSecret(cfg1.Bridge.SecretPath); err == nil {
		t.Fatal("expected error for 0644 bridge.secret")
	}
}

func TestRedactingHandlerScrubsTokensAndPairCodes(t *testing.T) {
	var buf bytes.Buffer
	secretToken := "ppr_h_super_secret_host_token_12345"
	secretPairCode := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	redactor := NewRedactingHandler(
		slog.NewJSONHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug}),
		secretToken,
	)
	redactor.AddSecret(secretPairCode)
	logger := slog.New(redactor)

	logger.Info("pairing with "+secretPairCode,
		"relayHostToken", secretToken,
		"pairCode", secretPairCode,
		"rawMsg", "bearer "+secretToken,
		"err", errors.New("failed using "+secretPairCode),
	)

	out := buf.String()
	for _, secret := range []string{secretToken, secretPairCode} {
		if strings.Contains(out, secret) {
			t.Fatalf("secret leaked into redacted log: %s", out)
		}
	}
	if !strings.Contains(out, "[REDACTED]") {
		t.Fatalf("expected [REDACTED] markers in log output: %s", out)
	}
}
