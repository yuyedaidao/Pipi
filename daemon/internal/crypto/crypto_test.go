package crypto

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

// e2eeVectorDoc 对应 protocol/test-vectors/e2ee_v1.json 顶层结构。
type e2eeVectorDoc struct {
	Version int `json:"version"`
	Pairing struct {
		HostID           string `json:"hostId"`
		DeviceID         string `json:"deviceId"`
		PairCode         string `json:"pairCode"`
		PairCodeHashHex  string `json:"pairCodeHashHex"`
		HostPrivKeyHex   string `json:"hostPrivKeyHex"`
		HostPubKeyB64    string `json:"hostPubKeyB64"`
		DevicePrivKeyHex string `json:"devicePrivKeyHex"`
		DevicePubKeyB64  string `json:"devicePubKeyB64"`
		ProofB64         string `json:"proofB64"`
		SharedSecretHex  string `json:"sharedSecretHex"`
		KeyC2HHex        string `json:"keyC2HHex"`
		KeyH2CHex        string `json:"keyH2CHex"`
	} `json:"pairing"`
	Frames []struct {
		Name             string                     `json:"name"`
		Direction        string                     `json:"direction"`
		Envelope         protocol.OuterE2EEEnvelope `json:"envelope"`
		ExpectedAAD      string                     `json:"expectedAAD"`
		ExpectedNonceHex string                     `json:"expectedNonceHex"`
		Plaintext        string                     `json:"plaintext"`
	} `json:"frames"`
	NegativeCases []struct {
		Name                 string     `json:"name"`
		BaseFrameName        string     `json:"baseFrameName"`
		MutatedTo            string     `json:"mutatedTo"`
		UseKey               string     `json:"useKey"`
		CounterSequence      []uint64   `json:"counterSequence"`
		EpochCounterSequence [][]uint64 `json:"epochCounterSequence"`
		FailAtIndex          int        `json:"failAtIndex"`
		ExpectedError        string     `json:"expectedError"`
	} `json:"negativeCases"`
}

func repoRoot(t *testing.T) string {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("failed to resolve test file path")
	}
	return filepath.Clean(filepath.Join(filepath.Dir(file), "..", "..", ".."))
}

func loadE2EEGoldenVector(t *testing.T) e2eeVectorDoc {
	t.Helper()
	vecPath := filepath.Join(repoRoot(t), "protocol", "test-vectors", "e2ee_v1.json")
	raw, err := os.ReadFile(vecPath)
	if err != nil {
		t.Fatalf("read %s: %v", vecPath, err)
	}
	var doc e2eeVectorDoc
	if unmarshalErr := json.Unmarshal(raw, &doc); unmarshalErr != nil {
		t.Fatalf("unmarshal e2ee_v1.json: %v", unmarshalErr)
	}
	if doc.Version != protocol.ProtocolVersion {
		t.Fatalf("unexpected vector version: got %d, want %d", doc.Version, protocol.ProtocolVersion)
	}
	return doc
}

func assertErrorCode(t *testing.T, err error, want protocol.ErrorCode) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected error with code %s, got nil", want)
	}
	got, ok := ErrorCodeOf(err)
	if !ok || got != want {
		t.Fatalf("error code mismatch: want %s, got (%s, ok=%v), err=%v", want, got, ok, err)
	}
}

