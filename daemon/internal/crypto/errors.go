// Package crypto 实现 Pipi v1 端到端加密（E2EE）密码学引擎与持久化 epoch 防重放状态机。
//
// 核心契约严格遵循 protocol/PROTOCOL.md §2、ADR-03 与 protocol/test-vectors/e2ee_v1.json：
//   - 密钥协商：X25519 ECDH（crypto/ecdh）
//   - 密钥派生：HKDF-SHA256（crypto/hkdf），按 c2h / h2c 双向隔离派生 32B 对称密钥
//   - 配对认证：SHA-256 pairCode 摘要 + HMAC-SHA256 常量时间配对证明校验
//   - 帧加解密：AES-256-GCM，12B Nonce = uint32_be(epoch) || uint64_be(counter)，AAD 绑定外层路由元信息
//   - 防重放：发送端每次启动/重连自增并先落盘 send_epoch；接收端在 GCM 认证通过后推进严格字典序 (epoch, counter)
package crypto

import (
	"errors"
	"fmt"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

// 基础哨兵错误，便于调用方通过 errors.Is 进行精确分支判断。
var (
	ErrInvalidKeyLength    = errors.New("invalid key length")
	ErrInvalidBase64URL    = errors.New("invalid unpadded base64url encoding")
	ErrInvalidPairCode     = errors.New("invalid 64-char hex pairCode")
	ErrInvalidPairingProof = errors.New("pairing proof verification failed")
	ErrDecryptFailed       = errors.New("e2ee frame authentication or decryption failed")
	ErrReplayDetected      = errors.New("e2ee frame replay or non-monotonic (epoch, counter) detected")
	ErrSendEpochNotReady   = errors.New("send epoch not initialized; call AdvanceSendEpoch before sealing")
	ErrEpochExhausted      = errors.New("uint32 epoch exhausted; re-pairing required to rotate keys")
	ErrCounterExhausted    = errors.New("uint64 counter exhausted within current epoch; reconnect to advance epoch")
)

// Error 封装携带标准协议错误码（PROTOCOL.md §7）的密码学层错误。
type Error struct {
	Code    protocol.ErrorCode
	Message string
	Err     error
}

// Error 返回可读的错误描述（绝不包含密钥、pairCode 或业务明文）。
func (e *Error) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Err != nil {
		return fmt.Sprintf("%s: %s: %v", e.Code, e.Message, e.Err)
	}
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

// Unwrap 支持 errors.Is 与 errors.As 向底层哨兵错误穿透。
func (e *Error) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

func newProtocolError(code protocol.ErrorCode, msg string, cause error) error {
	return &Error{
		Code:    code,
		Message: msg,
		Err:     cause,
	}
}

// ErrorCodeOf 提取错误链中关联的协议标准错误码（如 E2EE_DECRYPT_FAILED、REPLAY_DETECTED、PAIR_CODE_INVALID）。
func ErrorCodeOf(err error) (protocol.ErrorCode, bool) {
	var cryptoErr *Error
	if errors.As(err, &cryptoErr) && cryptoErr != nil && cryptoErr.Code != "" {
		return cryptoErr.Code, true
	}
	return "", false
}
