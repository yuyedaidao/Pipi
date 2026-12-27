package hub

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
)

type stubCreateProvider struct {
	lastSpec agent.SessionSpec
	summary  protocol.SessionSummary
}

func (p *stubCreateProvider) Kind() string { return "pi-rpc" }

func (p *stubCreateProvider) ListActive() []protocol.SessionSummary { return nil }

func (p *stubCreateProvider) Start(_ context.Context, spec agent.SessionSpec) (agent.SessionHandle, error) {
	p.lastSpec = spec
	s := p.summary
	s.SessionID = spec.SessionID
	s.IsScratchpad = spec.Scratchpad
	if spec.Scratchpad {
		s.ProjectName = "Scratchpad"
		if spec.Title != "" {
			s.Title = spec.Title
		} else {
			s.Title = "Scratchpad"
		}
	}
	ch := make(chan agent.NormalizedEvent)
	close(ch)
	return &stubSessionHandle{summary: s, events: ch}, nil
}

type stubSessionHandle struct {
	summary protocol.SessionSummary
	events  chan agent.NormalizedEvent
}

func (h *stubSessionHandle) ID() string                                          { return h.summary.SessionID }
func (h *stubSessionHandle) Summary() protocol.SessionSummary                    { return h.summary }
func (h *stubSessionHandle) Prompt(context.Context, string, []agent.Attachment) error { return nil }
func (h *stubSessionHandle) Steer(context.Context, string) error                 { return nil }
func (h *stubSessionHandle) FollowUp(context.Context, string) error              { return nil }
func (h *stubSessionHandle) Abort(context.Context) error                         { return nil }
func (h *stubSessionHandle) RespondUI(context.Context, agent.UIResponse) error   { return nil }
func (h *stubSessionHandle) SetModel(context.Context, string, string) error      { return nil }
func (h *stubSessionHandle) SetThinkingLevel(context.Context, string) error      { return nil }
func (h *stubSessionHandle) Compact(context.Context, string) error               { return nil }
func (h *stubSessionHandle) Close(context.Context) error                         { return nil }
func (h *stubSessionHandle) Events() <-chan agent.NormalizedEvent                { return h.events }

type stubGitInspector struct {
	statusCalls int
}

func (g *stubGitInspector) Status(context.Context, string) (*protocol.GitStatusSummary, error) {
	g.statusCalls++
	return &protocol.GitStatusSummary{IsGitRepo: true, Branch: "main"}, nil
}

func (g *stubGitInspector) Diff(context.Context, string, string) (protocol.DiffReviewSnapshot, error) {
	return protocol.DiffReviewSnapshot{}, nil
}

