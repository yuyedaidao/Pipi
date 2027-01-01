package agent

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestCapabilitiesParsingHelpers(t *testing.T) {
	models := parseModelsFromRPCData(map[string]any{
		"models": []any{
			map[string]any{
				"provider":      "command-code",
				"id":            "claude-opus-4-6",
				"name":          "Claude Opus 4.6",
				"reasoning":     true,
				"contextWindow": float64(200000),
				"thinkingLevelMap": map[string]any{
					"high": "h",
					"off":  "o",
					"low":  "l",
					"max":  "m",
				},
			},
			map[string]any{
				"provider":  "openai",
				"id":        "gpt-4o-mini",
				"reasoning": false,
			},
		},
	})
	if len(models) != 2 {
		t.Fatalf("expected 2 models, got %d", len(models))
	}
	wantLevels := []string{"off", "low", "high", "max"}
	if !reflect.DeepEqual(models[0].AvailableThinkingLevels, wantLevels) {
		t.Fatalf("expected ordered levels %v, got %v", wantLevels, models[0].AvailableThinkingLevels)
	}
	if models[1].Name != "gpt-4o-mini" || !reflect.DeepEqual(models[1].AvailableThinkingLevels, []string{"off"}) {
		t.Fatalf("unexpected non-reasoning fallback model: %+v", models[1])
	}

	cmds := parseCommandsFromRPCData(map[string]any{
		"commands": []any{
			map[string]any{"name": "/pipi", "description": "internal", "source": "extension"},
			map[string]any{"name": "compact", "description": "dup", "source": "extension"},
			map[string]any{"name": "plan", "description": "plan mode", "source": "extension"},
			map[string]any{"name": "skill:ios", "description": "iOS tips", "source": "skill"},
		},
	})
	if len(cmds) != 3 {
		t.Fatalf("expected 3 commands (compact, plan, skill:ios), got %+v", cmds)
	}
	if cmds[0].Name != "compact" || cmds[0].Source != "builtin" {
		t.Fatalf("expected builtin compact pinned first, got %+v", cmds[0])
	}
	if prov, id := splitLegacyModelRef("anthropic/claude-sonnet-4-5", ""); prov != "anthropic" || id != "claude-sonnet-4-5" {
		t.Fatalf("unexpected legacy model split: prov=%q id=%q", prov, id)
	}
	if prov, id := splitLegacyModelRef("claude-sonnet-4-5", "anthropic"); prov != "anthropic" || id != "claude-sonnet-4-5" {
		t.Fatalf("unexpected explicit model ref: prov=%q id=%q", prov, id)
	}
}

