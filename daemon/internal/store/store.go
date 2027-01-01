// Package store 提供 pipid 宿主机守护进程的纯 Go SQLite 持久化层（modernc.org/sqlite，CGO_ENABLED=0）。
//
// 持久化表（对齐 docs/architecture.md §4.3 与 M1-04 DoD）：
//   - paired_devices：已配对设备公钥、派生双向会话密钥及持久化 send_epoch / recv_epoch（实现 crypto.EpochStore）；
//   - sessions：托管与终端桥接会话元数据及最新 seq 游标；
//   - session_events：近期标准化事件热表，支撑断线 lastSeq 增量补帧与向上分页拉取；
//   - push_dedup：本地推送去重与限频记录表；
//   - audit_logs：关键远程操作审计日志表。
package store

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	// 注册纯 Go SQLite 驱动（无需 CGO）。
	_ "modernc.org/sqlite"

	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
)

// 编译期断言：Store 必须完整实现 M1-02 定义的 crypto.EpochStore 接口。
var _ crypto.EpochStore = (*Store)(nil)

// 标准存储层错误定义。
var (
	ErrNotFound     = errors.New("store: record not found")
	ErrInvalidInput = errors.New("store: invalid input")
)

// PairedDevice 表示宿主机已配对的单个 iOS 设备及其持久化 E2EE 状态。
type PairedDevice struct {
	DeviceID     string
	DeviceName   string
	BundleID     string
	DevicePubKey string
	KeyC2HB64    string
	KeyH2CB64    string
	SendEpoch    uint32
	RecvEpoch    uint32
	Revoked      bool
	PairedAt     int64
	UpdatedAt    int64
}

// String 返回脱敏摘要，杜绝日志打印对称会话密钥。
func (d PairedDevice) String() string {
	return fmt.Sprintf("PairedDevice{id=%s name=%q sendEpoch=%d recvEpoch=%d revoked=%v keys=[REDACTED]}",
		d.DeviceID, d.DeviceName, d.SendEpoch, d.RecvEpoch, d.Revoked)
}

// SessionKeys 将持久化存储的 Base64URL 双向密钥还原为 crypto.SessionKeys。
func (d PairedDevice) SessionKeys() (crypto.SessionKeys, error) {
	c2h, err := base64.RawURLEncoding.DecodeString(d.KeyC2HB64)
	if err != nil {
		return crypto.SessionKeys{}, fmt.Errorf("decode key_c2h: %w", err)
	}
	h2c, err := base64.RawURLEncoding.DecodeString(d.KeyH2CB64)
	if err != nil {
		return crypto.SessionKeys{}, fmt.Errorf("decode key_h2c: %w", err)
	}
	if len(c2h) != crypto.KeySize || len(h2c) != crypto.KeySize {
		return crypto.SessionKeys{}, fmt.Errorf("invalid persisted session key length (%d, %d)", len(c2h), len(h2c))
	}
	var keys crypto.SessionKeys
	copy(keys.KeyC2H[:], c2h)
	copy(keys.KeyH2C[:], h2c)
	clear(c2h)
	clear(h2c)
	return keys, nil
}

// SessionRecord 表示 sessions 表中的会话持久化元数据。
type SessionRecord struct {
	SessionID          string
	Provider           string
	Source             string
	Mode               string
	Cwd                string
	WorktreePath       *string
	ProjectName        string
	Title              string
	State              string
	Model              string
	ThinkingLevel      string
	LatestSeq          uint64
	PendingReviewID    *string
	PendingUIRequestID *string
	ClientSessionKey   *string
	IsScratchpad       bool
	SessionFile        string
	CreatedAt          int64
	UpdatedAt          int64
}

// SessionEventRecord 表示 session_events 表中的单条标准化事件。
type SessionEventRecord struct {
	SessionID string
	Seq       uint64
	Kind      string
	TurnID    string
	DataJSON  string
	TS        int64
}

// AuditLogEntry 表示 audit_logs 表中的一条安全审计记录。
type AuditLogEntry struct {
	ID     int64
	TS     int64
	Actor  string
	Action string
	Target string
	Result string
	Detail string
}