func TestHubFsListDirSecurityAndSorting(t *testing.T) {
	t.Parallel()

	tmp := t.TempDir()
	allowed := filepath.Join(tmp, "allowed")
	outside := filepath.Join(tmp, "outside")
	alphaGit := filepath.Join(allowed, "Alpha")
	betaDir := filepath.Join(allowed, "beta")
	nested := filepath.Join(betaDir, "nested")
	hiddenDir := filepath.Join(allowed, ".hidden")

	for _, d := range []string{alphaGit, betaDir, nested, hiddenDir, outside} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", d, err)
		}
	}
	if err := os.MkdirAll(filepath.Join(alphaGit, ".git"), 0o700); err != nil {
		t.Fatalf("mkdir .git: %v", err)
	}
	if err := os.WriteFile(filepath.Join(allowed, "readme.txt"), []byte("hi"), 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	if err := os.Symlink(outside, filepath.Join(allowed, "escape_link")); err != nil {
		t.Fatalf("symlink outside: %v", err)
	}

	h := New(Options{
		HostID:       "host-1",
		HostName:     "Mac",
		AllowedRoots: []string{allowed},
		Now:          func() time.Time { return time.UnixMilli(1797600000000) },
	})

	ctx := context.Background()

	// 1. Listing allowed root: canGoUp=false, hidden/file/escaping-symlink omitted, sorted case-insensitively.
	reqEnv, err := protocol.NewInnerEnvelope("msg_1", protocol.TypeFsListDir, nil, 1797600000000, protocol.FsListDirPayload{Path: allowed})
	if err != nil {
		t.Fatalf("build req: %v", err)
	}
	replies, err := h.HandleMessage(ctx, "dev-1", reqEnv)
	if err != nil {
		t.Fatalf("HandleMessage: %v", err)
	}
	if len(replies) != 1 || replies[0].Type != protocol.TypeAck {
		t.Fatalf("expected single ack, got %+v", replies)
	}
	var ack protocol.AckPayload
	if decErr := replies[0].DecodePayload(&ack); decErr != nil {
		t.Fatalf("decode ack: %v", decErr)
	}
	var resp protocol.FsListDirResponse
	if unmErr := json.Unmarshal(ack.Data, &resp); unmErr != nil {
		t.Fatalf("unmarshal FsListDirResponse: %v", unmErr)
	}
	if resp.CanGoUp || resp.ParentPath != nil {
		t.Fatalf("expected canGoUp=false and nil parentPath at root, got %+v", resp)
	}
	if resp.Truncated {
		t.Fatalf("expected truncated=false")
	}
	gotNames := make([]string, 0, len(resp.Entries))
	for _, e := range resp.Entries {
		gotNames = append(gotNames, e.Name)
	}
	if !reflect.DeepEqual(gotNames, []string{"Alpha", "beta"}) {
		t.Fatalf("unexpected entries: %+v", resp.Entries)
	}
	if !resp.Entries[0].IsGitRepo || resp.Entries[1].IsGitRepo {
		t.Fatalf("unexpected isGitRepo flags: %+v", resp.Entries)
	}

	// 2. Listing subdir: canGoUp=true, parentPath == canonical allowed root.
	subReq, err := protocol.NewInnerEnvelope("msg_2", protocol.TypeFsListDir, nil, 1797600000000, protocol.FsListDirPayload{Path: betaDir})
	if err != nil {
		t.Fatalf("build subReq: %v", err)
	}
	subReplies, err := h.HandleMessage(ctx, "dev-1", subReq)
	if err != nil {
		t.Fatalf("HandleMessage subReq: %v", err)
	}
	var subAck protocol.AckPayload
	if decErr := subReplies[0].DecodePayload(&subAck); decErr != nil {
		t.Fatalf("decode subAck: %v", decErr)
	}
	var subResp protocol.FsListDirResponse
	if unmErr := json.Unmarshal(subAck.Data, &subResp); unmErr != nil {
		t.Fatalf("unmarshal subResp: %v", unmErr)
	}
	if !subResp.CanGoUp || subResp.ParentPath == nil || *subResp.ParentPath != resp.Path {
		t.Fatalf("expected canGoUp=true parentPath=%q, got %+v", resp.Path, subResp)
	}
	if len(subResp.Entries) != 1 || subResp.Entries[0].Name != "nested" {
		t.Fatalf("expected nested entry, got %+v", subResp.Entries)
	}

	// 3. Outside path rejected with CWD_NOT_ALLOWED.
	outReq, err := protocol.NewInnerEnvelope("msg_3", protocol.TypeFsListDir, nil, 1797600000000, protocol.FsListDirPayload{Path: outside})
	if err != nil {
		t.Fatalf("build outReq: %v", err)
	}
	outReplies, err := h.HandleMessage(ctx, "dev-1", outReq)
	if err != nil {
		t.Fatalf("HandleMessage outReq: %v", err)
	}
	if len(outReplies) != 1 || outReplies[0].Type != protocol.TypeError {
		t.Fatalf("expected error envelope, got %+v", outReplies)
	}
	var errPayload protocol.ErrorPayload
	if err := outReplies[0].DecodePayload(&errPayload); err != nil {
		t.Fatalf("decode error payload: %v", err)
	}
	if errPayload.Code != protocol.ErrCwdNotAllowed {
		t.Fatalf("expected CWD_NOT_ALLOWED, got %q", errPayload.Code)
	}

	// 4. Sensitive directory rejected even if $HOME is inside allowed_roots.
	if home, hErr := os.UserHomeDir(); hErr == nil {
		sshDir := filepath.Join(home, ".ssh")
		if _, statErr := os.Stat(sshDir); statErr == nil {
			hHome := New(Options{
				HostID:       "host-home",
				HostName:     "Mac",
				AllowedRoots: []string{home},
			})
			sshReq, reqErr := protocol.NewInnerEnvelope("msg_ssh", protocol.TypeFsListDir, nil, 1797600000000, protocol.FsListDirPayload{Path: sshDir})
			if reqErr != nil {
				t.Fatalf("build sshReq: %v", reqErr)
			}
			sshReplies, sshErr := hHome.HandleMessage(ctx, "dev-1", sshReq)
			if sshErr != nil {
				t.Fatalf("HandleMessage sshReq: %v", sshErr)
			}
			var sshPayload protocol.ErrorPayload
			if decErr := sshReplies[0].DecodePayload(&sshPayload); decErr != nil {
				t.Fatalf("decode sshErr: %v", decErr)
			}
			if sshPayload.Code != protocol.ErrCwdNotAllowed {
				t.Fatalf("expected CWD_NOT_ALLOWED for ~/.ssh, got %q", sshPayload.Code)
			}
		}
	}
}