func TestPiRPCCapabilitiesAndModelSwitching(t *testing.T) {
	tmp := t.TempDir()
	fakePi := filepath.Join(tmp, "fake_pi.sh")
	script := `#!/bin/sh
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  case "$line" in
    *'"type":"get_state"'*)
      printf '{"id":"%s","type":"response","command":"get_state","success":true,"data":{"model":{"provider":"anthropic","id":"claude-opus-4-6","name":"Claude Opus 4.6","reasoning":true,"contextWindow":200000},"thinkingLevel":"high","isStreaming":false}}\n' "$id"
      ;;
    *'"type":"get_available_models"'*)
      printf '{"id":"%s","type":"response","command":"get_available_models","success":true,"data":{"models":[{"provider":"anthropic","id":"claude-opus-4-6","name":"Claude Opus 4.6","reasoning":true,"contextWindow":200000}]}}\n' "$id"
      ;;
    *'"type":"get_available_thinking_levels"'*)
      printf '{"id":"%s","type":"response","command":"get_available_thinking_levels","success":true,"data":{"levels":["off","low","medium","high","xhigh"]}}\n' "$id"
      ;;
    *'"type":"get_commands"'*)
      printf '{"id":"%s","type":"response","command":"get_commands","success":true,"data":{"commands":[{"name":"pipi","description":"skip","source":"extension"},{"name":"plan","description":"Plan mode","source":"extension"}]}}\n' "$id"
      ;;
    *'"type":"set_model"'*)
      printf '{"id":"%s","type":"response","command":"set_model","success":true,"data":{}}\n' "$id"
      ;;
    *'"type":"set_thinking_level"'*)
      printf '{"id":"%s","type":"response","command":"set_thinking_level","success":true,"data":{}}\n' "$id"
      ;;
    *'"type":"compact"'*)
      printf '{"id":"%s","type":"response","command":"compact","success":true,"data":{}}\n' "$id"
      ;;
  esac
done
`
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake pi script: %v", err)
	}

	root := filepath.Join(tmp, "work")
	if err := os.MkdirAll(root, 0o700); err != nil {
		t.Fatalf("mkdir root: %v", err)
	}
	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{root},
		ShutdownGrace: time.Second,
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	handle, err := provider.Start(ctx, SessionSpec{SessionID: "sess_cap_rpc", Cwd: root})
	if err != nil {
		t.Fatalf("start fake pi rpc: %v", err)
	}
	defer func() {
		if closeErr := handle.Close(context.Background()); closeErr != nil {
			t.Errorf("close fake pi rpc handle: %v", closeErr)
		}
	}()

	capProv, ok := handle.(SessionCapabilitiesProvider)
	if !ok {
		t.Fatal("piRPCSession must implement SessionCapabilitiesProvider")
	}

	caps, err := capProv.GetCapabilities(ctx)
	if err != nil {
		t.Fatalf("GetCapabilities failed: %v", err)
	}
	if caps.CurrentProvider != "anthropic" || caps.CurrentModelID != "claude-opus-4-6" || caps.ThinkingLevel != "high" {
		t.Fatalf("unexpected capabilities state: %+v", caps)
	}
	if !reflect.DeepEqual(caps.AvailableThinkingLevels, []string{"off", "low", "medium", "high", "xhigh"}) {
		t.Fatalf("unexpected thinking levels: %v", caps.AvailableThinkingLevels)
	}
	if len(caps.Commands) != 2 || caps.Commands[0].Name != "compact" || caps.Commands[1].Name != "plan" {
		t.Fatalf("unexpected commands: %+v", caps.Commands)
	}

	modelRes, err := capProv.SetModelWithResult(ctx, "anthropic", "claude-opus-4-6")
	if err != nil {
		t.Fatalf("SetModelWithResult failed: %v", err)
	}
	if modelRes.CurrentModelID != "claude-opus-4-6" {
		t.Fatalf("unexpected set_model result: %+v", modelRes)
	}

	thinkRes, err := capProv.SetThinkingLevelWithResult(ctx, "high")
	if err != nil {
		t.Fatalf("SetThinkingLevelWithResult failed: %v", err)
	}
	if thinkRes.ThinkingLevel != "high" {
		t.Fatalf("unexpected set_thinking_level result: %+v", thinkRes)
	}

	if err := handle.Compact(ctx, "keep summary"); err != nil {
		t.Fatalf("Compact failed: %v", err)
	}

	summary := handle.Summary()
	if summary.ModelProvider != "anthropic" || summary.Model != "claude-opus-4-6" || summary.ThinkingLevel != "high" {
		t.Fatalf("expected summary synced, got %+v", summary)
	}
	_ = io.Discard
}

