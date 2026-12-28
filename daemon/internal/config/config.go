// Package config 管理 pipid 的配置初始化、0600 密钥/文件权限强校验以及日志自动脱敏。
package config

import (
	"bytes"
	"context"
	cryptorand "crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	"github.com/google/uuid"
	toml "github.com/pelletier/go-toml/v2"

	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
)

const (
	// DefaultRelayURL 为开箱零配置默认中继地址，支持用户在 config.toml 中覆盖为自托管中继。
	DefaultRelayURL = "https://relay.pipi.896745231.xyz"
	// DefaultBridgeListen 为 M2 终端 Extension Bridge 的本机回环监听地址。
	DefaultBridgeListen = "127.0.0.1:19480"
	// DefaultIdleGraceSeconds 为 macOS 防休眠空闲自动释放宽限期（默认 5 分钟）。
	DefaultIdleGraceSeconds = 300
)

// Config 表示宿主机守护进程 ~/.config/pipi/config.toml 的完整配置。
type Config struct {
	Host   HostConfig   `toml:"host"`
	Relay  RelayConfig  `toml:"relay"`
	Paths  PathsConfig  `toml:"paths"`
	Bridge BridgeConfig `toml:"bridge"`
	Power  PowerConfig  `toml:"power"`
}

// HostConfig 保存宿主机唯一标识、展示名称与静态 X25519 私钥路径。
type HostConfig struct {
	ID      string `toml:"id"`
	Name    string `toml:"name"`
	KeyPath string `toml:"key_path"`
}

// RelayConfig 保存中继地址与 0600 宿主机令牌文件路径。
type RelayConfig struct {
	URL       string `toml:"url"`
	TokenPath string `toml:"token_path"`
}

// PathsConfig 保存 SQLite 数据目录、Pi/Plannotator 可执行路径及工作目录白名单。
type PathsConfig struct {
	DataDir           string   `toml:"data_dir"`
	PiBinary          string   `toml:"pi_binary"`
	PlannotatorBinary string   `toml:"plannotator_binary"`
	AllowedRoots      []string `toml:"allowed_roots"`
}

// BridgeConfig 保存本机回环 Bridge 监听地址与 0600 鉴权密钥路径。
type BridgeConfig struct {
	Listen     string `toml:"listen"`
	SecretPath string `toml:"secret_path"`
}

// PowerConfig 保存宿主机按需防休眠策略（ADR-08）。
type PowerConfig struct {
	PreventSleep     bool `toml:"prevent_sleep"`
	IdleGraceSeconds int  `toml:"idle_grace_seconds"`
}

// DefaultConfigPath 返回默认配置文件路径（~/.config/pipi/config.toml）。
func DefaultConfigPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve user home dir: %w", err)
	}
	return filepath.Join(home, ".config", "pipi", "config.toml"), nil
}

