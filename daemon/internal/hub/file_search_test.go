package hub

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

type stubCapSession struct {
	id         string
	summary    protocol.SessionSummary
	eventsCh   chan agent.NormalizedEvent
	lastModel  string
	lastProv   string
	lastLevel  string
	lastComp   string
	compactCnt int
}

func (s *stubCapSession) ID() string                       { return s.id }
func (s *stubCapSession) Summary() protocol.SessionSummary { return s.summary }
func (s *stubCapSession) Prompt(context.Context, string, []agent.Attachment) error {
	return nil
}
func (s *stubCapSession) Steer(context.Context, string) error    { return nil }
func (s *stubCapSession) FollowUp(context.Context, string) error { return nil }
func (s *stubCapSession) Abort(context.Context) error            { return nil }
func (s *stubCapSession) RespondUI(context.Context, agent.UIResponse) error {
	return nil
}
func (s *stubCapSession) SetModel(_ context.Context, provider, modelID string) error {
	s.lastProv = provider
	s.lastModel = modelID
	return nil
}
func (s *stubCapSession) SetThinkingLevel(_ context.Context, level string) error {
	s.lastLevel = level
	return nil
}
func (s *stubCapSession) Compact(_ context.Context, instructions string) error {
	s.compactCnt++
	s.lastComp = instructions
	return nil
}
func (s *stubCapSession) Close(context.Context) error          { return nil }
func (s *stubCapSession) Events() <-chan agent.NormalizedEvent { return s.eventsCh }

func (s *stubCapSession) GetCapabilities(context.Context) (protocol.SessionCapabilitiesResponse, error) {
	return protocol.SessionCapabilitiesResponse{
		CurrentProvider:         "anthropic",
		CurrentModelID:          "claude-sonnet-4-5",
		CurrentModelName:        "Claude Sonnet 4.5",
		ThinkingLevel:           "medium",
		AvailableThinkingLevels: []string{"off", "low", "medium", "high"},
		Models: []protocol.ModelDescriptor{
			{Provider: "anthropic", ID: "claude-sonnet-4-5", Name: "Claude Sonnet 4.5", Reasoning: true, ContextWindow: 200000},
		},
		Commands: []protocol.SlashCommandDescriptor{
			{Name: "compact", Description: "压缩当前会话上下文", Source: "builtin"},
		},
	}, nil
}

func (s *stubCapSession) SetModelWithResult(_ context.Context, provider, modelID string) (protocol.SessionModelUpdateResult, error) {
	s.lastProv = provider
	s.lastModel = modelID
	s.summary.ModelProvider = provider
	s.summary.Model = modelID
	s.summary.ThinkingLevel = "high"
	return protocol.SessionModelUpdateResult{
		CurrentProvider:         provider,
		CurrentModelID:          modelID,
		CurrentModelName:        "Claude Opus 4.6",
		ThinkingLevel:           "high",
		AvailableThinkingLevels: []string{"off", "low", "medium", "high", "xhigh"},
	}, nil
}

func (s *stubCapSession) SetThinkingLevelWithResult(_ context.Context, level string) (protocol.SessionThinkingUpdateResult, error) {
	s.lastLevel = level
	s.summary.ThinkingLevel = level
	return protocol.SessionThinkingUpdateResult{ThinkingLevel: level}, nil
}