// TestGoldenVectorsE2EEV1 完整加载并校验 protocol/test-vectors/e2ee_v1.json 的全部配对、加解密与负向防重放用例。
func TestGoldenVectorsE2EEV1(t *testing.T) {
	vec := loadE2EEGoldenVector(t)
	ctx := context.Background()

	// 1. 校验 X25519 公私钥对解析与 Base64URL 编码
	hostKP, err := NewKeyPairFromPrivateHex(vec.Pairing.HostPrivKeyHex)
	if err != nil {
		t.Fatalf("NewKeyPairFromPrivateHex(host): %v", err)
	}
	if got := hostKP.PublicKeyBase64URL(); got != vec.Pairing.HostPubKeyB64 {
		t.Fatalf("hostPubKeyB64 mismatch: got %q, want %q", got, vec.Pairing.HostPubKeyB64)
	}

	deviceKP, err := NewKeyPairFromPrivateHex(vec.Pairing.DevicePrivKeyHex)
	if err != nil {
		t.Fatalf("NewKeyPairFromPrivateHex(device): %v", err)
	}
	if got := deviceKP.PublicKeyBase64URL(); got != vec.Pairing.DevicePubKeyB64 {
		t.Fatalf("devicePubKeyB64 mismatch: got %q, want %q", got, vec.Pairing.DevicePubKeyB64)
	}

	parsedHostPub, err := ParsePublicKeyBase64URL(vec.Pairing.HostPubKeyB64)
	if err != nil {
		t.Fatalf("ParsePublicKeyBase64URL(host): %v", err)
	}
	parsedDevicePub, err := ParsePublicKeyBase64URL(vec.Pairing.DevicePubKeyB64)
	if err != nil {
		t.Fatalf("ParsePublicKeyBase64URL(device): %v", err)
	}

	// 2. 校验双向 ECDH 共享密钥一致性
	hostShared, err := DeriveSharedSecret(hostKP.PrivateKey(), parsedDevicePub)
	if err != nil {
		t.Fatalf("DeriveSharedSecret(host): %v", err)
	}
	deviceShared, err := DeriveSharedSecret(deviceKP.PrivateKey(), parsedHostPub)
	if err != nil {
		t.Fatalf("DeriveSharedSecret(device): %v", err)
	}
	if !bytes.Equal(hostShared, deviceShared) {
		t.Fatal("host and device ECDH shared secrets differ")
	}
	if gotHex := hex.EncodeToString(hostShared); gotHex != vec.Pairing.SharedSecretHex {
		t.Fatalf("sharedSecretHex mismatch: got %s, want %s", gotHex, vec.Pairing.SharedSecretHex)
	}

	// 3. 校验 pairCodeHash 与 HMAC-SHA256 配对 Proof
	gotHash, err := HashPairCode(vec.Pairing.PairCode)
	if err != nil {
		t.Fatalf("HashPairCode: %v", err)
	}
	if gotHash != vec.Pairing.PairCodeHashHex {
		t.Fatalf("pairCodeHashHex mismatch: got %s, want %s", gotHash, vec.Pairing.PairCodeHashHex)
	}

	gotProof, err := ComputePairingProof(
		vec.Pairing.PairCode,
		vec.Pairing.HostID,
		vec.Pairing.DeviceID,
		vec.Pairing.DevicePubKeyB64,
	)
	if err != nil {
		t.Fatalf("ComputePairingProof: %v", err)
	}
	if gotProof != vec.Pairing.ProofB64 {
		t.Fatalf("proofB64 mismatch: got %q, want %q", gotProof, vec.Pairing.ProofB64)
	}
	if verifyErr := VerifyPairingProof(
		vec.Pairing.PairCode,
		vec.Pairing.HostID,
		vec.Pairing.DeviceID,
		vec.Pairing.DevicePubKeyB64,
		vec.Pairing.ProofB64,
	); verifyErr != nil {
		t.Fatalf("VerifyPairingProof failed on golden proof: %v", verifyErr)
	}

	// 4. 校验 HKDF-SHA256 双向对称密钥派生
	hostKeys, err := DeriveSessionKeys(hostKP.PrivateKey(), parsedDevicePub, vec.Pairing.PairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys(host): %v", err)
	}
	deviceKeys, err := DeriveSessionKeys(deviceKP.PrivateKey(), parsedHostPub, vec.Pairing.PairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys(device): %v", err)
	}
	if hostKeys != deviceKeys {
		t.Fatal("host and device derived different SessionKeys")
	}
	if gotC2H := hex.EncodeToString(hostKeys.KeyC2H[:]); gotC2H != vec.Pairing.KeyC2HHex {
		t.Fatalf("keyC2HHex mismatch: got %s, want %s", gotC2H, vec.Pairing.KeyC2HHex)
	}
	if gotH2C := hex.EncodeToString(hostKeys.KeyH2C[:]); gotH2C != vec.Pairing.KeyH2CHex {
		t.Fatalf("keyH2CHex mismatch: got %s, want %s", gotH2C, vec.Pairing.KeyH2CHex)
	}

	// 5. 校验全部正向加密帧（Nonce、AAD、确定性密文与解密明文）
	framesByName := make(map[string]protocol.OuterE2EEEnvelope, len(vec.Frames))
	plainByName := make(map[string]string, len(vec.Frames))
	for _, f := range vec.Frames {
		framesByName[f.Name] = f.Envelope
		plainByName[f.Name] = f.Plaintext

		t.Run("frame/"+f.Name, func(t *testing.T) {
			nonce, nonceErr := BuildNonce(f.Envelope.Epoch, f.Envelope.Counter)
			if nonceErr != nil {
				t.Fatalf("BuildNonce: %v", nonceErr)
			}
			if gotNonceHex := hex.EncodeToString(nonce[:]); gotNonceHex != f.ExpectedNonceHex {
				t.Fatalf("nonce mismatch: got %s, want %s", gotNonceHex, f.ExpectedNonceHex)
			}

			aad := BuildAAD(f.Envelope.Kind, f.Envelope.From, f.Envelope.To)
			if string(aad) != f.ExpectedAAD {
				t.Fatalf("AAD mismatch: got %q, want %q", string(aad), f.ExpectedAAD)
			}
			if protoAAD := string(f.Envelope.BuildAAD()); protoAAD != f.ExpectedAAD {
				t.Fatalf("OuterE2EEEnvelope.BuildAAD mismatch: got %q, want %q", protoAAD, f.ExpectedAAD)
			}

			var dirKey [KeySize]byte
			var receiverRole Role
			var receiverLocalID, receiverPeerID string
			switch f.Direction {
			case "c2h":
				dirKey = hostKeys.KeyC2H
				receiverRole = RoleHost
				receiverLocalID = vec.Pairing.HostID
				receiverPeerID = vec.Pairing.DeviceID
			case "h2c":
				dirKey = hostKeys.KeyH2C
				receiverRole = RoleClient
				receiverLocalID = vec.Pairing.DeviceID
				receiverPeerID = vec.Pairing.HostID
			default:
				t.Fatalf("unknown frame direction %q", f.Direction)
			}

			sealed, sealErr := SealFrame(
				dirKey,
				f.Envelope.From,
				f.Envelope.To,
				f.Envelope.Epoch,
				f.Envelope.Counter,
				[]byte(f.Plaintext),
			)
			if sealErr != nil {
				t.Fatalf("SealFrame: %v", sealErr)
			}
			if sealed != f.Envelope {
				t.Fatalf("SealFrame deterministic envelope mismatch:\ngot:  %+v\nwant: %+v", sealed, f.Envelope)
			}

			opened, openErr := OpenFrame(dirKey, f.Envelope)
			if openErr != nil {
				t.Fatalf("OpenFrame: %v", openErr)
			}
			if string(opened) != f.Plaintext {
				t.Fatalf("OpenFrame plaintext mismatch:\ngot:  %s\nwant: %s", string(opened), f.Plaintext)
			}

			// 同时经由带状态的 Session.OpenInner 完整验算内层业务信封解析
			recvSess, sessErr := NewSession(SessionConfig{
				Role:    receiverRole,
				LocalID: receiverLocalID,
				PeerID:  receiverPeerID,
				Keys:    hostKeys,
				Store:   NewMemoryEpochStore(),
			})
			if sessErr != nil {
				t.Fatalf("NewSession: %v", sessErr)
			}
			inner, innerErr := recvSess.OpenInner(ctx, f.Envelope)
			if innerErr != nil {
				t.Fatalf("Session.OpenInner: %v", innerErr)
			}
			if validateErr := inner.Validate(); validateErr != nil {
				t.Fatalf("decrypted InnerEnvelope.Validate: %v", validateErr)
			}
		})
	}

	// 6. 校验全部负向安全用例
	for _, nc := range vec.NegativeCases {
		t.Run("negative/"+nc.Name, func(t *testing.T) {
			wantCode := protocol.ErrorCode(nc.ExpectedError)

			switch {
			case nc.MutatedTo != "":
				baseEnv, ok := framesByName[nc.BaseFrameName]
				if !ok {
					t.Fatalf("unknown baseFrameName %q", nc.BaseFrameName)
				}
				tampered := baseEnv
				tampered.To = nc.MutatedTo

				// 同时覆盖底层 AEAD AAD 校验失败与状态机会话路由校验失败两条路径
				_, frameErr := OpenFrame(hostKeys.KeyC2H, tampered)
				assertErrorCode(t, frameErr, wantCode)
				if !errors.Is(frameErr, ErrDecryptFailed) {
					t.Fatalf("expected errors.Is(..., ErrDecryptFailed), got %v", frameErr)
				}

				hostSess, sessErr := NewSession(SessionConfig{
					Role:    RoleHost,
					LocalID: vec.Pairing.HostID,
					PeerID:  vec.Pairing.DeviceID,
					Keys:    hostKeys,
				})
				if sessErr != nil {
					t.Fatalf("NewSession: %v", sessErr)
				}
				_, openErr := hostSess.Open(ctx, tampered)
				assertErrorCode(t, openErr, wantCode)

			case nc.UseKey != "":
				baseEnv, ok := framesByName[nc.BaseFrameName]
				if !ok {
					t.Fatalf("unknown baseFrameName %q", nc.BaseFrameName)
				}
				var wrongKey [KeySize]byte
				switch nc.UseKey {
				case "keyH2C":
					wrongKey = hostKeys.KeyH2C
				case "keyC2H":
					wrongKey = hostKeys.KeyC2H
				default:
					t.Fatalf("unknown useKey %q", nc.UseKey)
				}
				_, frameErr := OpenFrame(wrongKey, baseEnv)
				assertErrorCode(t, frameErr, wantCode)

			case len(nc.CounterSequence) > 0:
				hostSess, sessErr := NewSession(SessionConfig{
					Role:    RoleHost,
					LocalID: vec.Pairing.HostID,
					PeerID:  vec.Pairing.DeviceID,
					Keys:    hostKeys,
					Store:   NewMemoryEpochStore(),
				})
				if sessErr != nil {
					t.Fatalf("NewSession: %v", sessErr)
				}
				samplePlain := []byte(plainByName["client_to_host_prompt"])
				for idx, counter := range nc.CounterSequence {
					frame, sealErr := SealFrame(
						hostKeys.KeyC2H,
						vec.Pairing.DeviceID,
						vec.Pairing.HostID,
						1,
						counter,
						samplePlain,
					)
					if sealErr != nil {
						t.Fatalf("SealFrame step %d: %v", idx, sealErr)
					}
					_, openErr := hostSess.Open(ctx, frame)
					if idx == nc.FailAtIndex {
						assertErrorCode(t, openErr, wantCode)
						if !errors.Is(openErr, ErrReplayDetected) {
							t.Fatalf("expected errors.Is(..., ErrReplayDetected), got %v", openErr)
						}
					} else if openErr != nil {
						t.Fatalf("unexpected error before failAtIndex at step %d: %v", idx, openErr)
					}
				}

			case len(nc.EpochCounterSequence) > 0:
				store := NewMemoryEpochStore()
				hostSess, sessErr := NewSession(SessionConfig{
					Role:    RoleHost,
					LocalID: vec.Pairing.HostID,
					PeerID:  vec.Pairing.DeviceID,
					Keys:    hostKeys,
					Store:   store,
				})
				if sessErr != nil {
					t.Fatalf("NewSession: %v", sessErr)
				}
				samplePlain := []byte(plainByName["client_to_host_prompt"])
				for idx, pair := range nc.EpochCounterSequence {
					if len(pair) != 2 {
						t.Fatalf("invalid epochCounter pair at index %d: %v", idx, pair)
					}
					if pair[0] > math.MaxUint32 {
						t.Fatalf("epoch overflow in test vector: %d", pair[0])
					}
					epoch := uint32(pair[0])
					counter := pair[1]

					frame, sealErr := SealFrame(
						hostKeys.KeyC2H,
						vec.Pairing.DeviceID,
						vec.Pairing.HostID,
						epoch,
						counter,
						samplePlain,
					)
					if sealErr != nil {
						t.Fatalf("SealFrame step %d: %v", idx, sealErr)
					}
					_, openErr := hostSess.Open(ctx, frame)
					if idx == nc.FailAtIndex {
						assertErrorCode(t, openErr, wantCode)
					} else if openErr != nil {
						t.Fatalf("unexpected error before failAtIndex at step %d: %v", idx, openErr)
					}
				}

			default:
				t.Fatalf("unhandled negative test case structure: %+v", nc)
			}
		})
	}
}