// DefaultConfig 基于给定配置目录构造默认配置（首次运行自动生成 UUIDv4 hostId）。
func DefaultConfig(configDir string) (Config, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		home = configDir
	}
	hostName, err := os.Hostname()
	if err != nil || strings.TrimSpace(hostName) == "" {
		hostName = "Pipi-Host"
	}
	dataDir := filepath.Join(configDir, "data")
	if home != "" && strings.HasPrefix(configDir, filepath.Join(home, ".config")) {
		dataDir = filepath.Join(home, ".local", "share", "pipi")
	}

	defaultRoot := home
	if wd, wdErr := os.Getwd(); wdErr == nil && wd != "" {
		defaultRoot = wd
	}

	// 优先从当前 PATH 探测真实 pi 路径，避免 Homebrew/npm/nvm 环境下写死 ~/.local/bin/pi 导致远程新建会话失败。
	piBin := filepath.Join(home, ".local", "bin", "pi")
	if lookedUp, lookErr := exec.LookPath("pi"); lookErr == nil && strings.TrimSpace(lookedUp) != "" {
		piBin = lookedUp
	}
	planBin := filepath.Join(home, ".local", "bin", "plannotator")
	if lookedUp, lookErr := exec.LookPath("plannotator"); lookErr == nil && strings.TrimSpace(lookedUp) != "" {
		planBin = lookedUp
	}

	return Config{
		Host: HostConfig{
			ID:      uuid.NewString(),
			Name:    hostName,
			KeyPath: filepath.Join(configDir, "host.key"),
		},
		Relay: RelayConfig{
			URL:       DefaultRelayURL,
			TokenPath: filepath.Join(configDir, "relay.token"),
		},
		Paths: PathsConfig{
			DataDir:           dataDir,
			PiBinary:          piBin,
			PlannotatorBinary: planBin,
			AllowedRoots:      []string{defaultRoot},
		},
		Bridge: BridgeConfig{
			Listen:     DefaultBridgeListen,
			SecretPath: filepath.Join(configDir, "bridge.secret"),
		},
		Power: PowerConfig{
			PreventSleep:     runtime.GOOS == "darwin",
			IdleGraceSeconds: DefaultIdleGraceSeconds,
		},
	}, nil
}

// LoadOrInit 加载现有配置文件（强校验 0600 权限）；若不存在则自动初始化配置与 X25519 静态密钥对。
func LoadOrInit(configPath string) (Config, *crypto.KeyPair, error) {
	if strings.TrimSpace(configPath) == "" {
		var err error
		configPath, err = DefaultConfigPath()
		if err != nil {
			return Config{}, nil, err
		}
	}
	configPath, err := ExpandPath(configPath)
	if err != nil {
		return Config{}, nil, err
	}

	var cfg Config
	if _, statErr := os.Stat(configPath); errors.Is(statErr, os.ErrNotExist) {
		cfg, err = DefaultConfig(filepath.Dir(configPath))
		if err != nil {
			return Config{}, nil, err
		}
		if err = SaveConfig(configPath, cfg); err != nil {
			return Config{}, nil, err
		}
	} else if statErr != nil {
		return Config{}, nil, fmt.Errorf("stat config %q: %w", configPath, statErr)
	} else {
		cfg, err = LoadConfig(configPath)
		if err != nil {
			return Config{}, nil, err
		}
	}

	kp, err := LoadOrGenerateHostKey(cfg.Host.KeyPath)
	if err != nil {
		return Config{}, nil, err
	}
	return cfg, kp, nil
}

