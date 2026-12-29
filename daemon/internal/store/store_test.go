package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
)

func TestStoreAllTablesAndCryptoEpochIntegration(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "data", "pipid.db")

	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("open daemon store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	info, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("stat db: %v", err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("expected 0600 db perms, got %04o", info.Mode().Perm())
	}

	// 1. 生成真实 X25519 密钥对并派生双向 SessionKeys，持久化至 paired_devices。
	hostKP, err := crypto.GenerateKeyPair()
	if err != nil {
		t.Fatalf("gen host kp: %v", err)
	}
	devKP, err := crypto.GenerateKeyPair()
	if err != nil {
		t.Fatalf("gen dev kp: %v", err)
	}
	pairCode, err := crypto.GeneratePairCode()
	if err != nil {
		t.Fatalf("gen pairCode: %v", err)
	}
	keys, err := crypto.DeriveSessionKeys(hostKP.PrivateKey(), devKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("derive keys: %v", err)
	}

	if err = st.UpsertPairedDevice(ctx, "ios-1", "iPhone 16 Pro", "com.wyq.pipi", devKP.PublicKeyBase64URL(), keys, 1000); err != nil {
		t.Fatalf("upsert paired device: %v", err)
	}
	dev, err := st.GetPairedDevice(ctx, "ios-1")
	if err != nil {
		t.Fatalf("get paired device: %v", err)
	}
	if strings.Contains(dev.String(), dev.KeyC2HB64) {
		t.Fatalf("PairedDevice.String leaked symmetric key: %s", dev.String())
	}

	// 2. 将 SQLite Store 直接作为 crypto.EpochStore 驱动真实 E2EE 会话与跨重启恢复。
	restoredKeys, err := dev.SessionKeys()
	if err != nil {
		t.Fatalf("restore session keys: %v", err)
	}
	hostSess, err := crypto.NewSession(crypto.SessionConfig{
		Role:               crypto.RoleHost,
		LocalID:            "host-1",
		PeerID:             "ios-1",
		Keys:               restoredKeys,
		PersistedSendEpoch: dev.SendEpoch,
		PersistedRecvEpoch: dev.RecvEpoch,
		Store:              st,
	})
	if err != nil {
		t.Fatalf("new host crypto session: %v", err)
	}
	clientSess, err := crypto.NewSession(crypto.SessionConfig{
		Role:    crypto.RoleClient,
		LocalID: "ios-1",
		PeerID:  "host-1",
		Keys:    keys,
	})
	if err != nil {
		t.Fatalf("new client crypto session: %v", err)
	}

	ep1, err := hostSess.AdvanceSendEpoch(ctx)
	if err != nil || ep1 != 1 {
		t.Fatalf("advance host send epoch: ep=%d err=%v", ep1, err)
	}
	if _, opErr := clientSess.AdvanceSendEpoch(ctx); opErr != nil {
		t.Fatalf("advance client send epoch: %v", opErr)
	}
	frameC2H, err := clientSess.Seal([]byte(`{"v":1,"id":"m1","type":"session.list","ts":1,"payload":{}}`))
	if err != nil {
		t.Fatalf("client seal: %v", err)
	}
	if _, opErr := hostSess.Open(ctx, frameC2H); opErr != nil {
		t.Fatalf("host open: %v", opErr)
	}

	// 验证 send_epoch=1 与 recv_epoch=1 已持久化进 SQLite。
	devAfter, err := st.GetPairedDevice(ctx, "ios-1")
	if err != nil || devAfter.SendEpoch != 1 || devAfter.RecvEpoch != 1 {
		t.Fatalf("expected persisted epochs (1,1), got (%d,%d) err=%v", devAfter.SendEpoch, devAfter.RecvEpoch, err)
	}

	// 吊销设备后，SaveSendEpoch 必须 Fail-Closed 拒绝推进。
	revoked, err := st.RevokePairedDevice(ctx, "ios-1", 2000)
	if err != nil || !revoked {
		t.Fatalf("revoke device: revoked=%v err=%v", revoked, err)
	}
	if err = st.SaveSendEpoch(ctx, "ios-1", 2); err == nil {
		t.Fatal("expected SaveSendEpoch to fail for revoked device")
	}

	// 3. 验证 sessions + session_events 持久化与增量补帧查询。
	if err = st.UpsertSession(ctx, SessionRecord{
		SessionID:   "sess_1",
		Provider:    "pi-rpc",
		Source:      "rpc",
		Mode:        "normal",
		Cwd:         "/tmp/work",
		ProjectName: "Pipi",
		Title:       "Test",
		State:       "running",
		CreatedAt:   1000,
		UpdatedAt:   1000,
	}); err != nil {
		t.Fatalf("upsert session: %v", err)
	}
	for seq := uint64(1); seq <= 3; seq++ {
		if err = st.AppendSessionEvent(ctx, SessionEventRecord{
			SessionID: "sess_1",
			Seq:       seq,
			Kind:      "text_delta",
			DataJSON:  `{"delta":"hi"}`,
			TS:        1000 + int64(seq),
		}); err != nil {
			t.Fatalf("append event %d: %v", seq, err)
		}
	}
	deltaEvents, err := st.ListSessionEventsAfter(ctx, "sess_1", 1, 10)
	if err != nil || len(deltaEvents) != 2 || deltaEvents[0].Seq != 2 || deltaEvents[1].Seq != 3 {
		t.Fatalf("unexpected delta events: %+v err=%v", deltaEvents, err)
	}

	// 3b. 验证按 client_session_key 幂等查询终端桥接会话。
	clientKey := "sha256-terminal-session-key-01"
	if err = st.UpsertSession(ctx, SessionRecord{
		SessionID:        "sess_br_01",
		Provider:         "pi-bridge",
		Source:           "terminal",
		Mode:             "normal",
		Cwd:              "/tmp/term-work",
		ProjectName:      "TermProj",
		Title:            "Terminal Session",
		State:            "idle",
		LatestSeq:        7,
		ClientSessionKey: &clientKey,
		CreatedAt:        1100,
		UpdatedAt:        1200,
	}); err != nil {
		t.Fatalf("upsert terminal session: %v", err)
	}
	gotByKey, err := st.GetSessionByClientKey(ctx, clientKey)
	if err != nil {
		t.Fatalf("GetSessionByClientKey: %v", err)
	}
	if gotByKey.SessionID != "sess_br_01" || gotByKey.LatestSeq != 7 || gotByKey.Source != "terminal" {
		t.Fatalf("unexpected terminal session lookup: %+v", gotByKey)
	}
	if _, lookupErr := st.GetSessionByClientKey(ctx, "nonexistent-key"); !errors.Is(lookupErr, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for unknown client key, got %v", lookupErr)
	}

	// 4. 验证 push_dedup 去重窗口。
	ok1, err := st.CheckAndRecordPushDedup(ctx, "key-1", 5000, 30000)
	if err != nil || !ok1 {
		t.Fatalf("expected first push_dedup allowed, got %v err=%v", ok1, err)
	}
	ok2, err := st.CheckAndRecordPushDedup(ctx, "key-1", 10000, 30000)
	if err != nil || ok2 {
		t.Fatalf("expected second push_dedup blocked within ttl, got %v err=%v", ok2, err)
	}
	ok3, err := st.CheckAndRecordPushDedup(ctx, "key-1", 40000, 30000)
	if err != nil || !ok3 {
		t.Fatalf("expected third push_dedup allowed after ttl, got %v err=%v", ok3, err)
	}

	// 5. 验证 audit_logs 写入与倒序读取。
	if err = st.AppendAuditLog(ctx, AuditLogEntry{
		TS:     3000,
		Actor:  "cli",
		Action: "device_revoke",
		Target: "ios-1",
		Result: "ok",
	}); err != nil {
		t.Fatalf("append audit log: %v", err)
	}
	logs, err := st.ListAuditLogs(ctx, 10)
	if err != nil || len(logs) != 1 || logs[0].Action != "device_revoke" {
		t.Fatalf("unexpected audit logs: %+v err=%v", logs, err)
	}
}

