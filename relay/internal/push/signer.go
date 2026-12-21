// Package push 实现 pipi-relay 的集中 Apple APNs 推送网关（ADR-05）。
//
// 安全不变量：
//   - Apple .p8 私钥仅驻留于 pipi-relay（文件权限必须严格 0600），绝不分发或日志输出；
//   - ES256 JWT 签发后在内存中缓存 45 分钟自动刷新，避免频繁签名与触发 Apple 限流；
//   - 推送触发接口强制白名单字段校验，拒绝一切代码、Prompt 与 Plan 正文进入推送网关。
package push

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"
)

const defaultJWTCacheTTL = 45 * time.Minute

// Signer 持有 Apple APNs .p8 ECDSA P-256 私钥，并按 45 分钟周期缓存 ES256 Provider JWT。
type Signer struct {
	keyID    string
	teamID   string
	privKey  *ecdsa.PrivateKey
	cacheTTL time.Duration
	now      func() time.Time

	mu        sync.Mutex
	cachedJWT string
	issuedAt  time.Time
}

// String 实现 fmt.Stringer，防止私钥或缓存 JWT 意外泄漏到任何日志。
func (s *Signer) String() string {
	return "[REDACTED APNs Signer]"
}

// LoadSignerFromFile 从本地 .p8 文件加载 ECDSA P-256 私钥并强制检查 0600 安全权限。
func LoadSignerFromFile(keyPath, keyID, teamID string, now func() time.Time) (*Signer, error) {
	if strings.TrimSpace(keyPath) == "" {
		return nil, errors.New("apns key path is required")
	}
	info, err := os.Stat(keyPath)
	if err != nil {
		return nil, fmt.Errorf("stat apns key file: %w", err)
	}
	if !info.Mode().IsRegular() {
		return nil, errors.New("apns key path must be a regular file")
	}
	// 严格要求不能对 group/other 开放任何读/写/执行权限（0600 或更严）。
	if info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("apns key file permissions %04o are too open; must be 0600", info.Mode().Perm())
	}

	pemBytes, err := os.ReadFile(keyPath) // #nosec G304 -- 路径来自管理员显式配置的 config.toml
	if err != nil {
		return nil, fmt.Errorf("read apns key file: %w", err)
	}
	return NewSignerFromPEM(pemBytes, keyID, teamID, now)
}

// NewSignerFromPEM 从 PKCS#8 PEM 字节解析 ECDSA P-256 私钥并构造 Signer。
func NewSignerFromPEM(pemBytes []byte, keyID, teamID string, now func() time.Time) (*Signer, error) {
	if strings.TrimSpace(keyID) == "" || strings.TrimSpace(teamID) == "" {
		return nil, errors.New("apns keyId and teamId are required")
	}
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("failed to decode PEM block from apns key")
	}

	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse PKCS#8 apns key: %w", err)
	}
	ecKey, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("apns key must be an ECDSA private key")
	}
	if ecKey.Curve != elliptic.P256() {
		return nil, errors.New("apns key must use P-256 curve for ES256")
	}

	if now == nil {
		now = time.Now
	}
	return &Signer{
		keyID:    keyID,
		teamID:   teamID,
		privKey:  ecKey,
		cacheTTL: defaultJWTCacheTTL,
		now:      now,
	}, nil
}

// Token 返回有效的 ES256 APNs Provider JWT，在 45 分钟有效期内复用内存缓存。
func (s *Signer) Token() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.now()
	if s.cachedJWT != "" && now.Sub(s.issuedAt) < s.cacheTTL && !now.Before(s.issuedAt) {
		return s.cachedJWT, nil
	}

	jwt, err := s.signAt(now)
	if err != nil {
		return "", err
	}
	s.cachedJWT = jwt
	s.issuedAt = now
	return jwt, nil
}

// PublicKey 返回对应的 ECDSA 公钥（供单元测试验证 ES256 签名正确性）。
func (s *Signer) PublicKey() *ecdsa.PublicKey {
	return &s.privKey.PublicKey
}

func (s *Signer) signAt(now time.Time) (string, error) {
	headerJSON, err := json.Marshal(struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}{
		Alg: "ES256",
		Kid: s.keyID,
	})
	if err != nil {
		return "", fmt.Errorf("marshal jwt header: %w", err)
	}

	claimsJSON, err := json.Marshal(struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
	}{
		Iss: s.teamID,
		Iat: now.Unix(),
	})
	if err != nil {
		return "", fmt.Errorf("marshal jwt claims: %w", err)
	}

	signingInput := base64.RawURLEncoding.EncodeToString(headerJSON) + "." +
		base64.RawURLEncoding.EncodeToString(claimsJSON)

	digest := sha256.Sum256([]byte(signingInput))
	r, sigS, err := ecdsa.Sign(rand.Reader, s.privKey, digest[:])
	if err != nil {
		return "", fmt.Errorf("sign ES256 jwt: %w", err)
	}

	// RFC 7518 §3.4: ES256 签名必须为定长 64 字节 raw R || S（各 32 字节大端左补零），非 ASN.1 DER。
	var rawSig [64]byte
	r.FillBytes(rawSig[:32])
	sigS.FillBytes(rawSig[32:])

	return signingInput + "." + base64.RawURLEncoding.EncodeToString(rawSig[:]), nil
}
