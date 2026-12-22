// Package store 提供 pipi-relay 的纯 Go SQLite 持久化层（CGO_ENABLED=0）。
//
// 安全约束：
//   - 仅存储 relayHostToken 与 relayDeviceToken 的 SHA-256 哈希，永不落盘明文令牌；
//   - 按 (host_id, device_id) 联合主键隔离多主机配对关系，支持单台 iPhone 同时纳管多台宿主机；
//   - 绝不存储任何业务消息、Prompt、代码或 Plan 内容（零知识中继不变量）。
package store

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	// 注册纯 Go SQLite 驱动（modernc.org/sqlite，无需 CGO）。
	_ "modernc.org/sqlite"
)

// 令牌前缀常量，用于区分宿主机与设备中继令牌（不触发密钥扫描规则）。
const (
	HostTokenPrefix   = "ppr_h_"
	DeviceTokenPrefix = "ppr_d_"
)

// Role 表示通过 Bearer Token 认证后的连接角色。
type Role string

const (
	RoleHost   Role = "host"
	RoleDevice Role = "device"
)

// 标准存储层错误定义，便于上层按 errors.Is 精确映射协议错误码。
var (
	ErrUnauthorized = errors.New("store: unauthorized token")
	ErrNotFound     = errors.New("store: record not found")
	ErrInvalidInput = errors.New("store: invalid input")
)

// HostRecord 表示已注册宿主机在中继侧的元数据（不含明文令牌）。
type HostRecord struct {
	HostID     string
	HostName   string
	OS         string
	HostPubKey string
	LastSeenAt int64
	CreatedAt  int64
	UpdatedAt  int64
}

// DeviceRecord 表示某宿主机下已配对设备的元数据（不含明文令牌）。
type DeviceRecord struct {
	HostID       string
	DeviceID     string
	DeviceName   string
	BundleID     string
	DevicePubKey string
	Revoked      bool
	CreatedAt    int64
	UpdatedAt    int64
}

// PushRegistration 表示设备注册到中继的 APNs 推送元数据。
type PushRegistration struct {
	HostID      string
	DeviceID    string
	DeviceToken string
	BundleID    string
	APNsEnv     string // "sandbox" 或 "production"
	UpdatedAt   int64
}

// AuthIdentity 表示一次 Bearer Token 认证解析出的主体身份。
type AuthIdentity struct {
	Role     Role
	HostID   string
	DeviceID string // 仅 Role == RoleDevice 时非空
}

// Store 封装 pipi-relay 的 SQLite 数据库句柄与所有持久化操作。
type Store struct {
	db *sql.DB
}

// Open 打开或初始化位于 dbPath 的 SQLite 数据库；传入 ":memory:" 可用于纯内存单元测试。
func Open(dbPath string) (*Store, error) {
	if strings.TrimSpace(dbPath) == "" {
		return nil, fmt.Errorf("%w: dbPath is required", ErrInvalidInput)
	}

	isMemory := dbPath == ":memory:" || strings.HasPrefix(dbPath, "file::memory:")
	if !isMemory {
		dir := filepath.Dir(dbPath)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("create relay data dir: %w", err)
		}
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite %q: %w", dbPath, err)
	}

	// SQLite 单写入连接可彻底消除并发写锁冲突，同时避免 -race 下的池化竞争。
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	s := &Store{db: db}
	if err := s.initSchema(isMemory); err != nil {
		if closeErr := db.Close(); closeErr != nil {
			return nil, fmt.Errorf("%w (close db: %w)", err, closeErr)
		}
		return nil, err
	}

	if !isMemory {
		// 收紧数据库文件权限为 0600，防止同机非特权用户读取设备推送 Token 与哈希。
		if err := os.Chmod(dbPath, 0o600); err != nil && !os.IsNotExist(err) {
			if closeErr := db.Close(); closeErr != nil {
				return nil, fmt.Errorf("chmod sqlite db: %w (close db: %w)", err, closeErr)
			}
			return nil, fmt.Errorf("chmod sqlite db: %w", err)
		}
	}

	return s, nil
}