func TestListSessionEventsBeforePaginationAndGetSessionByID(t *testing.T) {
	ctx := context.Background()
	st, err := Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close store: %v", closeErr)
		}
	}()

	if _, lookupErr := st.GetSessionByID(ctx, "missing"); !errors.Is(lookupErr, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing session, got %v", lookupErr)
	}

	if err = st.UpsertSession(ctx, SessionRecord{
		SessionID:   "sess_page",
		Provider:    "pi-rpc",
		Source:      "rpc",
		Mode:        "plan_only",
		Cwd:         "/tmp/page",
		ProjectName: "PageProj",
		Title:       "Pagination",
		State:       "idle",
		CreatedAt:   1000,
		UpdatedAt:   1000,
	}); err != nil {
		t.Fatalf("upsert session: %v", err)
	}

	gotSess, err := st.GetSessionByID(ctx, "sess_page")
	if err != nil || gotSess.Mode != "plan_only" {
		t.Fatalf("GetSessionByID mismatch: %+v err=%v", gotSess, err)
	}

	// 空会话返回空切片与 hasMore=false。
	emptyEvents, emptyMore, err := st.ListSessionEventsBefore(ctx, "sess_page", 0, 50)
	if err != nil || len(emptyEvents) != 0 || emptyMore {
		t.Fatalf("expected empty page, got len=%d hasMore=%v err=%v", len(emptyEvents), emptyMore, err)
	}

	// 写入 12 条事件（seq 1..12）。
	for seq := uint64(1); seq <= 12; seq++ {
		if err = st.AppendSessionEvent(ctx, SessionEventRecord{
			SessionID: "sess_page",
			Seq:       seq,
			Kind:      "text_delta",
			DataJSON:  `{"delta":"x"}`,
			TS:        2000 + int64(seq),
		}); err != nil {
			t.Fatalf("append event %d: %v", seq, err)
		}
	}

	// 第 1 页：beforeSeq=0, limit=5 -> [8..12], hasMore=true。
	p1, more1, err := st.ListSessionEventsBefore(ctx, "sess_page", 0, 5)
	if err != nil || !more1 || len(p1) != 5 || p1[0].Seq != 8 || p1[4].Seq != 12 {
		t.Fatalf("unexpected page 1: len=%d more=%v first=%d last=%d err=%v", len(p1), more1, seqAt(p1, 0), seqAt(p1, len(p1)-1), err)
	}

	// 第 2 页：beforeSeq=8, limit=5 -> [3..7], hasMore=true。
	p2, more2, err := st.ListSessionEventsBefore(ctx, "sess_page", p1[0].Seq, 5)
	if err != nil || !more2 || len(p2) != 5 || p2[0].Seq != 3 || p2[4].Seq != 7 {
		t.Fatalf("unexpected page 2: len=%d more=%v first=%d last=%d err=%v", len(p2), more2, seqAt(p2, 0), seqAt(p2, len(p2)-1), err)
	}

	// 第 3 页：beforeSeq=3, limit=5 -> [1..2], hasMore=false。
	p3, more3, err := st.ListSessionEventsBefore(ctx, "sess_page", p2[0].Seq, 5)
	if err != nil || more3 || len(p3) != 2 || p3[0].Seq != 1 || p3[1].Seq != 2 {
		t.Fatalf("unexpected page 3: len=%d more=%v first=%d last=%d err=%v", len(p3), more3, seqAt(p3, 0), seqAt(p3, len(p3)-1), err)
	}

	// limit<=0 自动回落默认 50，limit>200 封顶 200。
	allEvents, allMore, err := st.ListSessionEventsBefore(ctx, "sess_page", 0, 0)
	if err != nil || allMore || len(allEvents) != 12 {
		t.Fatalf("expected default limit=50 to return all 12 events, got len=%d more=%v err=%v", len(allEvents), allMore, err)
	}
	clampedEvents, clampedMore, err := st.ListSessionEventsBefore(ctx, "sess_page", 0, 999)
	if err != nil || clampedMore || len(clampedEvents) != 12 {
		t.Fatalf("expected clamped limit=200 to return all 12 events, got len=%d more=%v err=%v", len(clampedEvents), clampedMore, err)
	}
}