// LoadConfig 从磁盘读取并校验 config.toml（严格要求 0600 权限且禁止未知字段）。
func LoadConfig(configPath string) (Config, error) {
	expanded, err := ExpandPath(configPath)
	if err != nil {
		return Config{}, err
	}
	if err = CheckPrivateFilePerms(expanded); err != nil {
		return Config{}, fmt.Errorf("config file %q: %w", expanded, err)
	}
	raw, err := os.ReadFile(expanded) // #nosec G304 -- 路径来自用户显式 --config 或默认 ~/.config/pipi/config.toml
	if err != nil {
		return Config{}, fmt.Errorf("read config %q: %w", expanded, err)
	}

	var cfg Config
	dec := toml.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cfg); err != nil {
		return Config{}, fmt.Errorf("parse config toml: %w", err)
	}

	if err := cfg.normalizePaths(); err != nil {
		return Config{}, err
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// SaveConfig 以 0600 原子写入方式保存 config.toml（自动创建 0700 父目录）。
func SaveConfig(configPath string, cfg Config) error {
	if err := cfg.normalizePaths(); err != nil {
		return err
	}
	if err := cfg.Validate(); err != nil {
		return err
	}
	raw, err := toml.Marshal(cfg)
	if err != nil {
		return fmt.Errorf("marshal config toml: %w", err)
	}
	return writeFileAtomic0600(configPath, raw)
}

// Validate 校验 pipid 配置核心字段合法性。
func (c Config) Validate() error {
	if strings.TrimSpace(c.Host.ID) == "" {
		return errors.New("host.id must be non-empty")
	}
	if strings.TrimSpace(c.Host.Name) == "" {
		return errors.New("host.name must be non-empty")
	}
	if strings.TrimSpace(c.Host.KeyPath) == "" {
		return errors.New("host.key_path must be non-empty")
	}
	if strings.TrimSpace(c.Relay.URL) == "" {
		return errors.New("relay.url must be non-empty")
	}
	if strings.TrimSpace(c.Relay.TokenPath) == "" {
		return errors.New("relay.token_path must be non-empty")
	}
	if strings.TrimSpace(c.Paths.DataDir) == "" {
		return errors.New("paths.data_dir must be non-empty")
	}
	if len(c.Paths.AllowedRoots) == 0 {
		return errors.New("paths.allowed_roots must contain at least one directory")
	}
	if c.Power.IdleGraceSeconds < 0 {
		return fmt.Errorf("power.idle_grace_seconds must be >= 0, got %d", c.Power.IdleGraceSeconds)
	}
	return nil
}

// DBPath 返回 pipid SQLite 数据库文件的完整路径。
func (c Config) DBPath() string {
	return filepath.Join(c.Paths.DataDir, "pipid.db")
}

func (c *Config) normalizePaths() error {
	var err error
	if c.Host.KeyPath, err = ExpandPath(c.Host.KeyPath); err != nil {
		return err
	}
	if c.Relay.TokenPath, err = ExpandPath(c.Relay.TokenPath); err != nil {
		return err
	}
	if c.Paths.DataDir, err = ExpandPath(c.Paths.DataDir); err != nil {
		return err
	}
	if c.Paths.PiBinary != "" {
		if c.Paths.PiBinary, err = ExpandPath(c.Paths.PiBinary); err != nil {
			return err
		}
	}
	if c.Paths.PlannotatorBinary != "" {
		if c.Paths.PlannotatorBinary, err = ExpandPath(c.Paths.PlannotatorBinary); err != nil {
			return err
		}
	}
	if c.Bridge.SecretPath != "" {
		if c.Bridge.SecretPath, err = ExpandPath(c.Bridge.SecretPath); err != nil {
			return err
		}
	}
	for i, root := range c.Paths.AllowedRoots {
		expanded, expErr := ExpandPath(root)
		if expErr != nil {
			return expErr
		}
		c.Paths.AllowedRoots[i] = expanded
	}
	return nil
}

// LoadOrGenerateHostKey 从 0600 文件加载宿主机 X25519 私钥，若不存在则自动生成并落盘。
func LoadOrGenerateHostKey(keyPath string) (*crypto.KeyPair, error) {
	expanded, err := ExpandPath(keyPath)
	if err != nil {
		return nil, err
	}
	if _, statErr := os.Stat(expanded); errors.Is(statErr, os.ErrNotExist) {
		kp, genErr := crypto.GenerateKeyPair()
		if genErr != nil {
			return nil, genErr
		}
		privBytes := kp.PrivateKeyBytes()
		defer clear(privBytes)
		encoded := []byte(hex.EncodeToString(privBytes) + "\n")
		defer clear(encoded)
		if err = writeFileAtomic0600(expanded, encoded); err != nil {
			return nil, fmt.Errorf("write host key: %w", err)
		}
		return kp, nil
	} else if statErr != nil {
		return nil, fmt.Errorf("stat host key %q: %w", expanded, statErr)
	}

	if err = CheckPrivateFilePerms(expanded); err != nil {
		return nil, fmt.Errorf("host key %q: %w", expanded, err)
	}
	raw, err := os.ReadFile(expanded) // #nosec G304 -- 路径来自配置项 host.key_path
	if err != nil {
		return nil, fmt.Errorf("read host key %q: %w", expanded, err)
	}
	defer clear(raw)
	return crypto.NewKeyPairFromPrivateHex(strings.TrimSpace(string(raw)))
}

// LoadRelayToken 读取 0600 权限的宿主机中继令牌；文件不存在时返回空字符串（首次配对场景）。
func LoadRelayToken(tokenPath string) (string, error) {
	expanded, err := ExpandPath(tokenPath)
	if err != nil {
		return "", err
	}
	if _, statErr := os.Stat(expanded); errors.Is(statErr, os.ErrNotExist) {
		return "", nil
	} else if statErr != nil {
		return "", fmt.Errorf("stat relay token %q: %w", expanded, statErr)
	}
	if err = CheckPrivateFilePerms(expanded); err != nil {
		return "", fmt.Errorf("relay token %q: %w", expanded, err)
	}
	raw, err := os.ReadFile(expanded) // #nosec G304 -- 路径来自配置项 relay.token_path
	if err != nil {
		return "", fmt.Errorf("read relay token %q: %w", expanded, err)
	}
	defer clear(raw)
	return strings.TrimSpace(string(raw)), nil
}

// SaveRelayToken 以 0600 原子写入方式落盘宿主机中继令牌。
func SaveRelayToken(tokenPath, token string) error {
	trimmed := strings.TrimSpace(token)
	if trimmed == "" {
		return errors.New("relay token must be non-empty")
	}
	return writeFileAtomic0600(tokenPath, []byte(trimmed+"\n"))
}

// LoadOrGenerateBridgeSecret 从 0600 文件加载本机终端 Bridge 鉴权密钥，若不存在则自动生成 256-bit 随机密钥并落盘。
func LoadOrGenerateBridgeSecret(secretPath string) (string, error) {
	expanded, err := ExpandPath(secretPath)
	if err != nil {
		return "", err
	}
	if _, statErr := os.Stat(expanded); errors.Is(statErr, os.ErrNotExist) {
		raw := make([]byte, 32)
		if _, randErr := cryptorand.Read(raw); randErr != nil {
			return "", fmt.Errorf("generate bridge secret: %w", randErr)
		}
		defer clear(raw)
		secret := hex.EncodeToString(raw)
		encoded := []byte(secret + "\n")
		defer clear(encoded)
		if err = writeFileAtomic0600(expanded, encoded); err != nil {
			return "", fmt.Errorf("write bridge secret: %w", err)
		}
		return secret, nil
	} else if statErr != nil {
		return "", fmt.Errorf("stat bridge secret %q: %w", expanded, statErr)
	}

	if err = CheckPrivateFilePerms(expanded); err != nil {
		return "", fmt.Errorf("bridge secret %q: %w", expanded, err)
	}
	raw, err := os.ReadFile(expanded) // #nosec G304 -- 路径来自配置项 bridge.secret_path
	if err != nil {
		return "", fmt.Errorf("read bridge secret %q: %w", expanded, err)
	}
	defer clear(raw)
	secret := strings.TrimSpace(string(raw))
	if secret == "" {
		return "", fmt.Errorf("bridge secret %q is empty", expanded)
	}
	return secret, nil
}

// CheckPrivateFilePerms 强制校验敏感文件为普通文件且不向 group/other 开放任何权限（0600）。
func CheckPrivateFilePerms(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return errors.New("must be a regular file")
	}
	if info.Mode().Perm()&0o077 != 0 {
		return fmt.Errorf("permissions %04o are too open; must be 0600", info.Mode().Perm())
	}
	return nil
}