// Close 关闭底层 SQLite 数据库连接。
func (s *Store) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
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
CREATE TABLE IF NOT EXISTS hosts (
	host_id      TEXT PRIMARY KEY,
	host_name    TEXT NOT NULL,
	os           TEXT NOT NULL,
	host_pub_key TEXT NOT NULL,
	token_hash   TEXT NOT NULL UNIQUE,
	last_seen_at INTEGER NOT NULL DEFAULT 0,
	created_at   INTEGER NOT NULL,
	updated_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS paired_devices (
	host_id        TEXT NOT NULL,
	device_id      TEXT NOT NULL,
	device_name    TEXT NOT NULL,
	bundle_id      TEXT NOT NULL,
	device_pub_key TEXT NOT NULL,
	token_hash     TEXT NOT NULL UNIQUE,
	revoked        INTEGER NOT NULL DEFAULT 0,
	created_at     INTEGER NOT NULL,
	updated_at     INTEGER NOT NULL,
	PRIMARY KEY (host_id, device_id),
	FOREIGN KEY (host_id) REFERENCES hosts(host_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_paired_devices_token_hash
	ON paired_devices(token_hash);

CREATE TABLE IF NOT EXISTS push_registrations (
	host_id      TEXT NOT NULL,
	device_id    TEXT NOT NULL,
	device_token TEXT NOT NULL,
	bundle_id    TEXT NOT NULL,
	apns_env     TEXT NOT NULL CHECK (apns_env IN ('sandbox', 'production')),
	updated_at   INTEGER NOT NULL,
	PRIMARY KEY (host_id, device_id),
	FOREIGN KEY (host_id, device_id) REFERENCES paired_devices(host_id, device_id) ON DELETE CASCADE
);
`
	if _, err := s.db.Exec(schema); err != nil {
		return fmt.Errorf("init relay schema: %w", err)
	}
	return nil
}

// GenerateToken 生成 256-bit 密码学安全随机中继令牌及其 SHA-256 十六进制摘要。
func GenerateToken(prefix string) (plaintext string, hashHex string, err error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", "", fmt.Errorf("generate random token: %w", err)
	}
	plaintext = prefix + base64.RawURLEncoding.EncodeToString(raw[:])
	return plaintext, HashToken(plaintext), nil
}

// HashToken 返回令牌的 SHA-256 小写十六进制摘要（用于存储与检索）。
func HashToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// RegisterOrVerifyHost 注册首次出现的宿主机（签发一次性 relayHostToken），
// 或对已注册宿主机执行常量时间 Bearer Token 鉴权并刷新宿主机基础元数据。
func (s *Store) RegisterOrVerifyHost(
	ctx context.Context,
	hostID, hostName, hostOS, hostPubKey, bearerToken string,
	nowMs int64,
) (HostRecord, string, error) {
	if hostID == "" || hostName == "" || hostPubKey == "" {
		return HostRecord{}, "", fmt.Errorf("%w: hostId, hostName and hostPubKey are required", ErrInvalidInput)
	}
	if hostOS != "darwin" && hostOS != "linux" {
		return HostRecord{}, "", fmt.Errorf("%w: unsupported os %q", ErrInvalidInput, hostOS)
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return HostRecord{}, "", fmt.Errorf("begin host tx: %w", err)
	}
	defer func() {
		if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
			return
		}
	}()

	var (
		existing       HostRecord
		storedHash     string
		exists         bool
	)
	err = tx.QueryRowContext(
		ctx,
		`SELECT host_id, host_name, os, host_pub_key, token_hash, last_seen_at, created_at, updated_at
		   FROM hosts WHERE host_id = ?`,
		hostID,
	).Scan(
		&existing.HostID,
		&existing.HostName,
		&existing.OS,
		&existing.HostPubKey,
		&storedHash,
		&existing.LastSeenAt,
		&existing.CreatedAt,
		&existing.UpdatedAt,
	)
	if err == nil {
		exists = true
	} else if !errors.Is(err, sql.ErrNoRows) {
		return HostRecord{}, "", fmt.Errorf("query host: %w", err)
	}

	if !exists {
		minted, tokenHash, genErr := GenerateToken(HostTokenPrefix)
		if genErr != nil {
			return HostRecord{}, "", genErr
		}
		rec := HostRecord{
			HostID:     hostID,
			HostName:   hostName,
			OS:         hostOS,
			HostPubKey: hostPubKey,
			LastSeenAt: nowMs,
			CreatedAt:  nowMs,
			UpdatedAt:  nowMs,
		}
		if _, err := tx.ExecContext(
			ctx,
			`INSERT INTO hosts (host_id, host_name, os, host_pub_key, token_hash, last_seen_at, created_at, updated_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
			rec.HostID, rec.HostName, rec.OS, rec.HostPubKey, tokenHash, rec.LastSeenAt, rec.CreatedAt, rec.UpdatedAt,
		); err != nil {
			return HostRecord{}, "", fmt.Errorf("insert host: %w", err)
		}
		if err := tx.Commit(); err != nil {
			return HostRecord{}, "", fmt.Errorf("commit host insert: %w", err)
		}
		return rec, minted, nil
	}

	// 已注册宿主机必须携带合法 relayHostToken，防止任意第三方劫持 hostId。
	if bearerToken == "" {
		return HostRecord{}, "", ErrUnauthorized
	}
	providedHash := HashToken(bearerToken)
	if subtle.ConstantTimeCompare([]byte(providedHash), []byte(storedHash)) != 1 {
		return HostRecord{}, "", ErrUnauthorized
	}

	existing.HostName = hostName
	existing.OS = hostOS
	existing.HostPubKey = hostPubKey
	existing.UpdatedAt = nowMs

	if _, err := tx.ExecContext(
		ctx,
		`UPDATE hosts SET host_name = ?, os = ?, host_pub_key = ?, updated_at = ? WHERE host_id = ?`,
		existing.HostName, existing.OS, existing.HostPubKey, existing.UpdatedAt, existing.HostID,
	); err != nil {
		return HostRecord{}, "", fmt.Errorf("update host: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return HostRecord{}, "", fmt.Errorf("commit host update: %w", err)
	}
	return existing, "", nil
}

// AuthenticateToken 通过 SHA-256 哈希解析 Bearer Token 对应的宿主机或已配对设备身份。
func (s *Store) AuthenticateToken(ctx context.Context, bearerToken string) (AuthIdentity, error) {
	if strings.TrimSpace(bearerToken) == "" {
		return AuthIdentity{}, ErrUnauthorized
	}
	tokenHash := HashToken(bearerToken)

	// 先匹配宿主机令牌。
	var hostID string
	err := s.db.QueryRowContext(
		ctx,
		`SELECT host_id FROM hosts WHERE token_hash = ?`,
		tokenHash,
	).Scan(&hostID)
	if err == nil {
		return AuthIdentity{Role: RoleHost, HostID: hostID}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return AuthIdentity{}, fmt.Errorf("authenticate host token: %w", err)
	}

	// 再匹配未吊销的已配对设备令牌。
	var deviceID string
	err = s.db.QueryRowContext(
		ctx,
		`SELECT host_id, device_id FROM paired_devices WHERE token_hash = ? AND revoked = 0`,
		tokenHash,
	).Scan(&hostID, &deviceID)
	if err == nil {
		return AuthIdentity{Role: RoleDevice, HostID: hostID, DeviceID: deviceID}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return AuthIdentity{}, fmt.Errorf("authenticate device token: %w", err)
	}

	return AuthIdentity{}, ErrUnauthorized
}

// UpdateHostLastSeen 更新宿主机最后活跃毫秒时间戳，用于离线时返回 HOST_OFFLINE + lastSeenAt。
func (s *Store) UpdateHostLastSeen(ctx context.Context, hostID string, lastSeenAt int64) error {
	if hostID == "" || lastSeenAt < 0 {
		return fmt.Errorf("%w: invalid hostId or lastSeenAt", ErrInvalidInput)
	}
	res, err := s.db.ExecContext(
		ctx,
		`UPDATE hosts SET last_seen_at = ?, updated_at = CASE WHEN updated_at < ? THEN ? ELSE updated_at END WHERE host_id = ?`,
		lastSeenAt, lastSeenAt, lastSeenAt, hostID,
	)
	if err != nil {
		return fmt.Errorf("update host last_seen_at: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return fmt.Errorf("rows affected host last_seen_at: %w", err)
	}
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

// GetHostLastSeen 查询宿主机最后在线毫秒时间戳。
func (s *Store) GetHostLastSeen(ctx context.Context, hostID string) (int64, error) {
	if hostID == "" {
		return 0, fmt.Errorf("%w: hostId is required", ErrInvalidInput)
	}
	var lastSeenAt int64
	err := s.db.QueryRowContext(
		ctx,
		`SELECT last_seen_at FROM hosts WHERE host_id = ?`,
		hostID,
	).Scan(&lastSeenAt)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, ErrNotFound
	}
	if err != nil {
		return 0, fmt.Errorf("query host last_seen_at: %w", err)
	}
	return lastSeenAt, nil
}

// UpsertPairedDevice 为宿主机签发并持久化某个设备的最新中继令牌（仅存 SHA-256 哈希）。
// 若同一设备重新扫码配对，则轮换其令牌哈希并重置 revoked=0。
func (s *Store) UpsertPairedDevice(
	ctx context.Context,
	hostID, deviceID, deviceName, bundleID, devicePubKey string,
	nowMs int64,
) (string, error) {
	if hostID == "" || deviceID == "" || devicePubKey == "" {
		return "", fmt.Errorf("%w: hostId, deviceId and devicePubKey are required", ErrInvalidInput)
	}
	minted, tokenHash, err := GenerateToken(DeviceTokenPrefix)
	if err != nil {
		return "", err
	}

	_, err = s.db.ExecContext(
		ctx,
		`INSERT INTO paired_devices (host_id, device_id, device_name, bundle_id, device_pub_key, token_hash, revoked, created_at, updated_at)
		 VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)
		 ON CONFLICT(host_id, device_id) DO UPDATE SET
		     device_name = excluded.device_name,
		     bundle_id = excluded.bundle_id,
		     device_pub_key = excluded.device_pub_key,
		     token_hash = excluded.token_hash,
		     revoked = 0,
		     updated_at = excluded.updated_at`,
		hostID, deviceID, deviceName, bundleID, devicePubKey, tokenHash, nowMs, nowMs,
	)
	if err != nil {
		return "", fmt.Errorf("upsert paired device: %w", err)
	}
	return minted, nil
}

// IsDevicePaired 检查 (hostID, deviceID) 是否为有效且未吊销的配对关系。
func (s *Store) IsDevicePaired(ctx context.Context, hostID, deviceID string) (bool, error) {
	if hostID == "" || deviceID == "" {
		return false, nil
	}
	var exists int
	err := s.db.QueryRowContext(
		ctx,
		`SELECT 1 FROM paired_devices WHERE host_id = ? AND device_id = ? AND revoked = 0`,
		hostID, deviceID,
	).Scan(&exists)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("check device paired: %w", err)
	}
	return true, nil
}

// RevokeDevice 吊销指定宿主机下的设备授权，并同步清理该设备的 APNs 注册信息。
func (s *Store) RevokeDevice(ctx context.Context, hostID, deviceID string, nowMs int64) (bool, error) {
	if hostID == "" || deviceID == "" {
		return false, fmt.Errorf("%w: hostId and deviceId are required", ErrInvalidInput)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, fmt.Errorf("begin revoke tx: %w", err)
	}
	defer func() {
		if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
			return
		}
	}()

	res, err := tx.ExecContext(
		ctx,
		`UPDATE paired_devices SET revoked = 1, updated_at = ? WHERE host_id = ? AND device_id = ? AND revoked = 0`,
		nowMs, hostID, deviceID,
	)
	if err != nil {
		return false, fmt.Errorf("revoke paired device: %w", err)
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("revoke rows affected: %w", err)
	}

	if _, err := tx.ExecContext(
		ctx,
		`DELETE FROM push_registrations WHERE host_id = ? AND device_id = ?`,
		hostID, deviceID,
	); err != nil {
		return false, fmt.Errorf("delete revoked push registration: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return false, fmt.Errorf("commit revoke tx: %w", err)
	}
	return affected > 0, nil
}

// UpsertPushRegistration 保存或更新已配对设备的 APNs deviceToken 与环境路由（sandbox/production）。
func (s *Store) UpsertPushRegistration(ctx context.Context, reg PushRegistration) error {
	if reg.HostID == "" || reg.DeviceID == "" || reg.DeviceToken == "" || reg.BundleID == "" {
		return fmt.Errorf("%w: incomplete push registration", ErrInvalidInput)
	}
	if reg.APNsEnv != "sandbox" && reg.APNsEnv != "production" {
		return fmt.Errorf("%w: invalid apnsEnv %q", ErrInvalidInput, reg.APNsEnv)
	}

	paired, err := s.IsDevicePaired(ctx, reg.HostID, reg.DeviceID)
	if err != nil {
		return err
	}
	if !paired {
		return ErrUnauthorized
	}

	_, err = s.db.ExecContext(
		ctx,
		`INSERT INTO push_registrations (host_id, device_id, device_token, bundle_id, apns_env, updated_at)
		 VALUES (?, ?, ?, ?, ?, ?)
		 ON CONFLICT(host_id, device_id) DO UPDATE SET
		     device_token = excluded.device_token,
		     bundle_id = excluded.bundle_id,
		     apns_env = excluded.apns_env,
		     updated_at = excluded.updated_at`,
		reg.HostID, reg.DeviceID, reg.DeviceToken, reg.BundleID, reg.APNsEnv, reg.UpdatedAt,
	)
	if err != nil {
		return fmt.Errorf("upsert push registration: %w", err)
	}
	return nil
}

// GetPushRegistrations 查询指定宿主机下目标设备集合中有效（未吊销且已注册 Token）的 APNs 记录。
func (s *Store) GetPushRegistrations(ctx context.Context, hostID string, deviceIDs []string) (out []PushRegistration, err error) {
	if hostID == "" || len(deviceIDs) == 0 {
		return nil, nil
	}

	// 去重并构造参数化占位符，杜绝 SQL 拼接风险。
	seen := make(map[string]struct{}, len(deviceIDs))
	args := make([]any, 0, len(deviceIDs)+1)
	args = append(args, hostID)
	placeholders := make([]string, 0, len(deviceIDs))
	for _, id := range deviceIDs {
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		args = append(args, id)
		placeholders = append(placeholders, "?")
	}
	if len(placeholders) == 0 {
		return nil, nil
	}

	// #nosec G201 -- placeholders 仅由固定字面量 "?" 拼接，所有输入参数均走参数化绑定。
	query := fmt.Sprintf(
		`SELECT p.host_id, p.device_id, p.device_token, p.bundle_id, p.apns_env, p.updated_at
		   FROM push_registrations p
		   INNER JOIN paired_devices d
		     ON d.host_id = p.host_id AND d.device_id = p.device_id AND d.revoked = 0
		  WHERE p.host_id = ? AND p.device_id IN (%s)`,
		strings.Join(placeholders, ","),
	)

	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, fmt.Errorf("query push registrations: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close push registration rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var r PushRegistration
		if scanErr := rows.Scan(&r.HostID, &r.DeviceID, &r.DeviceToken, &r.BundleID, &r.APNsEnv, &r.UpdatedAt); scanErr != nil {
			return nil, fmt.Errorf("scan push registration: %w", scanErr)
		}
		out = append(out, r)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, fmt.Errorf("iterate push registrations: %w", iterErr)
	}
	return out, nil
}

// DeletePushRegistration 清理指定设备的 APNs 注册信息（例如收到 Apple APNs HTTP 410 时自动调用）。
func (s *Store) DeletePushRegistration(ctx context.Context, hostID, deviceID string) error {
	if hostID == "" || deviceID == "" {
		return fmt.Errorf("%w: hostId and deviceId are required", ErrInvalidInput)
	}
	if _, err := s.db.ExecContext(
		ctx,
		`DELETE FROM push_registrations WHERE host_id = ? AND device_id = ?`,
		hostID, deviceID,
	); err != nil {
		return fmt.Errorf("delete push registration: %w", err)
	}
	return nil
}