// Store 封装 pipid 的 SQLite 数据库句柄。
type Store struct {
	db *sql.DB
}

// Open 打开或初始化 pipid SQLite 数据库（传入 ":memory:" 可用于单元测试）。
func Open(dbPath string) (*Store, error) {
	if strings.TrimSpace(dbPath) == "" {
		return nil, fmt.Errorf("%w: dbPath is required", ErrInvalidInput)
	}
	isMemory := dbPath == ":memory:" || strings.HasPrefix(dbPath, "file::memory:")
	if !isMemory {
		if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
			return nil, fmt.Errorf("create daemon data dir: %w", err)
		}
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite %q: %w", dbPath, err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	s := &Store{db: db}
	if err := s.initSchema(isMemory); err != nil {
		if closeErr := db.Close(); closeErr != nil {
			return nil, fmt.Errorf("%w (close db: %w)", err, closeErr)
		}
		return nil, err
	}
	if err := s.ensureSessionColumns(); err != nil {
		if closeErr := db.Close(); closeErr != nil {
			return nil, fmt.Errorf("%w (close db: %w)", err, closeErr)
		}
		return nil, err
	}
	if !isMemory {
		if err := os.Chmod(dbPath, 0o600); err != nil && !os.IsNotExist(err) {
			if closeErr := db.Close(); closeErr != nil {
				return nil, fmt.Errorf("chmod sqlite db: %w (close db: %w)", err, closeErr)
			}
			return nil, fmt.Errorf("chmod sqlite db: %w", err)
		}
	}
	return s, nil
}

// Close 关闭底层 SQLite 连接。
func (s *Store) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
}

// Ping 执行 SQLite 健康探针（供 pipid doctor 使用）。
func (s *Store) Ping(ctx context.Context) error {
	if s == nil || s.db == nil {
		return errors.New("store is closed")
	}
	return s.db.PingContext(ctx)
}

func (s *Store) initSchema(isMemory bool) error {
	pragmas := []string{
		"PRAGMA foreign_keys = ON;",
		"PRAGMA busy_timeout = 5000;",
	}
	if !isMemory {
		pragmas = append(pragmas, "PRAGMA journal_mode = WAL;")
	}
	for _, stmt := range pragmas {
		if _, err := s.db.Exec(stmt); err != nil {
			return fmt.Errorf("apply pragma %q: %w", stmt, err)
		}
	}

	const schema = `
CREATE TABLE IF NOT EXISTS paired_devices (
	device_id      TEXT PRIMARY KEY,
	device_name    TEXT NOT NULL,
	bundle_id      TEXT NOT NULL,
	device_pub_key TEXT NOT NULL,
	key_c2h_b64    TEXT NOT NULL,
	key_h2c_b64    TEXT NOT NULL,
	send_epoch     INTEGER NOT NULL DEFAULT 0,
	recv_epoch     INTEGER NOT NULL DEFAULT 0,
	revoked        INTEGER NOT NULL DEFAULT 0,
	paired_at      INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sessions (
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
	is_scratchpad         INTEGER NOT NULL DEFAULT 0,
	session_file          TEXT NOT NULL DEFAULT '',
	created_at            INTEGER NOT NULL,
	updated_at            INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS session_events (
	session_id TEXT NOT NULL,
	seq        INTEGER NOT NULL,
	kind       TEXT NOT NULL,
	turn_id    TEXT NOT NULL DEFAULT '',
	data_json  TEXT NOT NULL,
	ts         INTEGER NOT NULL,
	PRIMARY KEY (session_id, seq),
	FOREIGN KEY (session_id) REFERENCES sessions(session_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS push_dedup (
	dedup_key  TEXT PRIMARY KEY,
	expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_logs (
	id     INTEGER PRIMARY KEY AUTOINCREMENT,
	ts     INTEGER NOT NULL,
	actor  TEXT NOT NULL,
	action TEXT NOT NULL,
	target TEXT NOT NULL DEFAULT '',
	result TEXT NOT NULL,
	detail TEXT NOT NULL DEFAULT ''
);
`
	if _, err := s.db.Exec(schema); err != nil {
		return fmt.Errorf("init daemon schema: %w", err)
	}
	return nil
}

