package crypto

import (
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"strings"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	// KeySize 为 X25519 公私钥与 AES-256 对称密钥的统一字节长度（32 字节）。
	KeySize = 32
	// PairCodeRawBytes 为一次性配对随机码的原始熵字节数（256-bit）。
	PairCodeRawBytes = 32
	// PairCodeHexLen 为十六进制编码后的配对码字符长度（64 字符）。
	PairCodeHexLen = 64
	// PubKeyBase64URLLen 为 32 字节公钥经无 padding Base64URL 编码后的固定字符长度（43 字符）。
	PubKeyBase64URLLen = 43

	// HKDFInfoC2H 为客户端到宿主机方向（iOS -> pipid）的 HKDF info 标签。
	HKDFInfoC2H = "pipi-e2ee-v1-c2h"
	// HKDFInfoH2C 为宿主机到客户端方向（pipid -> iOS）的 HKDF info 标签。
	HKDFInfoH2C = "pipi-e2ee-v1-h2c"
)

// Role 标识当前端点在 E2EE 通信中的角色，用于自动绑定发送/接收方向密钥，防止反射攻击。
type Role uint8

const (
	// RoleHost 表示宿主机守护进程（pipid）：发送使用 KeyH2C，接收使用 KeyC2H。
	RoleHost Role = iota + 1
	// RoleClient 表示移动端客户端（iOS App）：发送使用 KeyC2H，接收使用 KeyH2C。
	RoleClient
)

// IsValid 判断角色枚举是否合法。
func (r Role) IsValid() bool {
	return r == RoleHost || r == RoleClient
}

// KeyPair 封装 X25519 静态或临时密钥对。
// 实现 String 与 GoString 脱敏，防止日志误打印私钥。
type KeyPair struct {
	priv *ecdh.PrivateKey
	pub  *ecdh.PublicKey
}

// GenerateKeyPair 使用系统密码学安全随机源生成新的 X25519 密钥对。
func GenerateKeyPair() (*KeyPair, error) {
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("generate x25519 keypair: %w", err)
	}
	return &KeyPair{
		priv: priv,
		pub:  priv.PublicKey(),
	}, nil
}

// NewKeyPairFromPrivateBytes 从 32 字节原始私钥构造 X25519 密钥对。
func NewKeyPairFromPrivateBytes(raw []byte) (*KeyPair, error) {
	if len(raw) != KeySize {
		return nil, fmt.Errorf("%w: expected %d private key bytes, got %d", ErrInvalidKeyLength, KeySize, len(raw))
	}
	priv, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		return nil, fmt.Errorf("parse x25519 private key: %w", err)
	}
	return &KeyPair{
		priv: priv,
		pub:  priv.PublicKey(),
	}, nil
}

// NewKeyPairFromPrivateHex 从 64 位十六进制私钥字符串构造 X25519 密钥对。
func NewKeyPairFromPrivateHex(privHex string) (*KeyPair, error) {
	raw, err := hex.DecodeString(privHex)
	if err != nil {
		return nil, fmt.Errorf("decode private key hex: %w", err)
	}
	return NewKeyPairFromPrivateBytes(raw)
}

// PrivateKey 返回底层标准库 *ecdh.PrivateKey。
func (kp *KeyPair) PrivateKey() *ecdh.PrivateKey {
	if kp == nil {
		return nil
	}
	return kp.priv
}

// PublicKey 返回底层标准库 *ecdh.PublicKey。
func (kp *KeyPair) PublicKey() *ecdh.PublicKey {
	if kp == nil {
		return nil
	}
	return kp.pub
}

// PrivateKeyBytes 返回 32 字节私钥副本。
func (kp *KeyPair) PrivateKeyBytes() []byte {
	if kp == nil || kp.priv == nil {
		return nil
	}
	return kp.priv.Bytes()
}

// PublicKeyBytes 返回 32 字节公钥副本。
func (kp *KeyPair) PublicKeyBytes() []byte {
	if kp == nil || kp.pub == nil {
		return nil
	}
	return kp.pub.Bytes()
}

// PublicKeyBase64URL 返回协议标准无 padding Base64URL 编码的 43 字符公钥。
func (kp *KeyPair) PublicKeyBase64URL() string {
	if kp == nil || kp.pub == nil {
		return ""
	}
	return base64.RawURLEncoding.EncodeToString(kp.pub.Bytes())
}

// String 返回脱敏文本，杜绝 fmt/slog 意外泄露私钥材料。
func (kp *KeyPair) String() string {
	return "crypto.KeyPair[REDACTED]"
}

// GoString 返回脱敏文本，杜绝 %#v 意外泄露私钥材料。
func (kp *KeyPair) GoString() string {
	return "crypto.KeyPair[REDACTED]"
}