func seqAt(list []SessionEventRecord, idx int) uint64 {
	if idx < 0 || idx >= len(list) {
		return 0
	}
	return list[idx].Seq
}

func TestStoreLegacyMigrationPreservesSessionFileAndListsRecent(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "legacy.db")

	// 1. 先创建不含 is_scratchpad / session_file 的旧表结构。
	rawDB, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open legacy raw db: %v", err)
	}
	const legacyDDL = `
CREATE TABLE sessions (
	session_id            TEXT PRIMARY KEY,
	provider              TEXT NOT NULL,
	source                TEXT NOT NULL,
	mode                  TEXT NOT NULL,
	cwd                   TEXT NOT NULL,
	worktree_path         TEXT,
	project_name          TEXT NOT NULL,
	title                 TEXT NOT NULL,
	state                 TEXT NOT NULL,
	model                 TEXT NOT NULL DEFAULT '',
	thinking_level        TEXT NOT NULL DEFAULT '',
	latest_seq            INTEGER NOT NULL DEFAULT 0,
	pending_review_id     TEXT,
	pending_ui_request_id TEXT,
	client_session_key    TEXT UNIQUE,
	created_at            INTEGER NOT NULL,
	updated_at            INTEGER NOT NULL
);`
	if _, err = rawDB.ExecContext(ctx, legacyDDL); err != nil {
		t.Fatalf("create legacy table: %v", err)
	}
	if closeErr := rawDB.Close(); closeErr != nil {
		t.Fatalf("close legacy raw db: %v", closeErr)
	}

	// 2. 使用 store.Open 触发幂等迁移。
	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("open migrated store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close migrated store: %v", closeErr)
		}
	}()

	// 3. UpsertSession 保存 session_file 与 is_scratchpad，后续空值更新不可覆盖丢失。
	if err = st.UpsertSession(ctx, SessionRecord{
		SessionID:    "sess_keep",
		Provider:     "pi-rpc",
		Source:       "rpc",
		Mode:         "normal",
		Cwd:          "/tmp/scratch",
		ProjectName:  "Scratchpad",
		Title:        "Keep",
		State:        "idle",
		IsScratchpad: true,
		SessionFile:  "/tmp/pi/sess_keep.jsonl",
		CreatedAt:    100,
		UpdatedAt:    200,
	}); err != nil {
		t.Fatalf("upsert initial: %v", err)
	}
	if err = st.UpsertSession(ctx, SessionRecord{
		SessionID:   "sess_keep",
		Provider:    "pi-rpc",
		Source:      "rpc",
		Mode:        "normal",
		Cwd:         "/tmp/scratch",
		ProjectName: "Scratchpad",
		Title:       "Keep Updated",
		State:       "closed",
		CreatedAt:   100,
		UpdatedAt:   300,
	}); err != nil {
		t.Fatalf("upsert empty fields: %v", err)
	}
	got, err := st.GetSessionByID(ctx, "sess_keep")
	if err != nil {
		t.Fatalf("GetSessionByID: %v", err)
	}
	if !got.IsScratchpad || got.SessionFile != "/tmp/pi/sess_keep.jsonl" || got.State != "closed" {
		t.Fatalf("expected preserved scratchpad & sessionFile, got %+v", got)
	}

	// 4. ListRecentSessions 按 updated_at DESC, session_id ASC 排序并遵循 limit。
	for i := 1; i <= 5; i++ {
		if err = st.UpsertSession(ctx, SessionRecord{
			SessionID:   fmt.Sprintf("sess_%d", i),
			Provider:    "pi-rpc",
			Source:      "rpc",
			Mode:        "normal",
			Cwd:         "/tmp/work",
			ProjectName: "work",
			Title:       "t",
			State:       "closed",
			CreatedAt:   100,
			UpdatedAt:   int64(1000 + i),
		}); err != nil {
			t.Fatalf("upsert %d: %v", i, err)
		}
	}
	recent, err := st.ListRecentSessions(ctx, 3)
	if err != nil {
		t.Fatalf("ListRecentSessions: %v", err)
	}
	if len(recent) != 3 || recent[0].SessionID != "sess_5" || recent[1].SessionID != "sess_4" || recent[2].SessionID != "sess_3" {
		t.Fatalf("unexpected recent ordering: %+v", recent)
	}
}