// ExpandPath 将 ~/ 前缀展开为当前用户主目录路径。
func ExpandPath(p string) (string, error) {
	if p == "" {
		return "", nil
	}
	if p == "~" || strings.HasPrefix(p, "~/") {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("expand home dir for %q: %w", p, err)
		}
		if p == "~" {
			return home, nil
		}
		return filepath.Join(home, p[2:]), nil
	}
	return filepath.Clean(p), nil
}

func writeFileAtomic0600(path string, data []byte) error {
	expanded, err := ExpandPath(path)
	if err != nil {
		return err
	}
	dir := filepath.Dir(expanded)
	if err = os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create dir %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".pipi-tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := func() {
		if rmErr := os.Remove(tmpName); rmErr != nil && !os.IsNotExist(rmErr) {
			return
		}
	}

	closeAndClean := func() {
		if closeErr := tmp.Close(); closeErr != nil {
			cleanup()
			return
		}
		cleanup()
	}

	if err := tmp.Chmod(0o600); err != nil {
		closeAndClean()
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		closeAndClean()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		closeAndClean()
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		cleanup()
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Rename(tmpName, expanded); err != nil {
		cleanup()
		return fmt.Errorf("rename temp file to %q: %w", expanded, err)
	}
	return nil
}

// RedactingHandler 包装任意 slog.Handler，自动脱敏敏感字段名与动态注册的 Token / pairCode 文本。
type RedactingHandler struct {
	next    slog.Handler
	mu      *sync.RWMutex
	secrets *[]string
}

