package protocol

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"testing"
)

type protocolFramesVector struct {
	Version            int             `json:"version"`
	QRPairing          json.RawMessage `json:"qrPairing"`
	CompactPairingLink string          `json:"compactPairingLink"`
	InnerMessages      []struct {
		Name    string          `json:"name"`
		Message json.RawMessage `json:"message"`
	} `json:"innerMessages"`
	APNsPayload json.RawMessage `json:"apnsPayload"`
}

type envelopeSchemaDoc struct {
	Defs struct {
		InnerEnvelope struct {
			Properties struct {
				Type struct {
					Enum []string `json:"enum"`
				} `json:"type"`
			} `json:"properties"`
		} `json:"innerEnvelope"`
	} `json:"$defs"`
}

// repoRoot 根据当前测试文件路径定位 Pipi 仓库根目录，确保从任意子目录运行 go test 均可加载黄金向量。
func repoRoot(t *testing.T) string {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("failed to resolve caller file path")
	}
	return filepath.Clean(filepath.Join(filepath.Dir(file), "..", "..", ".."))
}

// assertJSONEqual 比较两段 JSON 在语义上是否完全一致（忽略键顺序与空白差异）。
func assertJSONEqual(t *testing.T, label string, wantRaw, gotRaw []byte) {
	t.Helper()
	var wantVal, gotVal any
	if err := json.Unmarshal(wantRaw, &wantVal); err != nil {
		t.Fatalf("%s: unmarshal expected json: %v", label, err)
	}
	if err := json.Unmarshal(gotRaw, &gotVal); err != nil {
		t.Fatalf("%s: unmarshal actual json: %v", label, err)
	}
	if !reflect.DeepEqual(wantVal, gotVal) {
		t.Fatalf("%s: round-trip mismatch\nwant: %s\ngot:  %s", label, string(wantRaw), string(gotRaw))
	}
}

func TestMessageTypesMatchSchemaEnum(t *testing.T) {
	schemaPath := filepath.Join(repoRoot(t), "protocol", "schemas", "envelope.schema.json")
	raw, err := os.ReadFile(schemaPath)
	if err != nil {
		t.Fatalf("read schema %s: %v", schemaPath, err)
	}

	var doc envelopeSchemaDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("unmarshal schema: %v", err)
	}

	schemaSet := make(map[string]struct{}, len(doc.Defs.InnerEnvelope.Properties.Type.Enum))
	for _, s := range doc.Defs.InnerEnvelope.Properties.Type.Enum {
		schemaSet[s] = struct{}{}
	}

	goSet := make(map[string]struct{}, len(AllMessageTypes()))
	for _, mt := range AllMessageTypes() {
		goSet[string(mt)] = struct{}{}
	}

	if !reflect.DeepEqual(schemaSet, goSet) {
		t.Fatalf("Go MessageType enum drifted from envelope.schema.json\nschema=%v\ngo=%v", schemaSet, goSet)
	}
}