type failingEpochStore struct {
	failSend bool
	failRecv bool
}

func (f failingEpochStore) SaveSendEpoch(_ context.Context, _ string, _ uint32) error {
	if f.failSend {
		return errors.New("simulated sqlite write error on send_epoch")
	}
	return nil
}

func (f failingEpochStore) SaveRecvEpoch(_ context.Context, _ string, _ uint32) error {
	if f.failRecv {
		return errors.New("simulated sqlite write error on recv_epoch")
	}
	return nil
}

// TestSessionPersistentEpochLifecycleAndCrashRecovery 验证跨重启持久化 epoch 自增、同代际重放阻断、伪造高代际防污染与写盘失败闭锁。
func TestSessionPersistentEpochLifecycleAndCrashRecovery(t *testing.T) {
	ctx := context.Background()

	hostKP, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair(host): %v", err)
	}
	clientKP, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair(client): %v", err)
	}
	pairCode, err := GeneratePairCode()
	if err != nil {
		t.Fatalf("GeneratePairCode: %v", err)
	}

	const (
		hostID   = "host-uuid-001"
		clientID = "device-uuid-001"
	)

	proof, err := ComputePairingProof(pairCode, hostID, clientID, clientKP.PublicKeyBase64URL())
	if err != nil {
		t.Fatalf("ComputePairingProof: %v", err)
	}
	if verifyErr := VerifyPairingProof(pairCode, hostID, clientID, clientKP.PublicKeyBase64URL(), proof); verifyErr != nil {
		t.Fatalf("VerifyPairingProof: %v", verifyErr)
	}

	hostKeys, err := DeriveSessionKeys(hostKP.PrivateKey(), clientKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys(host): %v", err)
	}
	clientKeys, err := DeriveSessionKeys(clientKP.PrivateKey(), hostKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys(client): %v", err)
	}

	hostStore := NewMemoryEpochStore()
	clientStore := NewMemoryEpochStore()

	hostSess, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: hostID,
		PeerID:  clientID,
		Keys:    hostKeys,
		Store:   hostStore,
	})
	if err != nil {
		t.Fatalf("NewSession(host): %v", err)
	}
	clientSess, err := NewSession(SessionConfig{
		Role:    RoleClient,
		LocalID: clientID,
		PeerID:  hostID,
		Keys:    clientKeys,
		Store:   clientStore,
	})
	if err != nil {
		t.Fatalf("NewSession(client): %v", err)
	}

	// 未调用 AdvanceSendEpoch 前严禁加密发送，杜绝 epoch=0 或未落盘发送
	if _, sealErr := clientSess.Seal([]byte("premature")); !errors.Is(sealErr, ErrSendEpochNotReady) {
		t.Fatalf("expected ErrSendEpochNotReady before AdvanceSendEpoch, got %v", sealErr)
	}

	clientEpoch1, err := clientSess.AdvanceSendEpoch(ctx)
	if err != nil || clientEpoch1 != 1 {
		t.Fatalf("AdvanceSendEpoch(client) want 1, got (%d, %v)", clientEpoch1, err)
	}
	if persistedSend, _ := clientStore.Epochs(hostID); persistedSend != 1 {
		t.Fatalf("client persisted send_epoch want 1, got %d", persistedSend)
	}

	// Client 发送两帧内层消息 (epoch=1, counter=1), (epoch=1, counter=2)
	helloMsg, err := protocol.NewInnerEnvelope("msg_hello", protocol.TypeHostHello, nil, 1797600000000, protocol.HostHelloPayload{
		DeviceID:   clientID,
		AppVersion: "0.1.0",
		Platform:   "ios",
	})
	if err != nil {
		t.Fatalf("NewInnerEnvelope: %v", err)
	}
	frame1, err := clientSess.SealInner(helloMsg)
	if err != nil {
		t.Fatalf("clientSess.SealInner(1): %v", err)
	}
	if frame1.Epoch != 1 || frame1.Counter != 1 {
		t.Fatalf("frame1 nonce want (1,1), got (%d,%d)", frame1.Epoch, frame1.Counter)
	}
	frame2, err := clientSess.SealInner(helloMsg)
	if err != nil {
		t.Fatalf("clientSess.SealInner(2): %v", err)
	}
	if frame2.Epoch != 1 || frame2.Counter != 2 {
		t.Fatalf("frame2 nonce want (1,2), got (%d,%d)", frame2.Epoch, frame2.Counter)
	}

	gotInner1, err := hostSess.OpenInner(ctx, frame1)
	if err != nil {
		t.Fatalf("hostSess.OpenInner(frame1): %v", err)
	}
	if gotInner1.ID != "msg_hello" || gotInner1.Type != protocol.TypeHostHello {
		t.Fatalf("unexpected inner envelope: %+v", gotInner1)
	}
	if _, persistedRecv := hostStore.Epochs(clientID); persistedRecv != 1 {
		t.Fatalf("host persisted recv_epoch want 1, got %d", persistedRecv)
	}

	// 防 DoS 校验：攻击者伪造 epoch=9999 的垃圾密文包，不得污染 hostSess 的防重放窗口！
	forgedHighEpoch := frame2
	forgedHighEpoch.Epoch = 9999
	forgedHighEpoch.Counter = 888
	_, forgedErr := hostSess.Open(ctx, forgedHighEpoch)
	assertErrorCode(t, forgedErr, protocol.ErrE2EEDecryptFailed)

	// 合法的 frame2 (epoch=1, counter=2) 依然必须正常通过！
	if _, openErr := hostSess.OpenInner(ctx, frame2); openErr != nil {
		t.Fatalf("forged high-epoch packet poisoned replay window: frame2 failed with %v", openErr)
	}

	// 模拟宿主机 pipid 进程崩溃重启：从 SQLite 仅恢复 persistedSendEpoch / persistedRecvEpoch（无每帧 counter）
	hostSavedSend, hostSavedRecv := hostStore.Epochs(clientID)
	restartedHost, err := NewSession(SessionConfig{
		Role:               RoleHost,
		LocalID:            hostID,
		PeerID:             clientID,
		Keys:               hostKeys,
		PersistedSendEpoch: hostSavedSend,
		PersistedRecvEpoch: hostSavedRecv,
		Store:              hostStore,
	})
	if err != nil {
		t.Fatalf("NewSession(restartedHost): %v", err)
	}

	// 重启后攻击者重放旧连接已截获的 frame1 (1,1) 或同 epoch 后续帧 (1,3)，均必须被严格拦截为 REPLAY_DETECTED！
	_, replayAfterRestartErr := restartedHost.Open(ctx, frame1)
	assertErrorCode(t, replayAfterRestartErr, protocol.ErrReplayDetected)

	frame3SameEpoch, err := clientSess.SealInner(helloMsg)
	if err != nil {
		t.Fatalf("clientSess.SealInner(3): %v", err)
	}
	_, staleEpochErr := restartedHost.Open(ctx, frame3SameEpoch)
	assertErrorCode(t, staleEpochErr, protocol.ErrReplayDetected)

	// 客户端收到 REPLAY_DETECTED 或重连后执行 AdvanceSendEpoch (1 -> 2, counter -> 1)，立即恢复正常通信
	clientEpoch2, err := clientSess.AdvanceSendEpoch(ctx)
	if err != nil || clientEpoch2 != 2 {
		t.Fatalf("client AdvanceSendEpoch(2): got (%d, %v)", clientEpoch2, err)
	}
	frameEpoch2, err := clientSess.SealInner(helloMsg)
	if err != nil {
		t.Fatalf("clientSess.SealInner(epoch2): %v", err)
	}
	if frameEpoch2.Epoch != 2 || frameEpoch2.Counter != 1 {
		t.Fatalf("frameEpoch2 want (2,1), got (%d,%d)", frameEpoch2.Epoch, frameEpoch2.Counter)
	}
	if _, recoverErr := restartedHost.OpenInner(ctx, frameEpoch2); recoverErr != nil {
		t.Fatalf("restartedHost failed to accept bumped epoch=2 frame: %v", recoverErr)
	}
	if _, persistedRecv := hostStore.Epochs(clientID); persistedRecv != 2 {
		t.Fatalf("restartedHost persisted recv_epoch want 2, got %d", persistedRecv)
	}

	// 验证 EpochStore 写盘失败时必须闭锁（Fail-Closed）：既不能允许发送新帧，也不能推进接收游标
	failSendSess, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: hostID,
		PeerID:  clientID,
		Keys:    hostKeys,
		Store:   failingEpochStore{failSend: true},
	})
	if err != nil {
		t.Fatalf("NewSession(failSendSess): %v", err)
	}
	if _, advErr := failSendSess.AdvanceSendEpoch(ctx); advErr == nil {
		t.Fatal("expected AdvanceSendEpoch to fail when store write fails")
	}
	if _, sealErr := failSendSess.Seal([]byte("must-block")); !errors.Is(sealErr, ErrSendEpochNotReady) {
		t.Fatalf("expected Seal to remain blocked after failed AdvanceSendEpoch, got %v", sealErr)
	}

	failRecvSess, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: hostID,
		PeerID:  clientID,
		Keys:    hostKeys,
		Store:   failingEpochStore{failRecv: true},
	})
	if err != nil {
		t.Fatalf("NewSession(failRecvSess): %v", err)
	}
	if _, recvErr := failRecvSess.Open(ctx, frame1); recvErr == nil {
		t.Fatal("expected Open to fail when SaveRecvEpoch fails")
	}
	if snap := failRecvSess.Snapshot(); snap.LastRecvEpoch != 0 || snap.LastRecvCounter != 0 {
		t.Fatalf("recv cursor must not advance when SaveRecvEpoch fails: %+v", snap)
	}
}

