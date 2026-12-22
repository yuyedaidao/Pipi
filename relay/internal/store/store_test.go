package store

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	testHostPubKey   = "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo"
	testDevicePubKey = "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08"
)

func TestStoreHostRegistrationAndTokenHashing(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "sub", "relay.db")
	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() {
		if err = st.Close(); err != nil {
			t.Errorf("close store: %v", err)
		}
	}()

	info, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("stat db: %v", err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("expected 0600 db perms, got %04o", info.Mode().Perm())
	}

	// 首次注册签发一次性 hostToken。
	rec, hostToken, err := st.RegisterOrVerifyHost(ctx, "host-1", "MacBook-Pro", "darwin", testHostPubKey, "", 1000)
	if err != nil {
		t.Fatalf("first register host: %v", err)
	}
	if !strings.HasPrefix(hostToken, HostTokenPrefix) || rec.HostID != "host-1" {
		t.Fatalf("unexpected host registration result: rec=%+v tokenPrefix=%q", rec, hostToken[:6])
	}

	// 核查数据库内仅存 SHA-256 哈希，不存明文令牌。
	var storedHash string
	if err = st.db.QueryRowContext(ctx, `SELECT token_hash FROM hosts WHERE host_id = ?`, "host-1").Scan(&storedHash); err != nil {
		t.Fatalf("query token_hash: %v", err)
	}
	if storedHash == hostToken || storedHash != HashToken(hostToken) {
		t.Fatalf("expected stored token_hash to equal sha256(token), got %q", storedHash)
	}

	// 未携带或错误令牌二次注册同一 hostId 必须返回 ErrUnauthorized。
	if _, _, opErr := st.RegisterOrVerifyHost(ctx, "host-1", "Hijack", "darwin", testHostPubKey, "", 2000); !errors.Is(opErr, ErrUnauthorized) {
		t.Fatalf("expected ErrUnauthorized without token, got %v", opErr)
	}
	if _, _, opErr := st.RegisterOrVerifyHost(ctx, "host-1", "Hijack", "darwin", testHostPubKey, "wrong-token", 2000); !errors.Is(opErr, ErrUnauthorized) {
		t.Fatalf("expected ErrUnauthorized with wrong token, got %v", opErr)
	}

	// 携带合法令牌更新元数据成功且不重复签发新令牌。
	updated, mintedAgain, err := st.RegisterOrVerifyHost(ctx, "host-1", "MacBook-Pro-M4", "darwin", testHostPubKey, hostToken, 2500)
	if err != nil {
		t.Fatalf("re-register with valid token: %v", err)
	}
	if mintedAgain != "" || updated.HostName != "MacBook-Pro-M4" {
		t.Fatalf("unexpected updated host: %+v minted=%q", updated, mintedAgain)
	}

	// 更新与读取 lastSeenAt。
	if err = st.UpdateHostLastSeen(ctx, "host-1", 9999); err != nil {
		t.Fatalf("update last seen: %v", err)
	}
	seen, err := st.GetHostLastSeen(ctx, "host-1")
	if err != nil || seen != 9999 {
		t.Fatalf("expected lastSeenAt=9999, got %d (err=%v)", seen, err)
	}
}

func TestStoreMultiHostIsolationAndRevoke(t *testing.T) {
	ctx := context.Background()
	st, err := Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if err = st.Close(); err != nil {
			t.Errorf("close store: %v", err)
		}
	}()

	_, _, err = st.RegisterOrVerifyHost(ctx, "host-mac", "Mac", "darwin", testHostPubKey, "", 1000)
	if err != nil {
		t.Fatalf("register host-mac: %v", err)
	}
	_, _, err = st.RegisterOrVerifyHost(ctx, "host-linux", "Linux", "linux", testHostPubKey, "", 1000)
	if err != nil {
		t.Fatalf("register host-linux: %v", err)
	}

	// 同一台 iPhone 同时配对 Mac 与 Linux，获得彼此隔离的独立设备令牌。
	devTokMac, err := st.UpsertPairedDevice(ctx, "host-mac", "ios-1", "iPhone", "com.wyq.pipi", testDevicePubKey, 1100)
	if err != nil {
		t.Fatalf("pair mac: %v", err)
	}
	devTokLinux, err := st.UpsertPairedDevice(ctx, "host-linux", "ios-1", "iPhone", "com.wyq.pipi", testDevicePubKey, 1100)
	if err != nil {
		t.Fatalf("pair linux: %v", err)
	}
	if devTokMac == devTokLinux {
		t.Fatal("expected distinct relayDeviceTokens per host")
	}

	// 为两台主机注册 APNs Token。
	for _, hostID := range []string{"host-mac", "host-linux"} {
		if err = st.UpsertPushRegistration(ctx, PushRegistration{
			HostID:      hostID,
			DeviceID:    "ios-1",
			DeviceToken: "deadbeefdeadbeefdeadbeefdeadbeef",
			BundleID:    "com.wyq.pipi",
			APNsEnv:     "sandbox",
			UpdatedAt:   1200,
		}); err != nil {
			t.Fatalf("upsert push for %s: %v", hostID, err)
		}
	}

	// 仅在 host-mac 吊销 ios-1：host-mac 令牌与推送记录失效，host-linux 完全不受影响。
	revoked, err := st.RevokeDevice(ctx, "host-mac", "ios-1", 1300)
	if err != nil || !revoked {
		t.Fatalf("revoke mac device: revoked=%v err=%v", revoked, err)
	}
	if _, opErr := st.AuthenticateToken(ctx, devTokMac); !errors.Is(opErr, ErrUnauthorized) {
		t.Fatalf("expected revoked mac token to fail auth, got %v", opErr)
	}
	regsMac, err := st.GetPushRegistrations(ctx, "host-mac", []string{"ios-1"})
	if err != nil || len(regsMac) != 0 {
		t.Fatalf("expected 0 push registrations on revoked mac, got %d (err=%v)", len(regsMac), err)
	}

	identLinux, err := st.AuthenticateToken(ctx, devTokLinux)
	if err != nil || identLinux.Role != RoleDevice || identLinux.HostID != "host-linux" || identLinux.DeviceID != "ios-1" {
		t.Fatalf("expected linux token to remain valid, got %+v err=%v", identLinux, err)
	}
	regsLinux, err := st.GetPushRegistrations(ctx, "host-linux", []string{"ios-1"})
	if err != nil || len(regsLinux) != 1 {
		t.Fatalf("expected 1 push registration on linux, got %d (err=%v)", len(regsLinux), err)
	}
}