// ensureSessionColumns 幂等升级既有 SQLite 数据库中的 sessions 表新增列。
func (s *Store) ensureSessionColumns() error {
	rows, err := s.db.Query(`PRAGMA table_info(sessions)`)
	if err != nil {
		return fmt.Errorf("inspect sessions table info: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil {
			return
		}
	}()

	existing := make(map[string]struct{})
	for rows.Next() {
		var (
			cid       int
			name      string
			colType   string
			notNull   int
			dfltValue sql.NullString
			pk        int
		)
		if scanErr := rows.Scan(&cid, &name, &colType, &notNull, &dfltValue, &pk); scanErr != nil {
			return fmt.Errorf("scan sessions table info: %w", scanErr)
		}
		existing[name] = struct{}{}
	}
	if iterErr := rows.Err(); iterErr != nil {
		return fmt.Errorf("iterate sessions table info: %w", iterErr)
	}

	migrations := []struct {
		column string
		ddl    string
	}{
		{column: "is_scratchpad", ddl: `ALTER TABLE sessions ADD COLUMN is_scratchpad INTEGER NOT NULL DEFAULT 0`},
		{column: "session_file", ddl: `ALTER TABLE sessions ADD COLUMN session_file TEXT NOT NULL DEFAULT ''`},
	}
	for _, m := range migrations {
		if _, ok := existing[m.column]; ok {
			continue
		}
		if _, execErr := s.db.Exec(m.ddl); execErr != nil {
			return fmt.Errorf("migrate sessions column %q: %w", m.column, execErr)
		}
	}
	return nil
}

// UpsertPairedDevice 保存或重新配对一个移动设备（重新配对时重置 send_epoch/recv_epoch = 0 与 revoked = 0）。
func (s *Store) UpsertPairedDevice(
	ctx context.Context,
	deviceID, deviceName, bundleID, devicePubKey string,
	keys crypto.SessionKeys,
	nowMs int64,
) error {
	if deviceID == "" || devicePubKey == "" {
		return fmt.Errorf("%w: deviceId and devicePubKey are required", ErrInvalidInput)
	}
	c2hB64 := base64.RawURLEncoding.EncodeToString(keys.KeyC2H[:])
	h2cB64 := base64.RawURLEncoding.EncodeToString(keys.KeyH2C[:])

	_, err := s.db.ExecContext(
		ctx,
		`INSERT INTO paired_devices (
			device_id, device_name, bundle_id, device_pub_key, key_c2h_b64, key_h2c_b64,
			send_epoch, recv_epoch, revoked, paired_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, ?, ?)
		ON CONFLICT(device_id) DO UPDATE SET
			device_name = excluded.device_name,
			bundle_id = excluded.bundle_id,
			device_pub_key = excluded.device_pub_key,
			key_c2h_b64 = excluded.key_c2h_b64,
			key_h2c_b64 = excluded.key_h2c_b64,
			send_epoch = 0,
			recv_epoch = 0,
			revoked = 0,
			paired_at = excluded.paired_at,
			updated_at = excluded.updated_at`,
		deviceID, deviceName, bundleID, devicePubKey, c2hB64, h2cB64, nowMs, nowMs,
	)
	if err != nil {
		return fmt.Errorf("upsert paired device: %w", err)
	}
	return nil
}

// GetPairedDevice 查询单个已配对设备记录。
func (s *Store) GetPairedDevice(ctx context.Context, deviceID string) (PairedDevice, error) {
	var (
		d       PairedDevice
		revoked int
	)
	err := s.db.QueryRowContext(
		ctx,
		`SELECT device_id, device_name, bundle_id, device_pub_key, key_c2h_b64, key_h2c_b64,
		        send_epoch, recv_epoch, revoked, paired_at, updated_at
		   FROM paired_devices WHERE device_id = ?`,
		deviceID,
	).Scan(
		&d.DeviceID, &d.DeviceName, &d.BundleID, &d.DevicePubKey,
		&d.KeyC2HB64, &d.KeyH2CB64, &d.SendEpoch, &d.RecvEpoch,
		&revoked, &d.PairedAt, &d.UpdatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return PairedDevice{}, ErrNotFound
	}
	if err != nil {
		return PairedDevice{}, fmt.Errorf("query paired device: %w", err)
	}
	d.Revoked = revoked != 0
	return d, nil
}