func TestGoldenProtocolFramesRoundTrip(t *testing.T) {
	vecPath := filepath.Join(repoRoot(t), "protocol", "test-vectors", "protocol_frames.json")
	raw, err := os.ReadFile(vecPath)
	if err != nil {
		t.Fatalf("read golden vector %s: %v", vecPath, err)
	}

	var vec protocolFramesVector
	if err := json.Unmarshal(raw, &vec); err != nil {
		t.Fatalf("unmarshal golden vector: %v", err)
	}
	if vec.Version != ProtocolVersion {
		t.Fatalf("expected vector version %d, got %d", ProtocolVersion, vec.Version)
	}

	// 1. 验证 qrPairing 双向编解码
	t.Run("qrPairing", func(t *testing.T) {
		var qr QRPairingPayload
		if err := json.Unmarshal(vec.QRPairing, &qr); err != nil {
			t.Fatalf("unmarshal qrPairing: %v", err)
		}
		if err := qr.Validate(); err != nil {
			t.Fatalf("qrPairing.Validate() failed: %v", err)
		}
		reEncoded, err := json.Marshal(qr)
		if err != nil {
			t.Fatalf("marshal qrPairing: %v", err)
		}
		assertJSONEqual(t, "qrPairing", vec.QRPairing, reEncoded)
	})

	// 1.5 验证 compactPairingLink 黄金向量双向编解码
	t.Run("compactPairingLink", func(t *testing.T) {
		var qr QRPairingPayload
		if err := json.Unmarshal(vec.QRPairing, &qr); err != nil {
			t.Fatalf("unmarshal qrPairing: %v", err)
		}
		if vec.CompactPairingLink == "" {
			t.Fatal("missing compactPairingLink golden vector")
		}
		encoded, err := EncodeCompactPairingLink(qr)
		if err != nil {
			t.Fatalf("EncodeCompactPairingLink failed: %v", err)
		}
		if encoded != vec.CompactPairingLink {
			t.Fatalf("compactPairingLink encode mismatch\nwant: %s\ngot:  %s", vec.CompactPairingLink, encoded)
		}
		decoded, err := DecodeCompactPairingLink(vec.CompactPairingLink)
		if err != nil {
			t.Fatalf("DecodeCompactPairingLink failed: %v", err)
		}
		if !reflect.DeepEqual(decoded, qr) {
			t.Fatalf("compactPairingLink decode mismatch\nwant: %+v\ngot:  %+v", qr, decoded)
		}
	})

	// 2. 验证 apnsPayload 双向编解码
	t.Run("apnsPayload", func(t *testing.T) {
		var apns APNsPayload
		if err := json.Unmarshal(vec.APNsPayload, &apns); err != nil {
			t.Fatalf("unmarshal apnsPayload: %v", err)
		}
		reEncoded, err := json.Marshal(apns)
		if err != nil {
			t.Fatalf("marshal apnsPayload: %v", err)
		}
		assertJSONEqual(t, "apnsPayload", vec.APNsPayload, reEncoded)
	})

	// 3. 验证全部 innerMessages 信封与强类型 Payload 双向编解码
	for _, item := range vec.InnerMessages {
		t.Run("inner/"+item.Name, func(t *testing.T) {
			var env InnerEnvelope
			if err := json.Unmarshal(item.Message, &env); err != nil {
				t.Fatalf("unmarshal inner envelope: %v", err)
			}
			if err := env.Validate(); err != nil {
				t.Fatalf("env.Validate() failed: %v", err)
			}

			typedPayload := decodeTypedPayload(t, env)
			rebuilt, err := NewInnerEnvelope(env.ID, env.Type, env.SessionID, env.TS, typedPayload)
			if err != nil {
				t.Fatalf("NewInnerEnvelope failed: %v", err)
			}
			reEncoded, err := json.Marshal(rebuilt)
			if err != nil {
				t.Fatalf("marshal rebuilt envelope: %v", err)
			}
			assertJSONEqual(t, item.Name, item.Message, reEncoded)
		})
	}
}

