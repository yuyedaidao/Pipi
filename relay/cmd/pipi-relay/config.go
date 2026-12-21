package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"strings"

	toml "github.com/pelletier/go-toml/v2"
)

// Config 对应 docs/setup-relay.md §3 的 pipi-relay config.toml 结构。
type Config struct {
	Server ServerConfig `toml:"server"`
	Limits LimitsConfig `toml:"limits"`
	APNs   APNsConfig   `toml:"apns"`
}

// ServerConfig 配置监听地址、公网 URL 与 SQLite 数据目录。
type ServerConfig struct {
	Listen    string `toml:"listen"`
	PublicURL string `toml:"public_url"`
	DataDir   string `toml:"data_dir"`
}

// LimitsConfig 配置配对槽位 TTL、失败销毁阈值与单帧字节上限。
type LimitsConfig struct {
	PairTTLSeconds  int   `toml:"pair_ttl_seconds"`
	PairMaxAttempts int   `toml:"pair_max_attempts"`
	MaxFrameBytes   int64 `toml:"max_frame_bytes"`
}

// APNsConfig 配置集中托管的 Apple .p8 Auth Key 与 Bundle ID。
type APNsConfig struct {
	Enabled  bool   `toml:"enabled"`
	BundleID string `toml:"bundle_id"`
	TeamID   string `toml:"team_id"`
	KeyID    string `toml:"key_id"`
	KeyPath  string `toml:"key_path"`
}

// DefaultConfig 返回符合 docs/setup-relay.md 推荐基线的默认配置。
func DefaultConfig() Config {
	return Config{
		Server: ServerConfig{
			Listen:  "127.0.0.1:18443",
			DataDir: "./data",
		},
		Limits: LimitsConfig{
			PairTTLSeconds:  300,
			PairMaxAttempts: 3,
			MaxFrameBytes:   4 * 1024 * 1024,
		},
		APNs: APNsConfig{
			Enabled:  false,
			BundleID: "com.wyq.pipi",
		},
	}
}

// LoadConfig 从指定 TOML 文件加载配置并执行严格未知字段与合法性校验。
func LoadConfig(path string) (Config, error) {
	if strings.TrimSpace(path) == "" {
		return Config{}, errors.New("config path is required")
	}
	raw, err := os.ReadFile(path) // #nosec G304 -- 路径来自用户显式 --config 参数
	if err != nil {
		return Config{}, fmt.Errorf("read config %q: %w", path, err)
	}
	return ParseConfig(raw)
}

// ParseConfig 解析 TOML 字节并在默认配置上覆盖后校验全部字段。
func ParseConfig(raw []byte) (Config, error) {
	cfg := DefaultConfig()
	dec := toml.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cfg); err != nil {
		return Config{}, fmt.Errorf("parse config toml: %w", err)
	}
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// Validate 校验中继配置完整性，防止错误参数在运行期导致安全或可用性问题。
func (c Config) Validate() error {
	if strings.TrimSpace(c.Server.Listen) == "" {
		return errors.New("server.listen must be non-empty")
	}
	if strings.TrimSpace(c.Server.DataDir) == "" {
		return errors.New("server.data_dir must be non-empty")
	}
	if c.Limits.PairTTLSeconds <= 0 || c.Limits.PairTTLSeconds > 3600 {
		return fmt.Errorf("limits.pair_ttl_seconds must be in 1..3600, got %d", c.Limits.PairTTLSeconds)
	}
	if c.Limits.PairMaxAttempts <= 0 || c.Limits.PairMaxAttempts > 10 {
		return fmt.Errorf("limits.pair_max_attempts must be in 1..10, got %d", c.Limits.PairMaxAttempts)
	}
	if c.Limits.MaxFrameBytes < 4096 || c.Limits.MaxFrameBytes > 32*1024*1024 {
		return fmt.Errorf("limits.max_frame_bytes must be in 4096..33554432, got %d", c.Limits.MaxFrameBytes)
	}
	if c.APNs.Enabled {
		if strings.TrimSpace(c.APNs.BundleID) == "" {
			return errors.New("apns.bundle_id is required when apns.enabled=true")
		}
		if strings.TrimSpace(c.APNs.TeamID) == "" {
			return errors.New("apns.team_id is required when apns.enabled=true")
		}
		if strings.TrimSpace(c.APNs.KeyID) == "" {
			return errors.New("apns.key_id is required when apns.enabled=true")
		}
		if strings.TrimSpace(c.APNs.KeyPath) == "" {
			return errors.New("apns.key_path is required when apns.enabled=true")
		}
	}
	return nil
}