// ListPairedDevices 列出已配对设备（按配对时间倒序）。
func (s *Store) ListPairedDevices(ctx context.Context, includeRevoked bool) (out []PairedDevice, err error) {
	query := `SELECT device_id, device_name, bundle_id, device_pub_key, key_c2h_b64, key_h2c_b64,
	                 send_epoch, recv_epoch, revoked, paired_at, updated_at
	            FROM paired_devices`
	if !includeRevoked {
		query += ` WHERE revoked = 0`
	}
	query += ` ORDER BY paired_at DESC`

	rows, err := s.db.QueryContext(ctx, query)
	if err != nil {
		return nil, fmt.Errorf("list paired devices: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close paired devices rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var (
			d       PairedDevice
			revoked int
		)
		if scanErr := rows.Scan(
			&d.DeviceID, &d.DeviceName, &d.BundleID, &d.DevicePubKey,
			&d.KeyC2HB64, &d.KeyH2CB64, &d.SendEpoch, &d.RecvEpoch,
			&revoked, &d.PairedAt, &d.UpdatedAt,
		); scanErr != nil {
			return nil, fmt.Errorf("scan paired device: %w", scanErr)
		}
		d.Revoked = revoked != 0
		out = append(out, d)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, fmt.Errorf("iterate paired devices: %w", iterErr)
	}
	return out, nil
}