func decodeTypedPayload(t *testing.T, env InnerEnvelope) any {
	t.Helper()
	switch env.Type {
	case TypeHostHello:
		var p HostHelloPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionCreate:
		var p SessionCreatePayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionFollowUp:
		var p SessionFollowUpPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionGetEvents:
		var p SessionGetEventsPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionEventsPage:
		var p SessionEventsPagePayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionUIRequest:
		var p SessionUIRequestPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionUIResponse:
		var p SessionUIResponsePayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionUpdated:
		var p SessionSummary
		mustDecode(t, env, &p)
		return p
	case TypeSessionSnapshot:
		var p SessionSnapshotPayload
		mustDecode(t, env, &p)
		if len(p.Sessions) == 2 {
			if p.Sessions[0].Resumable {
				t.Fatalf("expected active session resumable=false, got %+v", p.Sessions[0])
			}
			if p.Sessions[1].State != SessionStateClosed || !p.Sessions[1].Resumable {
				t.Fatalf("expected closed resumable historical session, got %+v", p.Sessions[1])
			}
		}
		return p
	case TypePlannotatorOpened:
		var p PlannotatorOpenedPayload
		mustDecode(t, env, &p)
		return p
	case TypeReviewFetch:
		var p ReviewFetchPayload
		mustDecode(t, env, &p)
		return p
	case TypeReviewDetail:
		var p ReviewDetailPayload
		mustDecode(t, env, &p)
		return p
	case TypeReviewDeny:
		var p ReviewDenyPayload
		mustDecode(t, env, &p)
		return p
	case TypeReviewApprove:
		var p ReviewApprovePayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionOpenDiffReview:
		var p SessionOpenDiffReviewPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionRename:
		var p SessionRenamePayload
		mustDecode(t, env, &p)
		if p.Title == "" {
			t.Fatalf("unexpected empty title in session.rename vector")
		}
		return p
	case TypeSessionGetCapabilities:
		var p map[string]any
		mustDecode(t, env, &p)
		return p
	case TypeSessionSetModel:
		var p SessionSetModelPayload
		mustDecode(t, env, &p)
		if p.Provider == "" || p.ModelID == "" {
			t.Fatalf("unexpected empty model fields in session.set_model vector")
		}
		return p
	case TypeSessionSetThinkingLvl:
		var p SessionSetThinkingLevelPayload
		mustDecode(t, env, &p)
		if p.Level == "" {
			t.Fatalf("unexpected empty level in session.set_thinking_level vector")
		}
		return p
	case TypeSessionCompact:
		var p SessionCompactPayload
		mustDecode(t, env, &p)
		return p
	case TypeSessionSearchFiles:
		var p SessionSearchFilesPayload
		mustDecode(t, env, &p)
		return p
	case TypeFsListDir:
		var p FsListDirPayload
		mustDecode(t, env, &p)
		return p
	case TypeAck:
		var p AckPayload
		mustDecode(t, env, &p)
		if len(p.Data) > 0 {
			var probe map[string]json.RawMessage
			if err := json.Unmarshal(p.Data, &probe); err != nil {
				t.Fatalf("unmarshal ack data probe: %v", err)
			}
			if _, isDirResp := probe["entries"]; isDirResp {
				var resp FsListDirResponse
				if err := json.Unmarshal(p.Data, &resp); err != nil {
					t.Fatalf("unmarshal ack FsListDirResponse: %v", err)
				}
				if resp.Path == "" || len(resp.Entries) == 0 {
					t.Fatalf("unexpected ack FsListDirResponse: %+v", resp)
				}
				reData, err := json.Marshal(resp)
				if err != nil {
					t.Fatalf("marshal ack FsListDirResponse: %v", err)
				}
				p.Data = reData
			} else if _, isCapResp := probe["models"]; isCapResp {
				var resp SessionCapabilitiesResponse
				if err := json.Unmarshal(p.Data, &resp); err != nil {
					t.Fatalf("unmarshal ack SessionCapabilitiesResponse: %v", err)
				}
				if resp.CurrentModelID == "" || len(resp.Models) == 0 {
					t.Fatalf("unexpected ack SessionCapabilitiesResponse: %+v", resp)
				}
				reData, err := json.Marshal(resp)
				if err != nil {
					t.Fatalf("marshal ack SessionCapabilitiesResponse: %v", err)
				}
				p.Data = reData
			} else if _, isSearchResp := probe["query"]; isSearchResp {
				var resp SessionSearchFilesResponse
				if err := json.Unmarshal(p.Data, &resp); err != nil {
					t.Fatalf("unmarshal ack SessionSearchFilesResponse: %v", err)
				}
				reData, err := json.Marshal(resp)
				if err != nil {
					t.Fatalf("marshal ack SessionSearchFilesResponse: %v", err)
				}
				p.Data = reData
			} else {
				var snap DiffReviewSnapshot
				if err := json.Unmarshal(p.Data, &snap); err != nil {
					t.Fatalf("unmarshal ack DiffReviewSnapshot: %v", err)
				}
				if snap.Target == "" || len(snap.Files) == 0 {
					t.Fatalf("unexpected ack DiffReviewSnapshot: %+v", snap)
				}
				reData, err := json.Marshal(snap)
				if err != nil {
					t.Fatalf("marshal ack DiffReviewSnapshot: %v", err)
				}
				p.Data = reData
			}
		}
		return p
	case TypeError:
		var p ErrorPayload
		mustDecode(t, env, &p)
		return p
	default:
		t.Fatalf("unhandled message type in golden vector test: %q", env.Type)
		return nil
	}
}

func mustDecode(t *testing.T, env InnerEnvelope, dst any) {
	t.Helper()
	if err := env.DecodePayload(dst); err != nil {
		t.Fatalf("DecodePayload(%s) failed: %v", env.Type, err)
	}
}