func TestHubFsListDirTruncatesAt200(t *testing.T) {
	t.Parallel()

	allowed := t.TempDir()
	for i := range 205 {
		dir := filepath.Join(allowed, fmt.Sprintf("proj-%03d", i))
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	h := New(Options{
		HostID:       "host-1",
		HostName:     "Mac",
		AllowedRoots: []string{allowed},
	})
	req, err := protocol.NewInnerEnvelope("msg_trunc", protocol.TypeFsListDir, nil, 1797600000000, protocol.FsListDirPayload{Path: allowed})
	if err != nil {
		t.Fatalf("build req: %v", err)
	}
	replies, err := h.HandleMessage(context.Background(), "dev-1", req)
	if err != nil {
		t.Fatalf("HandleMessage: %v", err)
	}
	var ack protocol.AckPayload
	if err := replies[0].DecodePayload(&ack); err != nil {
		t.Fatalf("decode ack: %v", err)
	}
	var resp protocol.FsListDirResponse
	if err := json.Unmarshal(ack.Data, &resp); err != nil {
		t.Fatalf("unmarshal resp: %v", err)
	}
	if !resp.Truncated || len(resp.Entries) != maxFsListDirEntries {
		t.Fatalf("expected truncated=true and len=%d, got truncated=%v len=%d", maxFsListDirEntries, resp.Truncated, len(resp.Entries))
	}
}

func TestHubSessionCreateScratchpadSkipsGitStatus(t *testing.T) {
	t.Parallel()

	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatalf("open memory store: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("close memory store: %v", closeErr)
		}
	}()

	provider := &stubCreateProvider{
		summary: protocol.SessionSummary{
			Provider: "pi-rpc",
			Source:   protocol.SessionSourceRPC,
			Mode:     protocol.SessionModeNormal,
			Cwd:      "/tmp/scratch/sess_1",
			State:    protocol.SessionStateIdle,
		},
	}
	gitInsp := &stubGitInspector{}

	h := New(Options{
		HostID:       "host-1",
		HostName:     "Mac",
		AllowedRoots: []string{t.TempDir()},
		Store:        st,
		Provider:     provider,
		GitInspector: gitInsp,
	})
	defer func() {
		if closeErr := h.Close(context.Background()); closeErr != nil {
			t.Errorf("close hub: %v", closeErr)
		}
	}()

	createEnv, err := protocol.NewInnerEnvelope("msg_sp_1", protocol.TypeSessionCreate, nil, 1797600000000, protocol.SessionCreatePayload{
		Cwd:        "",
		Title:      "Quick note",
		Mode:       protocol.SessionModeNormal,
		Scratchpad: true,
	})
	if err != nil {
		t.Fatalf("build createEnv: %v", err)
	}
	replies, err := h.HandleMessage(context.Background(), "dev-1", createEnv)
	if err != nil {
		t.Fatalf("HandleMessage: %v", err)
	}
	if len(replies) != 2 || replies[0].Type != protocol.TypeAck || replies[1].Type != protocol.TypeSessionUpdated {
		t.Fatalf("expected [ack, session.updated], got %+v", replies)
	}
	if !provider.lastSpec.Scratchpad {
		t.Fatalf("expected provider spec Scratchpad=true")
	}
	if gitInsp.statusCalls != 0 {
		t.Fatalf("expected GitInspector.Status skipped for scratchpad, got %d calls", gitInsp.statusCalls)
	}
	var updated protocol.SessionSummary
	if err := replies[1].DecodePayload(&updated); err != nil {
		t.Fatalf("decode session.updated: %v", err)
	}
	if !updated.IsScratchpad || updated.ProjectName != "Scratchpad" || updated.GitStatus != nil {
		t.Fatalf("unexpected scratchpad summary: %+v", updated)
	}
}