// TestBoundaryConditionsAndRedaction 验证整数溢出防护、密钥轮换预警、非法输入拒绝与密钥日志脱敏。
func TestBoundaryConditionsAndRedaction(t *testing.T) {
	ctx := context.Background()

	kp, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair: %v", err)
	}
	peerKP, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair(peer): %v", err)
	}
	pairCode, err := GeneratePairCode()
	if err != nil {
		t.Fatalf("GeneratePairCode: %v", err)
	}
	keys, err := DeriveSessionKeys(kp.PrivateKey(), peerKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys: %v", err)
	}

	// 1. 验证 String() / GoString() 脱敏，防止日志打印私钥或对称密钥
	privHex := hex.EncodeToString(kp.PrivateKeyBytes())
	c2hHex := hex.EncodeToString(keys.KeyC2H[:])
	h2cHex := hex.EncodeToString(keys.KeyH2C[:])
	formatted := fmt.Sprintf("%s | %v | %#v | %s | %v | %#v", kp, kp, kp, keys, keys, keys)
	for _, secret := range []string{privHex, c2hHex, h2cHex} {
		if strings.Contains(formatted, secret) {
			t.Fatalf("secret leaked in formatted output: %s", formatted)
		}
	}

	// 2. 验证全零低阶 X25519 公钥被标准库 ECDH 严格拒绝
	var zeroPubBytes [KeySize]byte
	lowOrderPub, err := ParsePublicKeyBytes(zeroPubBytes[:])
	if err != nil {
		t.Fatalf("ParsePublicKeyBytes(zero): %v", err)
	}
	if _, ecdhErr := DeriveSharedSecret(kp.PrivateKey(), lowOrderPub); ecdhErr == nil {
		t.Fatal("expected all-zero X25519 public key to be rejected by ECDH")
	}

	// 3. 验证配对证明篡改（错 pairCode / 错 hostId / 带 padding proof）统一返回 PAIR_CODE_INVALID
	pubB64 := peerKP.PublicKeyBase64URL()
	validProof, err := ComputePairingProof(pairCode, "host-a", "dev-a", pubB64)
	if err != nil {
		t.Fatalf("ComputePairingProof: %v", err)
	}
	wrongHostErr := VerifyPairingProof(pairCode, "host-b", "dev-a", pubB64, validProof)
	assertErrorCode(t, wrongHostErr, protocol.ErrPairCodeInvalid)

	paddedProofErr := VerifyPairingProof(pairCode, "host-a", "dev-a", pubB64, validProof+"=")
	assertErrorCode(t, paddedProofErr, protocol.ErrPairCodeInvalid)

	// 4. 验证 epoch 接近上限告警与 uint32 耗尽阻断（严禁回绕至 0 导致 Nonce 重用）
	var logBuf bytes.Buffer
	warnLogger := slog.New(slog.NewTextHandler(&logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	nearLimitSess, err := NewSession(SessionConfig{
		Role:               RoleHost,
		LocalID:            "host-a",
		PeerID:             "dev-a",
		Keys:               keys,
		PersistedSendEpoch: math.MaxUint32 - 1,
		Logger:             warnLogger,
	})
	if err != nil {
		t.Fatalf("NewSession(nearLimit): %v", err)
	}
	if !nearLimitSess.NeedsKeyRotation() {
		t.Fatal("expected NeedsKeyRotation() == true near uint32 max")
	}
	lastEpoch, err := nearLimitSess.AdvanceSendEpoch(ctx)
	if err != nil || lastEpoch != math.MaxUint32 {
		t.Fatalf("AdvanceSendEpoch to MaxUint32 failed: (%d, %v)", lastEpoch, err)
	}
	if !strings.Contains(logBuf.String(), "approaching uint32 limit") {
		t.Fatalf("expected key rotation warning in logs, got: %s", logBuf.String())
	}
	if _, overflowErr := nearLimitSess.AdvanceSendEpoch(ctx); !errors.Is(overflowErr, ErrEpochExhausted) {
		t.Fatalf("expected ErrEpochExhausted at MaxUint32, got %v", overflowErr)
	}

	// 5. 验证单连接内 counter 达到 MaxUint64 时阻断回绕
	nearLimitSess.mu.Lock()
	nearLimitSess.nextSendCounter = math.MaxUint64
	nearLimitSess.mu.Unlock()
	if _, counterErr := nearLimitSess.Seal([]byte("overflow")); !errors.Is(counterErr, ErrCounterExhausted) {
		t.Fatalf("expected ErrCounterExhausted at MaxUint64, got %v", counterErr)
	}

	// 6. 验证 SessionKeys.Zero() 彻底清零内存
	keysCopy := keys
	keysCopy.Zero()
	var zeroKey [KeySize]byte
	if keysCopy.KeyC2H != zeroKey || keysCopy.KeyH2C != zeroKey {
		t.Fatal("SessionKeys.Zero() did not wipe key bytes")
	}
	var nilKeys *SessionKeys
	nilKeys.Zero()
}

// TestDefensiveErrorBranches 覆盖所有输入边界防御与错误包装分支，确保异常路径稳定无 panic。
func TestDefensiveErrorBranches(t *testing.T) {
	ctx := context.Background()

	// 1. Error 格式化与解包防御
	var nilErr *Error
	if nilErr.Error() != "<nil>" || nilErr.Unwrap() != nil {
		t.Fatal("nil *Error methods misbehaved")
	}
	plainCryptoErr := &Error{Code: protocol.ErrReplayDetected, Message: "replay"}
	if !strings.Contains(plainCryptoErr.Error(), "REPLAY_DETECTED: replay") {
		t.Fatalf("unexpected Error.Error(): %s", plainCryptoErr.Error())
	}
	if _, ok := ErrorCodeOf(errors.New("unrelated")); ok {
		t.Fatal("expected ErrorCodeOf(unrelated) == false")
	}

	// 2. KeyPair / 公钥 / PairCode 边界校验
	var nilKP *KeyPair
	if nilKP.PrivateKey() != nil || nilKP.PublicKey() != nil || nilKP.PrivateKeyBytes() != nil || nilKP.PublicKeyBytes() != nil || nilKP.PublicKeyBase64URL() != "" {
		t.Fatal("nil *KeyPair getters must return zero values")
	}
	kp, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair: %v", err)
	}
	if len(kp.PublicKeyBytes()) != KeySize {
		t.Fatalf("expected %d public key bytes", KeySize)
	}
	b64Pub, err := EncodePublicKeyBase64URL(kp.PublicKey())
	if err != nil || b64Pub != kp.PublicKeyBase64URL() {
		t.Fatalf("EncodePublicKeyBase64URL mismatch: (%q, %v)", b64Pub, err)
	}
	if _, encErr := EncodePublicKeyBase64URL(nil); !errors.Is(encErr, ErrInvalidKeyLength) {
		t.Fatalf("expected ErrInvalidKeyLength for nil pubkey, got %v", encErr)
	}
	if _, kpErr := NewKeyPairFromPrivateBytes([]byte{1, 2, 3}); !errors.Is(kpErr, ErrInvalidKeyLength) {
		t.Fatalf("expected ErrInvalidKeyLength, got %v", kpErr)
	}
	if _, hexErr := NewKeyPairFromPrivateHex("zz-not-hex"); hexErr == nil {
		t.Fatal("expected invalid hex error")
	}
	if _, pubErr := ParsePublicKeyBytes([]byte{1}); !errors.Is(pubErr, ErrInvalidKeyLength) {
		t.Fatalf("expected ErrInvalidKeyLength, got %v", pubErr)
	}
	if _, b64Err := ParsePublicKeyBase64URL("short"); !errors.Is(b64Err, ErrInvalidBase64URL) {
		t.Fatalf("expected ErrInvalidBase64URL, got %v", b64Err)
	}
	if _, b64Err := ParsePublicKeyBase64URL(strings.Repeat("!", PubKeyBase64URLLen)); !errors.Is(b64Err, ErrInvalidBase64URL) {
		t.Fatalf("expected ErrInvalidBase64URL on bad alphabet, got %v", b64Err)
	}

	if pairErr := ValidatePairCode("short"); !errors.Is(pairErr, ErrInvalidPairCode) {
		t.Fatalf("expected ErrInvalidPairCode on short code, got %v", pairErr)
	}
	if pairErr := ValidatePairCode(strings.Repeat("g", PairCodeHexLen)); !errors.Is(pairErr, ErrInvalidPairCode) {
		t.Fatalf("expected ErrInvalidPairCode on non-hex char, got %v", pairErr)
	}
	if _, hashErr := HashPairCode("bad"); !errors.Is(hashErr, ErrInvalidPairCode) {
		t.Fatalf("expected ErrInvalidPairCode from HashPairCode, got %v", hashErr)
	}

	pairCode, err := GeneratePairCode()
	if err != nil {
		t.Fatalf("GeneratePairCode: %v", err)
	}
	// 大写十六进制配对码同样应通过语法校验
	if upperErr := ValidatePairCode(strings.ToUpper(pairCode)); upperErr != nil {
		t.Fatalf("uppercase hex pairCode must be accepted: %v", upperErr)
	}
	if _, proofErr := ComputePairingProof(pairCode, "", "dev", b64Pub); !errors.Is(proofErr, ErrInvalidPairingProof) {
		t.Fatalf("expected ErrInvalidPairingProof on empty hostId, got %v", proofErr)
	}
	assertErrorCode(t, VerifyPairingProof("bad", "h", "d", b64Pub, "abc"), protocol.ErrPairCodeInvalid)
	assertErrorCode(t, VerifyPairingProof(pairCode, "h", "d", b64Pub, "!!!not_base64!!!"), protocol.ErrPairCodeInvalid)

	if _, secretErr := DeriveSharedSecret(nil, kp.PublicKey()); !errors.Is(secretErr, ErrInvalidKeyLength) {
		t.Fatalf("expected ErrInvalidKeyLength on nil priv, got %v", secretErr)
	}
	if _, kdfErr := DeriveSessionKeysFromSecret([]byte("short"), pairCode); !errors.Is(kdfErr, ErrInvalidKeyLength) {
		t.Fatalf("expected ErrInvalidKeyLength on short sharedSecret, got %v", kdfErr)
	}
	if _, kdfErr := DeriveSessionKeysFromSecret(make([]byte, KeySize), "bad"); !errors.Is(kdfErr, ErrInvalidPairCode) {
		t.Fatalf("expected ErrInvalidPairCode on bad pairCode, got %v", kdfErr)
	}

	// 3. Nonce / AEAD / ReplayWindow / Session 配置边界
	if _, nonceErr := BuildNonce(0, 1); nonceErr == nil {
		t.Fatal("expected BuildNonce(0, 1) to fail")
	}
	if _, nonceErr := BuildNonce(1, 0); nonceErr == nil {
		t.Fatal("expected BuildNonce(1, 0) to fail")
	}

	keys, err := DeriveSessionKeys(kp.PrivateKey(), kp.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys: %v", err)
	}
	if _, _, roleErr := keys.ForRole(Role(99)); roleErr == nil {
		t.Fatal("expected invalid role error")
	}
	if _, sealErr := SealFrame(keys.KeyC2H, "", "to", 1, 1, []byte("{}")); sealErr == nil {
		t.Fatal("expected empty from to fail SealFrame")
	}

	// 短于 16B GCM Tag 的密文与非法外层信封必须映射为 E2EE_DECRYPT_FAILED
	assertErrorCode(t, func() error {
		_, openErr := OpenFrame(keys.KeyC2H, protocol.OuterE2EEEnvelope{V: 2})
		return openErr
	}(), protocol.ErrE2EEDecryptFailed)
	assertErrorCode(t, func() error {
		_, openErr := OpenFrame(keys.KeyC2H, protocol.OuterE2EEEnvelope{
			V:          1,
			Kind:       protocol.OuterKindE2EE,
			From:       "a",
			To:         "b",
			Epoch:      1,
			Counter:    1,
			Ciphertext: "YWJj", // 仅 3 字节，小于 16B GCM tag
		})
		return openErr
	}(), protocol.ErrE2EEDecryptFailed)

	win := NewReplayWindow(1, 5)
	assertErrorCode(t, win.Check(0, 1), protocol.ErrReplayDetected)
	if e, c := win.State(); e != 1 || c != 5 {
		t.Fatalf("unexpected ReplayWindow.State: (%d, %d)", e, c)
	}

	if _, sessErr := NewSession(SessionConfig{Role: Role(0), LocalID: "a", PeerID: "b", Keys: keys}); sessErr == nil {
		t.Fatal("expected invalid role in NewSession to fail")
	}
	if _, sessErr := NewSession(SessionConfig{Role: RoleHost, LocalID: "", PeerID: "b", Keys: keys}); sessErr == nil {
		t.Fatal("expected empty LocalID in NewSession to fail")
	}

	// 验证内层非 JSON 明文在 OpenInner 时映射为 E2EE_DECRYPT_FAILED，且高 recv_epoch 触发轮换预警
	sender, err := NewSession(SessionConfig{
		Role:               RoleClient,
		LocalID:            "dev-1",
		PeerID:             "host-1",
		Keys:               keys,
		PersistedSendEpoch: EpochRotationWarningThreshold,
	})
	if err != nil {
		t.Fatalf("NewSession(sender): %v", err)
	}
	receiver, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: "host-1",
		PeerID:  "dev-1",
		Keys:    keys,
	})
	if err != nil {
		t.Fatalf("NewSession(receiver): %v", err)
	}
	if _, advErr := sender.AdvanceSendEpoch(ctx); advErr != nil {
		t.Fatalf("AdvanceSendEpoch: %v", advErr)
	}
	if _, badInnerSealErr := sender.SealInner(protocol.InnerEnvelope{}); badInnerSealErr == nil {
		t.Fatal("expected invalid InnerEnvelope to fail SealInner")
	}
	nonJSONFrame, err := sender.Seal([]byte("not-a-json-envelope"))
	if err != nil {
		t.Fatalf("sender.Seal: %v", err)
	}
	_, badOpenInnerErr := receiver.OpenInner(ctx, nonJSONFrame)
	assertErrorCode(t, badOpenInnerErr, protocol.ErrE2EEDecryptFailed)
	if !receiver.NeedsKeyRotation() {
		t.Fatal("expected receiver.NeedsKeyRotation() == true after receiving high epoch frame")
	}
}