func TestOuterEnvelopeValidationAndAAD(t *testing.T) {
	valid := OuterE2EEEnvelope{
		V:          ProtocolVersion,
		Kind:       OuterKindE2EE,
		From:       "7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff",
		To:         "9a1f2b3c-1111-4222-8333-444455556666",
		Epoch:      1,
		Counter:    42,
		Ciphertext: "M6cB6MZezYcYp0uB50Uh9w",
	}
	if err := valid.Validate(); err != nil {
		t.Fatalf("expected valid outer envelope, got error: %v", err)
	}
	wantAAD := "pipi:v1:e2ee:7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff:9a1f2b3c-1111-4222-8333-444455556666"
	if got := string(valid.BuildAAD()); got != wantAAD {
		t.Fatalf("BuildAAD mismatch: want %q, got %q", wantAAD, got)
	}

	cases := []struct {
		name string
		env  OuterE2EEEnvelope
	}{
		{name: "zero_epoch", env: OuterE2EEEnvelope{V: 1, Kind: "e2ee", From: "a", To: "b", Epoch: 0, Counter: 1, Ciphertext: "abc"}},
		{name: "zero_counter", env: OuterE2EEEnvelope{V: 1, Kind: "e2ee", From: "a", To: "b", Epoch: 1, Counter: 0, Ciphertext: "abc"}},
		{name: "padded_base64", env: OuterE2EEEnvelope{V: 1, Kind: "e2ee", From: "a", To: "b", Epoch: 1, Counter: 1, Ciphertext: "abc=="}},
		{name: "wrong_version", env: OuterE2EEEnvelope{V: 2, Kind: "e2ee", From: "a", To: "b", Epoch: 1, Counter: 1, Ciphertext: "abc"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.env.Validate(); err == nil {
				t.Fatalf("expected validation failure for %s", tc.name)
			}
		})
	}
}

func TestValidationRejectsInvalidInputs(t *testing.T) {
	badInner := InnerEnvelope{
		V:       ProtocolVersion,
		ID:      "msg_1",
		Type:    MessageType("tunnel.http_req"), // 已废弃类型必须拒绝
		TS:      100,
		Payload: json.RawMessage(`{}`),
	}
	if err := badInner.Validate(); err == nil {
		t.Fatal("expected deprecated message type tunnel.http_req to fail validation")
	}

	badQR := QRPairingPayload{
		V:          ProtocolVersion,
		HostID:     "h1",
		HostName:   "mac",
		OS:         "windows",
		HostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
		PairCode:   "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
		ExpiresAt:  100,
	}
	if err := badQR.Validate(); err == nil {
		t.Fatal("expected unsupported OS in qrPairing to fail validation")
	}
}

func TestCompactPairingLinkVariantsAndNegativeCases(t *testing.T) {
	httpRelay := "http://127.0.0.1:8787"
	directURL := "http://192.168.1.10:19480"
	variants := []QRPairingPayload{
		{
			V:          ProtocolVersion,
			HostID:     "custom-host-id-01",
			HostName:   "Linux-Workstation",
			OS:         "linux",
			RelayURL:   &httpRelay,
			DirectURL:  &directURL,
			HostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
			PairCode:   "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
			ExpiresAt:  1797600300000,
		},
		{
			V:          ProtocolVersion,
			HostID:     "9a1f2b3c-1111-4222-8333-444455556666",
			HostName:   "Mac-Mini",
			OS:         "darwin",
			RelayURL:   ptrStr("https://relay.pipi.896745231.xyz"),
			DirectURL:  nil,
			HostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
			PairCode:   "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
			ExpiresAt:  1797600600000,
		},
	}

	for _, tc := range variants {
		link, err := EncodeCompactPairingLink(tc)
		if err != nil {
			t.Fatalf("encode variant %s: %v", tc.HostID, err)
		}
		got, err := DecodeCompactPairingLink(link)
		if err != nil {
			t.Fatalf("decode variant %s: %v", tc.HostID, err)
		}
		if !reflect.DeepEqual(got, tc) {
			t.Fatalf("round-trip mismatch for %s:\nwant: %+v\ngot:  %+v", tc.HostID, tc, got)
		}
	}

	negatives := []string{
		"",
		"pipi://pair?data=abc",
		"pipi://p/",
		"pipi://p/not_valid_base64==",
		"pipi://p/AAAA",
		// Reserved bit set / wrong version / trailing bytes
		"pipi://p/YpofKzwREUIigzNERFVVZmaFIPAJiTCnVHSLfdy0PvdaDb86DSY4GvTrpKmOqptOagEjRWeJq83vASNFZ4mrze8BI0VniavN7wEjRWeJq83vayU0LAtNYWNCb29rLVBybxZyZWxheS5waXBpLmV4YW1wbGUuY29tAA",
	}
	for _, bad := range negatives {
		if _, err := DecodeCompactPairingLink(bad); err == nil {
			t.Fatalf("expected error decoding %q", bad)
		}
	}
}

func ptrStr(s string) *string { return &s }