func TestHubComposerCapabilitiesAndFileSearch(t *testing.T) {
	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "allowed")
	projDir := filepath.Join(allowedRoot, "Pipi")
	outsideDir := filepath.Join(tmp, "outside")
	for _, dir := range []string{filepath.Join(projDir, "ios-app", "Pipi"), filepath.Join(projDir, "node_modules", "pkg"), outsideDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}
	if err := os.WriteFile(filepath.Join(projDir, "ios-app", "Pipi", "ComposerBar.swift"), []byte("// swift"), 0o600); err != nil {
		t.Fatalf("write ComposerBar.swift: %v", err)
	}
	if err := os.WriteFile(filepath.Join(projDir, "README.md"), []byte("# readme"), 0o600); err != nil {
		t.Fatalf("write README.md: %v", err)
	}
	if err := os.WriteFile(filepath.Join(projDir, "node_modules", "pkg", "ComposerIgnored.js"), []byte("// ignored"), 0o600); err != nil {
		t.Fatalf("write ignored file: %v", err)
	}
	if err := os.WriteFile(filepath.Join(outsideDir, "secret.txt"), []byte("secret"), 0o600); err != nil {
		t.Fatalf("write secret.txt: %v", err)
	}
	if symErr := os.Symlink(filepath.Join(outsideDir, "secret.txt"), filepath.Join(projDir, "escape.txt")); symErr != nil {
		t.Fatalf("create escape symlink: %v", symErr)
	}

	dbPath := filepath.Join(tmp, "pipi.db")
	st, err := store.Open(dbPath)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close sqlite: %v", closeErr)
		}
	}()

	ctx := context.Background()
	h := New(Options{
		HostID:       "host-1",
		HostName:     "Mac",
		AllowedRoots: []string{allowedRoot},
		Store:        st,
		Now:          func() time.Time { return time.UnixMilli(1797600000000) },
	})

	activeSID := "sess_composer_active"
	stub := &stubCapSession{
		id:       activeSID,
		eventsCh: make(chan agent.NormalizedEvent, 8),
		summary: protocol.SessionSummary{
			SessionID:   activeSID,
			Provider:    "pi-rpc",
			Source:      protocol.SessionSourceRPC,
			Mode:        protocol.SessionModeNormal,
			Cwd:         projDir,
			ProjectName: "Pipi",
			State:       protocol.SessionStateIdle,
			UpdatedAt:   1797600000000,
		},
	}
	h.RegisterExternalSession(stub, "composer-client-1")

	// 1. session.get_capabilities
	capsResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_caps", protocol.TypeSessionGetCapabilities, &activeSID, 1000, map[string]any{}))
	if err != nil || len(capsResps) != 1 || capsResps[0].Type != protocol.TypeAck {
		t.Fatalf("get_capabilities failed: %+v err=%v", capsResps, err)
	}
	var capsAck protocol.AckPayload
	if decErr := capsResps[0].DecodePayload(&capsAck); decErr != nil {
		t.Fatalf("decode caps ack: %v", decErr)
	}
	var caps protocol.SessionCapabilitiesResponse
	if decErr := json.Unmarshal(capsAck.Data, &caps); decErr != nil {
		t.Fatalf("decode caps data: %v", decErr)
	}
	if caps.CurrentModelID != "claude-sonnet-4-5" || len(caps.Commands) != 1 {
		t.Fatalf("unexpected caps response: %+v", caps)
	}

	// 2. session.set_model
	modelResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_model", protocol.TypeSessionSetModel, &activeSID, 1100, protocol.SessionSetModelPayload{
		Provider: "anthropic",
		ModelID:  "claude-opus-4-6",
	}))
	if err != nil || len(modelResps) != 2 || modelResps[0].Type != protocol.TypeAck || modelResps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("set_model unexpected responses: %+v err=%v", modelResps, err)
	}
	var modelUpd protocol.SessionSummary
	if decErr := modelResps[1].DecodePayload(&modelUpd); decErr != nil {
		t.Fatalf("decode model updated summary: %v", decErr)
	}
	if modelUpd.ModelProvider != "anthropic" || modelUpd.Model != "claude-opus-4-6" || modelUpd.ThinkingLevel != "high" {
		t.Fatalf("unexpected model updated summary: %+v", modelUpd)
	}

	// 3. session.set_thinking_level
	thinkResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_think", protocol.TypeSessionSetThinkingLvl, &activeSID, 1200, protocol.SessionSetThinkingLevelPayload{
		Level: "xhigh",
	}))
	if err != nil || len(thinkResps) != 2 || thinkResps[0].Type != protocol.TypeAck || thinkResps[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("set_thinking_level unexpected responses: %+v err=%v", thinkResps, err)
	}
	if stub.lastLevel != "xhigh" {
		t.Fatalf("expected thinking level xhigh, got %q", stub.lastLevel)
	}

	// 4. session.compact
	instr := "keep tests"
	compResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_comp", protocol.TypeSessionCompact, &activeSID, 1300, protocol.SessionCompactPayload{
		CustomInstructions: &instr,
	}))
	if err != nil || len(compResps) != 1 || compResps[0].Type != protocol.TypeAck {
		t.Fatalf("compact unexpected responses: %+v err=%v", compResps, err)
	}
	if stub.compactCnt != 1 || stub.lastComp != "keep tests" {
		t.Fatalf("expected compact invoked once with instructions, got count=%d instr=%q", stub.compactCnt, stub.lastComp)
	}

	// 5. session.search_files (ignores node_modules and symlinks escaping root)
	searchResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_search", protocol.TypeSessionSearchFiles, &activeSID, 1400, protocol.SessionSearchFilesPayload{
		Query: "Composer",
		Limit: 20,
	}))
	if err != nil || len(searchResps) != 1 || searchResps[0].Type != protocol.TypeAck {
		t.Fatalf("search_files unexpected responses: %+v err=%v", searchResps, err)
	}
	var searchAck protocol.AckPayload
	if decErr := searchResps[0].DecodePayload(&searchAck); decErr != nil {
		t.Fatalf("decode search ack: %v", decErr)
	}
	var searchResp protocol.SessionSearchFilesResponse
	if decErr := json.Unmarshal(searchAck.Data, &searchResp); decErr != nil {
		t.Fatalf("decode search data: %v", decErr)
	}
	if len(searchResp.Files) != 1 || searchResp.Files[0].Path != "ios-app/Pipi/ComposerBar.swift" {
		t.Fatalf("expected only ComposerBar.swift, got %+v", searchResp.Files)
	}

	// 6. Empty query must NOT return symlink pointing outside root.
	allResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_search_all", protocol.TypeSessionSearchFiles, &activeSID, 1500, protocol.SessionSearchFilesPayload{
		Query: "",
		Limit: 50,
	}))
	if err != nil || len(allResps) != 1 || allResps[0].Type != protocol.TypeAck {
		t.Fatalf("search_files empty query failed: %+v err=%v", allResps, err)
	}
	var allAck protocol.AckPayload
	if decErr := allResps[0].DecodePayload(&allAck); decErr != nil {
		t.Fatalf("decode allAck: %v", decErr)
	}
	var allResp protocol.SessionSearchFilesResponse
	if decErr := json.Unmarshal(allAck.Data, &allResp); decErr != nil {
		t.Fatalf("decode allResp: %v", decErr)
	}
	for _, f := range allResp.Files {
		if f.Path == "escape.txt" {
			t.Fatalf("symlink escaping root MUST NOT be returned: %+v", allResp.Files)
		}
	}

	// 7. Historical closed session outside allowed_roots must be denied with CWD_NOT_ALLOWED.
	histSID := "sess_hist_outside"
	if upsertErr := st.UpsertSession(ctx, store.SessionRecord{
		SessionID:   histSID,
		Provider:    "pi-rpc",
		Source:      protocol.SessionSourceRPC,
		Mode:        protocol.SessionModeNormal,
		Cwd:         outsideDir,
		ProjectName: "outside",
		State:       protocol.SessionStateClosed,
		CreatedAt:   1000,
		UpdatedAt:   1000,
	}); upsertErr != nil {
		t.Fatalf("insert outside historical session: %v", upsertErr)
	}
	deniedResps, err := h.HandleMessage(ctx, "ios-1", mustNewEnvelope(t, "m_search_denied", protocol.TypeSessionSearchFiles, &histSID, 1600, protocol.SessionSearchFilesPayload{
		Query: "secret",
		Limit: 10,
	}))
	if err != nil || len(deniedResps) != 1 || deniedResps[0].Type != protocol.TypeError {
		t.Fatalf("expected CWD_NOT_ALLOWED error for outside session, got %+v err=%v", deniedResps, err)
	}
	var errPayload protocol.ErrorPayload
	if decErr := deniedResps[0].DecodePayload(&errPayload); decErr != nil {
		t.Fatalf("decode errPayload: %v", decErr)
	}
	if errPayload.Code != protocol.ErrCwdNotAllowed {
		t.Fatalf("expected CWD_NOT_ALLOWED, got %s", errPayload.Code)
	}
	close(stub.eventsCh)
}