func TestPiBridgeCapabilitiesAndCommandResult(t *testing.T) {
	attached := make(chan SessionHandle, 1)
	provider, err := NewPiBridgeProvider(PiBridgeOptions{
		ListenAddr:      "127.0.0.1:0",
		Secret:          "bridge-secret-cap-test",
		DisconnectGrace: time.Second,
		OnSessionAttach: func(handle SessionHandle, _ string) {
			select {
			case attached <- handle:
			default:
			}
		},
	})
	if err != nil {
		t.Fatalf("new bridge provider: %v", err)
	}
	ln, err := provider.StartListening()
	if err != nil {
		t.Fatalf("listen bridge: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		if serveErr := provider.Serve(ctx); serveErr != nil && ctx.Err() == nil {
			t.Errorf("bridge serve error: %v", serveErr)
		}
	}()

	wsURL := "ws://" + ln.Addr().String() + BridgeWSPath
	conn, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: map[string][]string{
			BridgeSecretHeader: {"bridge-secret-cap-test"},
		},
	})
	if err != nil {
		t.Fatalf("dial bridge: %v", err)
	}
	defer func() {
		if closeErr := conn.CloseNow(); closeErr != nil {
			t.Logf("close bridge test conn: %v", closeErr)
		}
	}()

	writeTestJSON(t, ctx, conn, map[string]any{
		"type":             "bridge.register",
		"clientSessionKey": "cap-key-01",
		"pid":              1234,
		"cwd":              "/tmp/proj",
		"model":            "anthropic/claude-sonnet-4-5",
		"thinkingLevel":    "medium",
	})
	rctx, rcancel := context.WithTimeout(ctx, 2*time.Second)
	_, _, regErr := conn.Read(rctx)
	rcancel()
	if regErr != nil {
		t.Fatalf("read bridge.registered: %v", regErr)
	}

	var handle SessionHandle
	select {
	case handle = <-attached:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for bridge attach")
	}

	if handle.Summary().ModelProvider != "anthropic" || handle.Summary().Model != "claude-sonnet-4-5" {
		t.Fatalf("expected legacy model split on register, got %+v", handle.Summary())
	}

	capProv, ok := handle.(SessionCapabilitiesProvider)
	if !ok {
		t.Fatal("piBridgeSession must implement SessionCapabilitiesProvider")
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		cmd := readTestCommand(t, ctx, conn)
		if cmd.Action != "get_capabilities" || cmd.RequestID == "" {
			t.Errorf("expected get_capabilities command with requestId, got %+v", cmd)
			return
		}
		writeTestJSON(t, ctx, conn, map[string]any{
			"type":      "bridge.command_result",
			"requestId": cmd.RequestID,
			"ok":        true,
			"data": protocol.SessionCapabilitiesResponse{
				CurrentProvider:         "openai",
				CurrentModelID:          "gpt-5",
				CurrentModelName:        "GPT-5",
				ThinkingLevel:           "high",
				AvailableThinkingLevels: []string{"off", "low", "medium", "high"},
				Models: []protocol.ModelDescriptor{
					{Provider: "openai", ID: "gpt-5", Name: "GPT-5", Reasoning: true, ContextWindow: 400000},
				},
				Commands: []protocol.SlashCommandDescriptor{
					{Name: "compact", Description: "压缩上下文", Source: "builtin"},
				},
			},
		})
	}()

	caps, err := capProv.GetCapabilities(ctx)
	if err != nil {
		t.Fatalf("bridge GetCapabilities failed: %v", err)
	}
	<-done

	if caps.CurrentProvider != "openai" || caps.CurrentModelID != "gpt-5" || caps.ThinkingLevel != "high" {
		t.Fatalf("unexpected bridge capabilities: %+v", caps)
	}
	if handle.Summary().ModelProvider != "openai" || handle.Summary().Model != "gpt-5" {
		t.Fatalf("expected bridge summary updated from capabilities, got %+v", handle.Summary())
	}

	// Verify model_select metadata push updates summary.
	writeTestJSON(t, ctx, conn, map[string]any{
		"type": "bridge.event",
		"kind": "session_state",
		"summary": map[string]any{
			"model":         "deepseek-r1",
			"modelProvider": "deepseek",
			"thinkingLevel": "low",
		},
	})
	waitUntil(t, 2*time.Second, func() bool {
		s := handle.Summary()
		return s.ModelProvider == "deepseek" && s.Model == "deepseek-r1" && s.ThinkingLevel == "low"
	}, "bridge metadata update from terminal")

	// Verify abrupt disconnect immediately fails pending command.
	callErrCh := make(chan error, 1)
	go func() {
		_, cErr := capProv.GetCapabilities(ctx)
		callErrCh <- cErr
	}()
	_ = readTestCommand(t, ctx, conn)
	if closeErr := conn.CloseNow(); closeErr != nil {
		t.Logf("close conn for disconnect test: %v", closeErr)
	}
	select {
	case cErr := <-callErrCh:
		if cErr == nil || !strings.Contains(strings.ToLower(cErr.Error()), "disconnect") && !strings.Contains(strings.ToLower(cErr.Error()), "closed") {
			t.Fatalf("expected disconnect error, got %v", cErr)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("pending bridge command did not fail promptly on disconnect")
	}

	_ = json.Marshal
}
