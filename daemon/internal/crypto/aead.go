package crypto

import (
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"strings"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	// NonceSize 为 AES-256-GCM 标准 Nonce 字节长度：uint32_be(epoch) || uint64_be(counter) = 12 字节。
	NonceSize = 12
	// GCMTagSize 为 AES-256-GCM 认证标签长度（16 字节）。
	GCMTagSize = 16
	// EpochRotationWarningThreshold 为 epoch 接近 uint32 上限时的密钥轮换预警阈值（剩余 65535 次重启/重连窗口）。
	EpochRotationWarningThreshold uint32 = math.MaxUint32 - math.MaxUint16
)

const aadPrefix = "pipi:v1:"

// BuildNonce 按 PROTOCOL.md §2.3 构造 12 字节大端序 Nonce：uint32_be(epoch) || uint64_be(counter)。
// 协议规定合法业务帧的 epoch 与 counter 均必须 >= 1。
func BuildNonce(epoch uint32, counter uint64) ([NonceSize]byte, error) {
	var nonce [NonceSize]byte
	if epoch == 0 {
		return nonce, fmt.Errorf("invalid nonce epoch 0: must be >= 1")
	}
	if counter == 0 {
		return nonce, fmt.Errorf("invalid nonce counter 0: must be >= 1")
	}
	binary.BigEndian.PutUint32(nonce[0:4], epoch)
	binary.BigEndian.PutUint64(nonce[4:12], counter)
	return nonce, nil
}

// BuildAAD 按 PROTOCOL.md §2.3 构造附加认证数据（AAD）：UTF-8("pipi:v1:<kind>:<from>:<to>")。
// 性能优化：单次精确容量分配，避免高频流式帧多次字符串拼接分配。
func BuildAAD(kind, from, to string) []byte {
	buf := make([]byte, 0, len(aadPrefix)+len(kind)+1+len(from)+1+len(to))
	buf = append(buf, aadPrefix...)
	buf = append(buf, kind...)
	buf = append(buf, ':')
	buf = append(buf, from...)
	buf = append(buf, ':')
	buf = append(buf, to...)
	return buf
}

func newAEAD(key [KeySize]byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return nil, fmt.Errorf("init aes-256 cipher: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("init aes-256-gcm: %w", err)
	}
	return aead, nil
}

// SealFrame 使用给定 32 字节方向密钥对明文执行无状态 AES-256-GCM 加密并组装外层路由信封。
// 注意：生产发送路径应优先使用带持久化 epoch 保护的 Session.Seal，本函数主要用于底层原语复用与确定性向量验算。
func SealFrame(
	key [KeySize]byte,
	from, to string,
	epoch uint32,
	counter uint64,
	plaintext []byte,
) (protocol.OuterE2EEEnvelope, error) {
	aead, err := newAEAD(key)
	if err != nil {
		return protocol.OuterE2EEEnvelope{}, err
	}
	return sealWithAEAD(aead, from, to, epoch, counter, plaintext)
}

func sealWithAEAD(
	aead cipher.AEAD,
	from, to string,
	epoch uint32,
	counter uint64,
	plaintext []byte,
) (protocol.OuterE2EEEnvelope, error) {
	if from == "" || to == "" {
		return protocol.OuterE2EEEnvelope{}, fmt.Errorf("seal frame: from and to must be non-empty")
	}
	nonce, err := BuildNonce(epoch, counter)
	if err != nil {
		return protocol.OuterE2EEEnvelope{}, err
	}

	aad := BuildAAD(protocol.OuterKindE2EE, from, to)
	sealed := make([]byte, 0, len(plaintext)+aead.Overhead())
	sealed = aead.Seal(sealed, nonce[:], plaintext, aad)

	return protocol.OuterE2EEEnvelope{
		V:          protocol.ProtocolVersion,
		Kind:       protocol.OuterKindE2EE,
		From:       from,
		To:         to,
		Epoch:      epoch,
		Counter:    counter,
		Ciphertext: base64.RawURLEncoding.EncodeToString(sealed),
	}, nil
}

// OpenFrame 使用给定 32 字节方向密钥校验外层信封格式、AAD 绑定并解密 AES-256-GCM 密文（不含状态机重放检查）。
// 任何外层篡改、方向密钥错误或密文损坏均统一返回携带 E2EE_DECRYPT_FAILED 错误码的错误。
func OpenFrame(key [KeySize]byte, env protocol.OuterE2EEEnvelope) ([]byte, error) {
	aead, err := newAEAD(key)
	if err != nil {
		return nil, err
	}
	return openWithAEAD(aead, env)
}

func openWithAEAD(aead cipher.AEAD, env protocol.OuterE2EEEnvelope) ([]byte, error) {
	if err := env.Validate(); err != nil {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "invalid outer e2ee envelope", fmt.Errorf("%w: %w", ErrDecryptFailed, err))
	}
	if strings.ContainsRune(env.Ciphertext, '=') {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "padded base64url ciphertext rejected", ErrInvalidBase64URL)
	}

	nonce, err := BuildNonce(env.Epoch, env.Counter)
	if err != nil {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "invalid e2ee nonce components", fmt.Errorf("%w: %w", ErrDecryptFailed, err))
	}

	rawCiphertext, err := base64.RawURLEncoding.DecodeString(env.Ciphertext)
	if err != nil {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "decode base64url ciphertext", fmt.Errorf("%w: %w", ErrInvalidBase64URL, err))
	}
	if len(rawCiphertext) < aead.Overhead() {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "ciphertext shorter than gcm tag", ErrDecryptFailed)
	}

	aad := BuildAAD(env.Kind, env.From, env.To)
	plaintext := make([]byte, 0, len(rawCiphertext)-aead.Overhead())
	decrypted, err := aead.Open(plaintext, nonce[:], rawCiphertext, aad)
	if err != nil {
		return nil, newProtocolError(protocol.ErrE2EEDecryptFailed, "aes-256-gcm authentication failed", fmt.Errorf("%w: %w", ErrDecryptFailed, err))
	}
	return decrypted, nil
}

// marshalInnerEnvelope 校验并序列化内层业务信封。
func marshalInnerEnvelope(inner protocol.InnerEnvelope) ([]byte, error) {
	if err := inner.Validate(); err != nil {
		return nil, fmt.Errorf("validate inner envelope before encrypt: %w", err)
	}
	raw, err := json.Marshal(inner)
	if err != nil {
		return nil, fmt.Errorf("marshal inner envelope: %w", err)
	}
	return raw, nil
}

// unmarshalInnerEnvelope 反序列化并校验解密得到的内层业务信封。
func unmarshalInnerEnvelope(plaintext []byte) (protocol.InnerEnvelope, error) {
	var inner protocol.InnerEnvelope
	if err := json.Unmarshal(plaintext, &inner); err != nil {
		return protocol.InnerEnvelope{}, fmt.Errorf("unmarshal decrypted inner envelope: %w", err)
	}
	if err := inner.Validate(); err != nil {
		return protocol.InnerEnvelope{}, fmt.Errorf("validate decrypted inner envelope: %w", err)
	}
	return inner, nil
}