// ParsePublicKeyBytes 从 32 字节原始数据解析 X25519 公钥。
func ParsePublicKeyBytes(raw []byte) (*ecdh.PublicKey, error) {
	if len(raw) != KeySize {
		return nil, fmt.Errorf("%w: expected %d public key bytes, got %d", ErrInvalidKeyLength, KeySize, len(raw))
	}
	pub, err := ecdh.X25519().NewPublicKey(raw)
	if err != nil {
		return nil, fmt.Errorf("parse x25519 public key: %w", err)
	}
	return pub, nil
}

// ParsePublicKeyBase64URL 从无 padding Base64URL 字符串解析 32 字节 X25519 公钥。
func ParsePublicKeyBase64URL(encoded string) (*ecdh.PublicKey, error) {
	if len(encoded) != PubKeyBase64URLLen || strings.ContainsRune(encoded, '=') {
		return nil, fmt.Errorf("%w: expected %d-char unpadded base64url public key", ErrInvalidBase64URL, PubKeyBase64URLLen)
	}
	raw, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrInvalidBase64URL, err)
	}
	return ParsePublicKeyBytes(raw)
}

// EncodePublicKeyBase64URL 将 X25519 公钥编码为 43 字符无 padding Base64URL 字符串。
func EncodePublicKeyBase64URL(pub *ecdh.PublicKey) (string, error) {
	if pub == nil {
		return "", fmt.Errorf("%w: nil public key", ErrInvalidKeyLength)
	}
	return base64.RawURLEncoding.EncodeToString(pub.Bytes()), nil
}

// GeneratePairCode 生成 256-bit 一次性随机配对码（64 位小写十六进制字符串）。
func GeneratePairCode() (string, error) {
	var raw [PairCodeRawBytes]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate random pairCode: %w", err)
	}
	return hex.EncodeToString(raw[:]), nil
}

// ValidatePairCode 校验配对码是否为合法的 64 位十六进制字符串。
func ValidatePairCode(pairCode string) error {
	if len(pairCode) != PairCodeHexLen {
		return fmt.Errorf("%w: length %d != %d", ErrInvalidPairCode, len(pairCode), PairCodeHexLen)
	}
	for i := 0; i < len(pairCode); i++ {
		c := pairCode[i]
		isDigit := c >= '0' && c <= '9'
		isLowerHex := c >= 'a' && c <= 'f'
		isUpperHex := c >= 'A' && c <= 'F'
		if !isDigit && !isLowerHex && !isUpperHex {
			return fmt.Errorf("%w: non-hex character at index %d", ErrInvalidPairCode, i)
		}
	}
	return nil
}

// HashPairCode 按 PROTOCOL.md §2.2 计算 hex(SHA-256(UTF-8(pairCode)))。
func HashPairCode(pairCode string) (string, error) {
	if err := ValidatePairCode(pairCode); err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(pairCode))
	return hex.EncodeToString(sum[:]), nil
}

// ComputePairingProof 按 PROTOCOL.md §2.2 计算配对认证标签：
// base64url(HMAC-SHA256(key=UTF-8(pairCode), msg=UTF-8(hostID + deviceID + devicePubKeyB64)))。
func ComputePairingProof(pairCode, hostID, deviceID, devicePubKeyB64 string) (string, error) {
	mac, err := computePairingProofBytes(pairCode, hostID, deviceID, devicePubKeyB64)
	if err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(mac), nil
}

// VerifyPairingProof 使用常量时间比较校验客户端提交的配对 proof；校验失败统一映射为 PAIR_CODE_INVALID。
func VerifyPairingProof(pairCode, hostID, deviceID, devicePubKeyB64, proofB64 string) error {
	expectedMAC, err := computePairingProofBytes(pairCode, hostID, deviceID, devicePubKeyB64)
	if err != nil {
		return newProtocolError(protocol.ErrPairCodeInvalid, "invalid pairing parameters", err)
	}
	if proofB64 == "" || strings.ContainsRune(proofB64, '=') {
		return newProtocolError(protocol.ErrPairCodeInvalid, "malformed pairing proof encoding", ErrInvalidBase64URL)
	}
	gotMAC, err := base64.RawURLEncoding.DecodeString(proofB64)
	if err != nil {
		return newProtocolError(protocol.ErrPairCodeInvalid, "decode pairing proof", fmt.Errorf("%w: %w", ErrInvalidBase64URL, err))
	}
	if !hmac.Equal(expectedMAC, gotMAC) {
		return newProtocolError(protocol.ErrPairCodeInvalid, "pairing proof mismatch", ErrInvalidPairingProof)
	}
	return nil
}