// TestSessionConcurrentRaceSafety 在高并发读写下配合 -race 检测 Session 的互斥安全与帧完整性。
func TestSessionConcurrentRaceSafety(t *testing.T) {
	ctx := context.Background()
	hostKP, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair(host): %v", err)
	}
	clientKP, err := GenerateKeyPair()
	if err != nil {
		t.Fatalf("GenerateKeyPair(client): %v", err)
	}
	pairCode, err := GeneratePairCode()
	if err != nil {
		t.Fatalf("GeneratePairCode: %v", err)
	}
	keys, err := DeriveSessionKeys(hostKP.PrivateKey(), clientKP.PublicKey(), pairCode)
	if err != nil {
		t.Fatalf("DeriveSessionKeys: %v", err)
	}

	sender, err := NewSession(SessionConfig{
		Role:    RoleClient,
		LocalID: "client-1",
		PeerID:  "host-1",
		Keys:    keys,
		Store:   NewMemoryEpochStore(),
	})
	if err != nil {
		t.Fatalf("NewSession(sender): %v", err)
	}
	receiver, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: "host-1",
		PeerID:  "client-1",
		Keys:    keys,
		Store:   NewMemoryEpochStore(),
	})
	if err != nil {
		t.Fatalf("NewSession(receiver): %v", err)
	}

	if _, advErr := sender.AdvanceSendEpoch(ctx); advErr != nil {
		t.Fatalf("AdvanceSendEpoch: %v", advErr)
	}

	const workers = 8
	const perWorker = 32
	framesCh := make(chan protocol.OuterE2EEEnvelope, workers*perWorker)

	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(workerID int) {
			defer wg.Done()
			for i := 0; i < perWorker; i++ {
				msg := fmt.Appendf(nil, "worker-%d-msg-%d", workerID, i)
				env, sealErr := sender.Seal(msg)
				if sealErr != nil {
					t.Errorf("concurrent Seal failed: %v", sealErr)
					return
				}
				if snap := sender.Snapshot(); !snap.SendEpochReady {
					t.Error("expected SendEpochReady during concurrent Seal")
					return
				}
				framesCh <- env
			}
		}(w)
	}
	wg.Wait()
	close(framesCh)

	// 收集全部并发生成的帧，按 Counter 排序后验证全部唯一且可被接收端严格顺序解密
	collected := make(map[uint64]protocol.OuterE2EEEnvelope, workers*perWorker)
	for env := range framesCh {
		if _, dup := collected[env.Counter]; dup {
			t.Fatalf("duplicate counter %d generated under concurrency", env.Counter)
		}
		collected[env.Counter] = env
	}
	if len(collected) != workers*perWorker {
		t.Fatalf("expected %d unique frames, got %d", workers*perWorker, len(collected))
	}
	for c := uint64(1); c <= workers*perWorker; c++ {
		env, ok := collected[c]
		if !ok {
			t.Fatalf("missing counter %d", c)
		}
		if _, openErr := receiver.Open(ctx, env); openErr != nil {
			t.Fatalf("receiver.Open counter %d failed: %v", c, openErr)
		}
	}
}