// NewRedactingHandler 创建一个带动态敏感词脱敏能力的 slog.Handler。
func NewRedactingHandler(next slog.Handler, initialSecrets ...string) *RedactingHandler {
	list := make([]string, 0, len(initialSecrets))
	for _, s := range initialSecrets {
		if s != "" {
			list = append(list, s)
		}
	}
	return &RedactingHandler{
		next:    next,
		mu:      &sync.RWMutex{},
		secrets: &list,
	}
}

// AddSecret 动态追加需要脱敏的运行时敏感值（例如刚生成的 pairCode 或签发的 relayHostToken）。
func (h *RedactingHandler) AddSecret(secret string) {
	if h == nil || secret == "" {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	*h.secrets = append(*h.secrets, secret)
}

func (h *RedactingHandler) Enabled(ctx context.Context, level slog.Level) bool {
	return h.next.Enabled(ctx, level)
}

func (h *RedactingHandler) Handle(ctx context.Context, r slog.Record) error {
	clean := slog.NewRecord(r.Time, r.Level, h.scrubString(r.Message), r.PC)
	r.Attrs(func(a slog.Attr) bool {
		clean.AddAttrs(h.scrubAttr(a))
		return true
	})
	return h.next.Handle(ctx, clean)
}

func (h *RedactingHandler) WithAttrs(attrs []slog.Attr) slog.Handler {
	scrubbed := make([]slog.Attr, len(attrs))
	for i, a := range attrs {
		scrubbed[i] = h.scrubAttr(a)
	}
	return &RedactingHandler{
		next:    h.next.WithAttrs(scrubbed),
		mu:      h.mu,
		secrets: h.secrets,
	}
}

func (h *RedactingHandler) WithGroup(name string) slog.Handler {
	return &RedactingHandler{
		next:    h.next.WithGroup(name),
		mu:      h.mu,
		secrets: h.secrets,
	}
}

func (h *RedactingHandler) scrubAttr(a slog.Attr) slog.Attr {
	if isSensitiveKey(a.Key) {
		return slog.String(a.Key, "[REDACTED]")
	}
	if a.Value.Kind() == slog.KindString {
		return slog.String(a.Key, h.scrubString(a.Value.String()))
	}
	if a.Value.Kind() == slog.KindAny {
		if errVal, ok := a.Value.Any().(error); ok && errVal != nil {
			return slog.String(a.Key, h.scrubString(errVal.Error()))
		}
	}
	return a
}

func (h *RedactingHandler) scrubString(s string) string {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := s
	for _, secret := range *h.secrets {
		if secret != "" && strings.Contains(out, secret) {
			out = strings.ReplaceAll(out, secret, "[REDACTED]")
		}
	}
	return out
}

func isSensitiveKey(key string) bool {
	lower := strings.ToLower(key)
	for _, kw := range []string{"token", "paircode", "pair_code", "secret", "privkey", "private_key", "key_c2h", "key_h2c", "authorization", "proof"} {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}