func computePairingProofBytes(pairCode, hostID, deviceID, devicePubKeyB64 string) ([]byte, error) {
	if err := ValidatePairCode(pairCode); err != nil {
		return nil, err
	}
	if hostID == "" || deviceID == "" {
		return nil, fmt.Errorf("%w: hostId and deviceId must be non-empty", ErrInvalidPairingProof)
	}
	if _, err := ParsePublicKeyBase64URL(devicePubKeyB64); err != nil {
		return nil, err
	}

	mac := hmac.New(sha256.New, []byte(pairCode))
	for _, part := range []string{hostID, deviceID, devicePubKeyB64} {
		if _, err := mac.Write([]byte(part)); err != nil {
			return nil, fmt.Errorf("hmac write: %w", err)
		}
	}
	return mac.Sum(nil), nil
}

// SessionKeys 保存配对派生的双向 256-bit AES-GCM 会话密钥。
// 实现 String 与 GoString 脱敏，并提供 Zero 显式擦除方法。
type SessionKeys struct {
	KeyC2H [KeySize]byte // Client (iOS) -> Host (pipid)
	KeyH2C [KeySize]byte // Host (pipid) -> Client (iOS)
}

// ForRole 根据当前端点角色返回对应的 (sendKey, recvKey)。
func (k SessionKeys) ForRole(role Role) (sendKey [KeySize]byte, recvKey [KeySize]byte, err error) {
	switch role {
	case RoleHost:
		return k.KeyH2C, k.KeyC2H, nil
	case RoleClient:
		return k.KeyC2H, k.KeyH2C, nil
	default:
		return sendKey, recvKey, fmt.Errorf("unknown crypto role: %d", role)
	}
}

// Zero 将内存中的双向密钥字节清零。
func (k *SessionKeys) Zero() {
	if k == nil {
		return
	}
	clear(k.KeyC2H[:])
	clear(k.KeyH2C[:])
}

// String 返回脱敏字符串，防止日志泄露会话密钥。
func (k SessionKeys) String() string {
	return "crypto.SessionKeys[REDACTED]"
}

// GoString 返回脱敏字符串，防止 %#v 泄露会话密钥。
func (k SessionKeys) GoString() string {
	return "crypto.SessionKeys[REDACTED]"
}

// DeriveSharedSecret 执行 X25519 ECDH 密钥协商（标准库自动拒绝全零低阶点输出）。
func DeriveSharedSecret(localPriv *ecdh.PrivateKey, peerPub *ecdh.PublicKey) ([]byte, error) {
	if localPriv == nil || peerPub == nil {
		return nil, fmt.Errorf("%w: nil private or public key", ErrInvalidKeyLength)
	}
	secret, err := localPriv.ECDH(peerPub)
	if err != nil {
		return nil, fmt.Errorf("x25519 ecdh failed: %w", err)
	}
	return secret, nil
}

// DeriveSessionKeys 基于本端 X25519 私钥、对端公钥与一次性 pairCode 派生双向 E2EE 对称密钥。
func DeriveSessionKeys(localPriv *ecdh.PrivateKey, peerPub *ecdh.PublicKey, pairCode string) (SessionKeys, error) {
	secret, err := DeriveSharedSecret(localPriv, peerPub)
	if err != nil {
		return SessionKeys{}, err
	}
	defer clear(secret)
	return DeriveSessionKeysFromSecret(secret, pairCode)
}

// DeriveSessionKeysFromSecret 使用给定 32 字节 ECDH 共享密钥与 pairCode 执行 HKDF-SHA256 双向派生。
// 性能优化：仅执行一次 HKDF-Extract 生成 PRK，再分别针对 c2h / h2c 执行两次 HKDF-Expand。
func DeriveSessionKeysFromSecret(sharedSecret []byte, pairCode string) (SessionKeys, error) {
	if len(sharedSecret) != KeySize {
		return SessionKeys{}, fmt.Errorf("%w: shared secret length %d != %d", ErrInvalidKeyLength, len(sharedSecret), KeySize)
	}
	if err := ValidatePairCode(pairCode); err != nil {
		return SessionKeys{}, err
	}

	prk, err := hkdf.Extract(sha256.New, sharedSecret, []byte(pairCode))
	if err != nil {
		return SessionKeys{}, fmt.Errorf("hkdf extract: %w", err)
	}
	defer clear(prk)

	c2hRaw, err := hkdf.Expand(sha256.New, prk, HKDFInfoC2H, KeySize)
	if err != nil {
		return SessionKeys{}, fmt.Errorf("hkdf expand c2h: %w", err)
	}
	defer clear(c2hRaw)

	h2cRaw, err := hkdf.Expand(sha256.New, prk, HKDFInfoH2C, KeySize)
	if err != nil {
		return SessionKeys{}, fmt.Errorf("hkdf expand h2c: %w", err)
	}
	defer clear(h2cRaw)

	var keys SessionKeys
	copy(keys.KeyC2H[:], c2hRaw)
	copy(keys.KeyH2C[:], h2cRaw)
	return keys, nil
}