func BenchmarkSessionSealAndOpen(b *testing.B) {
	ctx := context.Background()
	hostKP, err := GenerateKeyPair()
	if err != nil {
		b.Fatal(err)
	}
	clientKP, err := GenerateKeyPair()
	if err != nil {
		b.Fatal(err)
	}
	pairCode, err := GeneratePairCode()
	if err != nil {
		b.Fatal(err)
	}
	keys, err := DeriveSessionKeys(hostKP.PrivateKey(), clientKP.PublicKey(), pairCode)
	if err != nil {
		b.Fatal(err)
	}

	sender, err := NewSession(SessionConfig{
		Role:    RoleHost,
		LocalID: "9a1f2b3c-1111-4222-8333-444455556666",
		PeerID:  "7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff",
		Keys:    keys,
	})
	if err != nil {
		b.Fatal(err)
	}
	receiver, err := NewSession(SessionConfig{
		Role:    RoleClient,
		LocalID: "7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff",
		PeerID:  "9a1f2b3c-1111-4222-8333-444455556666",
		Keys:    keys,
	})
	if err != nil {
		b.Fatal(err)
	}
	if _, advErr := sender.AdvanceSendEpoch(ctx); advErr != nil {
		b.Fatal(advErr)
	}

	payload := []byte(`{"v":1,"id":"evt_07","type":"session.event","sessionId":"sess_abc123","ts":1797600001234,"payload":{"seq":7,"kind":"text_delta","turnId":"turn_01","data":{"delta":"你好，Pipi！"}}}`)
	b.ReportAllocs()
	b.SetBytes(int64(len(payload)))
	b.ResetTimer()

	for i := 0; i < b.N; i++ {
		env, sealErr := sender.Seal(payload)
		if sealErr != nil {
			b.Fatal(sealErr)
		}
		if _, openErr := receiver.Open(ctx, env); openErr != nil {
			b.Fatal(openErr)
		}
	}
}