// RevokePairedDevice 在本地 SQLite 标记设备为已吊销。
func (s *Store) RevokePairedDevice(ctx context.Context, deviceID string, nowMs int64) (bool, error) {
	if deviceID == "" {
		return false, fmt.Errorf("%w: deviceId is required", ErrInvalidInput)
	}
	res, err := s.db.ExecContext(
		ctx,
		`UPDATE paired_devices SET revoked = 1, updated_at = ? WHERE device_id = ? AND revoked = 0`,
		nowMs, deviceID,
	)
	if err != nil {
		return false, fmt.Errorf("revoke paired device: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("revoke rows affected: %w", err)
	}
	return n > 0, nil
}

// SaveSendEpoch 实现 crypto.EpochStore：持久化递增 send_epoch（Fail-Closed，未知或已吊销设备返回错误）。
func (s *Store) SaveSendEpoch(ctx context.Context, peerID string, sendEpoch uint32) error {
	if peerID == "" {
		return fmt.Errorf("%w: peerID is required", ErrInvalidInput)
	}
	res, err := s.db.ExecContext(
		ctx,
		`UPDATE paired_devices SET send_epoch = ? WHERE device_id = ? AND revoked = 0 AND send_epoch < ?`,
		sendEpoch, peerID, sendEpoch,
	)
	if err != nil {
		return fmt.Errorf("persist send_epoch: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return fmt.Errorf("send_epoch rows affected: %w", err)
	}
	if n == 0 {
		return fmt.Errorf("%w: active device %q not updated for send_epoch=%d", ErrNotFound, peerID, sendEpoch)
	}
	return nil
}

// SaveRecvEpoch 实现 crypto.EpochStore：持久化递增 recv_epoch。
func (s *Store) SaveRecvEpoch(ctx context.Context, peerID string, recvEpoch uint32) error {
	if peerID == "" {
		return fmt.Errorf("%w: peerID is required", ErrInvalidInput)
	}
	res, err := s.db.ExecContext(
		ctx,
		`UPDATE paired_devices SET recv_epoch = ? WHERE device_id = ? AND revoked = 0 AND recv_epoch < ?`,
		recvEpoch, peerID, recvEpoch,
	)
	if err != nil {
		return fmt.Errorf("persist recv_epoch: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return fmt.Errorf("recv_epoch rows affected: %w", err)
	}
	if n == 0 {
		return fmt.Errorf("%w: active device %q not updated for recv_epoch=%d", ErrNotFound, peerID, recvEpoch)
	}
	return nil
}

// UpsertSession 持久化或更新会话元数据与最新游标。
func (s *Store) UpsertSession(ctx context.Context, rec SessionRecord) error {
	if rec.SessionID == "" || rec.Cwd == "" {
		return fmt.Errorf("%w: sessionId and cwd are required", ErrInvalidInput)
	}
	isScratchpadInt := 0
	if rec.IsScratchpad {
		isScratchpadInt = 1
	}
	sessionFile := strings.TrimSpace(rec.SessionFile)
	_, err := s.db.ExecContext(
		ctx,
		`INSERT INTO sessions (
			session_id, provider, source, mode, cwd, worktree_path, project_name, title,
			state, model, thinking_level, latest_seq, pending_review_id, pending_ui_request_id,
			client_session_key, is_scratchpad, session_file, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(session_id) DO UPDATE SET
			provider = excluded.provider,
			source = excluded.source,
			mode = excluded.mode,
			cwd = excluded.cwd,
			worktree_path = excluded.worktree_path,
			project_name = excluded.project_name,
			title = CASE WHEN excluded.title != '' THEN excluded.title ELSE sessions.title END,
			state = excluded.state,
			model = excluded.model,
			thinking_level = excluded.thinking_level,
			latest_seq = CASE WHEN sessions.latest_seq > excluded.latest_seq THEN sessions.latest_seq ELSE excluded.latest_seq END,
			pending_review_id = excluded.pending_review_id,
			pending_ui_request_id = excluded.pending_ui_request_id,
			client_session_key = excluded.client_session_key,
			is_scratchpad = CASE WHEN excluded.is_scratchpad != 0 THEN 1 ELSE sessions.is_scratchpad END,
			session_file = CASE WHEN excluded.session_file != '' THEN excluded.session_file ELSE sessions.session_file END,
			updated_at = excluded.updated_at`,
		rec.SessionID, rec.Provider, rec.Source, rec.Mode, rec.Cwd, rec.WorktreePath,
		rec.ProjectName, rec.Title, rec.State, rec.Model, rec.ThinkingLevel, rec.LatestSeq,
		rec.PendingReviewID, rec.PendingUIRequestID, rec.ClientSessionKey, isScratchpadInt, sessionFile,
		rec.CreatedAt, rec.UpdatedAt,
	)
	if err != nil {
		return fmt.Errorf("upsert session: %w", err)
	}
	return nil
}

// GetSessionByID 按 session_id 查找已持久化的会话记录。
func (s *Store) GetSessionByID(ctx context.Context, sessionID string) (*SessionRecord, error) {
	if sessionID == "" {
		return nil, fmt.Errorf("%w: sessionId is required", ErrInvalidInput)
	}
	rec, err := s.scanSessionRow(s.db.QueryRowContext(
		ctx,
		`SELECT session_id, provider, source, mode, cwd, worktree_path, project_name, title,
		        state, model, thinking_level, latest_seq, pending_review_id, pending_ui_request_id,
		        client_session_key, is_scratchpad, session_file, created_at, updated_at
		   FROM sessions
		  WHERE session_id = ?`,
		sessionID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("get session by id: %w", err)
	}
	return rec, nil
}

// UpdateSessionTitle 单独更新指定会话的持久化标题（供首条消息派生或历史回填调用）。
func (s *Store) UpdateSessionTitle(ctx context.Context, sessionID, title string) error {
	if strings.TrimSpace(sessionID) == "" || strings.TrimSpace(title) == "" {
		return fmt.Errorf("%w: sessionId and title are required", ErrInvalidInput)
	}
	if _, err := s.db.ExecContext(
		ctx,
		`UPDATE sessions SET title = ? WHERE session_id = ?`,
		strings.TrimSpace(title), sessionID,
	); err != nil {
		return fmt.Errorf("update session title: %w", err)
	}
	return nil
}

// FindFirstUserMessageText 查询指定会话最早一条 user_message 事件的文本内容（走 session_events 主键索引）。
func (s *Store) FindFirstUserMessageText(ctx context.Context, sessionID string) (string, error) {
	if strings.TrimSpace(sessionID) == "" {
		return "", fmt.Errorf("%w: sessionId is required", ErrInvalidInput)
	}
	var dataJSON string
	err := s.db.QueryRowContext(
		ctx,
		`SELECT data_json
		   FROM session_events
		  WHERE session_id = ? AND kind = 'user_message'
		  ORDER BY seq ASC
		  LIMIT 1`,
		sessionID,
	).Scan(&dataJSON)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("find first user message: %w", err)
	}
	var payload struct {
		Text string `json:"text"`
	}
	if unmarshalErr := json.Unmarshal([]byte(dataJSON), &payload); unmarshalErr != nil {
		return "", nil
	}
	return strings.TrimSpace(payload.Text), nil
}

// GetSessionByClientKey 按终端扩展上报的稳定 clientSessionKey 查找已持久化的会话记录（用于 M2-02 幂等复用 sessionId 与 latest_seq）。
func (s *Store) GetSessionByClientKey(ctx context.Context, clientSessionKey string) (*SessionRecord, error) {
	if clientSessionKey == "" {
		return nil, fmt.Errorf("%w: clientSessionKey is required", ErrInvalidInput)
	}
	rec, err := s.scanSessionRow(s.db.QueryRowContext(
		ctx,
		`SELECT session_id, provider, source, mode, cwd, worktree_path, project_name, title,
		        state, model, thinking_level, latest_seq, pending_review_id, pending_ui_request_id,
		        client_session_key, is_scratchpad, session_file, created_at, updated_at
		   FROM sessions
		  WHERE client_session_key = ?`,
		clientSessionKey,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("get session by client_session_key: %w", err)
	}
	return rec, nil
}

const (
	defaultRecentSessionsLimit = 100
	maxRecentSessionsLimit     = 500
)

// ListRecentSessions 按 updated_at 倒序查询最近持久化的会话元数据（默认 100，上限 500）。
func (s *Store) ListRecentSessions(ctx context.Context, limit int) (out []SessionRecord, err error) {
	if limit <= 0 {
		limit = defaultRecentSessionsLimit
	} else if limit > maxRecentSessionsLimit {
		limit = maxRecentSessionsLimit
	}
	rows, err := s.db.QueryContext(
		ctx,
		`SELECT session_id, provider, source, mode, cwd, worktree_path, project_name, title,
		        state, model, thinking_level, latest_seq, pending_review_id, pending_ui_request_id,
		        client_session_key, is_scratchpad, session_file, created_at, updated_at
		   FROM sessions
		  ORDER BY updated_at DESC, session_id ASC
		  LIMIT ?`,
		limit,
	)
	if err != nil {
		return nil, fmt.Errorf("list recent sessions: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close recent sessions rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		rec, scanErr := s.scanSessionRow(rows)
		if scanErr != nil {
			return nil, fmt.Errorf("scan recent session: %w", scanErr)
		}
		out = append(out, *rec)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, fmt.Errorf("iterate recent sessions: %w", iterErr)
	}
	return out, nil
}

type rowScanner interface {
	Scan(dest ...any) error
}

func (s *Store) scanSessionRow(row rowScanner) (*SessionRecord, error) {
	var (
		rec                SessionRecord
		worktreePath       sql.NullString
		pendingReviewID    sql.NullString
		pendingUIRequestID sql.NullString
		clientKey          sql.NullString
		isScratchpadInt    int
	)
	if err := row.Scan(
		&rec.SessionID, &rec.Provider, &rec.Source, &rec.Mode, &rec.Cwd, &worktreePath,
		&rec.ProjectName, &rec.Title, &rec.State, &rec.Model, &rec.ThinkingLevel,
		&rec.LatestSeq, &pendingReviewID, &pendingUIRequestID, &clientKey,
		&isScratchpadInt, &rec.SessionFile, &rec.CreatedAt, &rec.UpdatedAt,
	); err != nil {
		return nil, err
	}
	if worktreePath.Valid {
		v := worktreePath.String
		rec.WorktreePath = &v
	}
	if pendingReviewID.Valid {
		v := pendingReviewID.String
		rec.PendingReviewID = &v
	}
	if pendingUIRequestID.Valid {
		v := pendingUIRequestID.String
		rec.PendingUIRequestID = &v
	}
	if clientKey.Valid {
		v := clientKey.String
		rec.ClientSessionKey = &v
	}
	rec.IsScratchpad = isScratchpadInt != 0
	return &rec, nil
}

// AppendSessionEvent 写入一条标准化会话事件并同步推进 sessions.latest_seq。
func (s *Store) AppendSessionEvent(ctx context.Context, ev SessionEventRecord) error {
	if ev.SessionID == "" || ev.Seq == 0 || ev.Kind == "" {
		return fmt.Errorf("%w: sessionId, seq and kind are required", ErrInvalidInput)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin append event tx: %w", err)
	}
	defer func() {
		if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
			return
		}
	}()

	if _, err := tx.ExecContext(
		ctx,
		`INSERT INTO session_events (session_id, seq, kind, turn_id, data_json, ts)
		 VALUES (?, ?, ?, ?, ?, ?)`,
		ev.SessionID, ev.Seq, ev.Kind, ev.TurnID, ev.DataJSON, ev.TS,
	); err != nil {
		return fmt.Errorf("insert session event: %w", err)
	}
	if _, err := tx.ExecContext(
		ctx,
		`UPDATE sessions SET latest_seq = CASE WHEN latest_seq < ? THEN ? ELSE latest_seq END, updated_at = ?
		  WHERE session_id = ?`,
		ev.Seq, ev.Seq, ev.TS, ev.SessionID,
	); err != nil {
		return fmt.Errorf("update session latest_seq: %w", err)
	}
	return tx.Commit()
}

// ListSessionEventsAfter 按 seq 升序查询 afterSeq 之后的增量事件（用于 session.attach 补帧）。
func (s *Store) ListSessionEventsAfter(ctx context.Context, sessionID string, afterSeq uint64, limit int) (out []SessionEventRecord, err error) {
	if limit <= 0 {
		limit = 200
	}
	rows, err := s.db.QueryContext(
		ctx,
		`SELECT session_id, seq, kind, turn_id, data_json, ts
		   FROM session_events
		  WHERE session_id = ? AND seq > ?
		  ORDER BY seq ASC
		  LIMIT ?`,
		sessionID, afterSeq, limit,
	)
	if err != nil {
		return nil, fmt.Errorf("query session events after: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close session events rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var r SessionEventRecord
		if scanErr := rows.Scan(&r.SessionID, &r.Seq, &r.Kind, &r.TurnID, &r.DataJSON, &r.TS); scanErr != nil {
			return nil, fmt.Errorf("scan session event: %w", scanErr)
		}
		out = append(out, r)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, fmt.Errorf("iterate session events: %w", iterErr)
	}
	return out, nil
}

const (
	defaultEventsPageLimit = 50
	maxEventsPageLimit     = 200
)

// ListSessionEventsBefore 按 seq 升序分页返回 beforeSeq 之前的历史事件（用于 M2-03 session.get_events 向上分页）。
// 当 beforeSeq == 0 时返回最新的一页事件；limit 默认 50，上限 200。
func (s *Store) ListSessionEventsBefore(ctx context.Context, sessionID string, beforeSeq uint64, limit int) (out []SessionEventRecord, hasMore bool, err error) {
	if limit <= 0 {
		limit = defaultEventsPageLimit
	} else if limit > maxEventsPageLimit {
		limit = maxEventsPageLimit
	}

	var rows *sql.Rows
	if beforeSeq > 0 {
		rows, err = s.db.QueryContext(
			ctx,
			`SELECT session_id, seq, kind, turn_id, data_json, ts
			   FROM session_events
			  WHERE session_id = ? AND seq < ?
			  ORDER BY seq DESC
			  LIMIT ?`,
			sessionID, beforeSeq, limit+1,
		)
	} else {
		rows, err = s.db.QueryContext(
			ctx,
			`SELECT session_id, seq, kind, turn_id, data_json, ts
			   FROM session_events
			  WHERE session_id = ?
			  ORDER BY seq DESC
			  LIMIT ?`,
			sessionID, limit+1,
		)
	}
	if err != nil {
		return nil, false, fmt.Errorf("query session events before: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close session events before rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var r SessionEventRecord
		if scanErr := rows.Scan(&r.SessionID, &r.Seq, &r.Kind, &r.TurnID, &r.DataJSON, &r.TS); scanErr != nil {
			return nil, false, fmt.Errorf("scan session event before: %w", scanErr)
		}
		out = append(out, r)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, false, fmt.Errorf("iterate session events before: %w", iterErr)
	}

	if len(out) > limit {
		hasMore = true
		out = out[:limit]
	}
	// SQL 按 DESC 取最新窗口，返回前反转为 seq ASC。
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, hasMore, nil
}

// CheckAndRecordPushDedup 检查某推送去重键是否仍在有效期内；若已过期或不存在则写入并返回 true。
func (s *Store) CheckAndRecordPushDedup(ctx context.Context, dedupKey string, nowMs, ttlMs int64) (bool, error) {
	if dedupKey == "" || ttlMs <= 0 {
		return false, fmt.Errorf("%w: dedupKey and positive ttlMs are required", ErrInvalidInput)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, fmt.Errorf("begin push_dedup tx: %w", err)
	}
	defer func() {
		if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
			return
		}
	}()

	var expiresAt int64
	err = tx.QueryRowContext(ctx, `SELECT expires_at FROM push_dedup WHERE dedup_key = ?`, dedupKey).Scan(&expiresAt)
	if err == nil && expiresAt > nowMs {
		return false, nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, fmt.Errorf("query push_dedup: %w", err)
	}

	if _, err := tx.ExecContext(
		ctx,
		`INSERT INTO push_dedup (dedup_key, expires_at) VALUES (?, ?)
		 ON CONFLICT(dedup_key) DO UPDATE SET expires_at = excluded.expires_at`,
		dedupKey, nowMs+ttlMs,
	); err != nil {
		return false, fmt.Errorf("upsert push_dedup: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return false, fmt.Errorf("commit push_dedup: %w", err)
	}
	return true, nil
}

// AppendAuditLog 写入一条脱敏后的宿主机安全审计日志。
func (s *Store) AppendAuditLog(ctx context.Context, entry AuditLogEntry) error {
	if entry.Actor == "" || entry.Action == "" || entry.Result == "" {
		return fmt.Errorf("%w: actor, action and result are required", ErrInvalidInput)
	}
	_, err := s.db.ExecContext(
		ctx,
		`INSERT INTO audit_logs (ts, actor, action, target, result, detail) VALUES (?, ?, ?, ?, ?, ?)`,
		entry.TS, entry.Actor, entry.Action, entry.Target, entry.Result, entry.Detail,
	)
	if err != nil {
		return fmt.Errorf("insert audit log: %w", err)
	}
	return nil
}

// ListAuditLogs 按时间倒序查询近期安全审计日志。
func (s *Store) ListAuditLogs(ctx context.Context, limit int) (out []AuditLogEntry, err error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.db.QueryContext(
		ctx,
		`SELECT id, ts, actor, action, target, result, detail
		   FROM audit_logs
		  ORDER BY id DESC
		  LIMIT ?`,
		limit,
	)
	if err != nil {
		return nil, fmt.Errorf("query audit logs: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close audit log rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var e AuditLogEntry
		if scanErr := rows.Scan(&e.ID, &e.TS, &e.Actor, &e.Action, &e.Target, &e.Result, &e.Detail); scanErr != nil {
			return nil, fmt.Errorf("scan audit log: %w", scanErr)
		}
		out = append(out, e)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, fmt.Errorf("iterate audit logs: %w", iterErr)
	}
	return out, nil
}
