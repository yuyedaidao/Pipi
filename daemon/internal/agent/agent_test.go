package agent

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestJSONLFramingGoldenVectorsAnd16MBCap(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "protocol", "test-vectors", "jsonl_framing.json"))
	if err != nil {
		t.Fatalf("read jsonl_framing.json: %v", err)
	}

	var vectors struct {
		Version int `json:"version"`
		Cases   []struct {
			Name            string           `json:"name"`
			RawInput        string           `json:"rawInput"`
			ExpectedRecords []map[string]any `json:"expectedRecords"`
		} `json:"cases"`
		LargeLineSpec struct {
			MustPassBytes   int `json:"mustPassBytes"`
			MaxAllowedBytes int `json:"maxAllowedBytes"`
		} `json:"largeLineSpec"`
	}
	if err := json.Unmarshal(raw, &vectors); err != nil {
		t.Fatalf("unmarshal jsonl_framing.json: %v", err)
	}

	// 1. 逐条验证黄金用例（含 U+2028 / U+2029 不误拆、CRLF 剥离、空行忽略）。
	for _, tc := range vectors.Cases {
		t.Run(tc.Name, func(t *testing.T) {
			reader := NewJSONLReader(strings.NewReader(tc.RawInput), DefaultMaxJSONLLineBytes)
			var got []map[string]any
			for {
				rec, readErr := reader.NextRecord()
				if errors.Is(readErr, io.EOF) {
					break
				}
				if readErr != nil {
					t.Fatalf("NextRecord failed: %v", readErr)
				}
				var m map[string]any
				if err := json.Unmarshal(rec, &m); err != nil {
					t.Fatalf("unmarshal record %q: %v", string(rec), err)
				}
				got = append(got, m)
			}
			if !reflect.DeepEqual(got, tc.ExpectedRecords) {
				t.Fatalf("records mismatch:\nwant: %#v\ngot:  %#v", tc.ExpectedRecords, got)
			}
		})
	}

	// 2. 验证 >128KB（256KB）单行正常解析，不会触发 bufio.Scanner 64KB 截断错误。
	t.Run("large_line_256kb_passes", func(t *testing.T) {
		payload := strings.Repeat("A", vectors.LargeLineSpec.MustPassBytes)
		line := `{"type":"tool_output","chunk":"` + payload + `"}` + "\n"
		reader := NewJSONLReader(strings.NewReader(line), vectors.LargeLineSpec.MaxAllowedBytes)
		rec, readErr := reader.NextRecord()
		if readErr != nil {
			t.Fatalf("expected 256KB record to pass, got %v", readErr)
		}
		var m map[string]string
		if err := json.Unmarshal(rec, &m); err != nil {
			t.Fatalf("unmarshal 256KB record: %v", err)
		}
		if len(m["chunk"]) != vectors.LargeLineSpec.MustPassBytes {
			t.Fatalf("expected chunk len %d, got %d", vectors.LargeLineSpec.MustPassBytes, len(m["chunk"]))
		}
	})

	// 3. 验证超过 16MB 安全上限时安全拒绝且不触发 OOM（通过无限无换行流模拟）。
	t.Run("exceeding_16mb_rejected_safely", func(t *testing.T) {
		reader := NewJSONLReader(&endlessByteReader{b: 'x'}, vectors.LargeLineSpec.MaxAllowedBytes)
		_, readErr := reader.NextRecord()
		if !errors.Is(readErr, ErrLineTooLong) {
			t.Fatalf("expected ErrLineTooLong for >16MB stream, got %v", readErr)
		}
	})
}

type endlessByteReader struct {
	b byte
}

func (e *endlessByteReader) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = e.b
	}
	return len(p), nil
}

func TestValidateAllowedDirBlocksTraversalAndSymlinkEscape(t *testing.T) {
	base := t.TempDir()
	allowed := filepath.Join(base, "work")
	sub := filepath.Join(allowed, "project")
	evilSibling := filepath.Join(base, "work-evil")
	outside := filepath.Join(base, "outside")
	for _, d := range []string{sub, evilSibling, outside} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", d, err)
		}
	}

	// 合法子目录放行。
	got, err := ValidateAllowedDir(sub, []string{allowed})
	if err != nil {
		t.Fatalf("expected subdir allowed, got %v", err)
	}
	wantCanon, err := filepath.EvalSymlinks(sub)
	if err != nil {
		t.Fatalf("eval symlinks: %v", err)
	}
	if got != wantCanon {
		t.Fatalf("expected canonical %q, got %q", wantCanon, got)
	}

	// ".." 路径穿越必须拦截。
	traversal := filepath.Join(sub, "..", "..", "outside")
	if _, err := ValidateAllowedDir(traversal, []string{allowed}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected ErrCwdNotAllowed for .. traversal, got %v", err)
	}

	// 前缀相似兄弟目录（work-evil vs work）必须拦截。
	if _, err := ValidateAllowedDir(evilSibling, []string{allowed}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected ErrCwdNotAllowed for sibling prefix %q, got %v", evilSibling, err)
	}

	// 目录内指向外部目录的符号链接必须经 EvalSymlinks 拦截。
	escapeLink := filepath.Join(allowed, "escape")
	if err := os.Symlink(outside, escapeLink); err != nil {
		t.Fatalf("create escape symlink: %v", err)
	}
	if _, err := ValidateAllowedDir(escapeLink, []string{allowed}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected ErrCwdNotAllowed for symlink escape, got %v", err)
	}

	// 普通文件而非目录必须拦截。
	filePath := filepath.Join(allowed, "file.txt")
	if err := os.WriteFile(filePath, []byte("hi"), 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	if _, err := ValidateAllowedDir(filePath, []string{allowed}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected ErrCwdNotAllowed for non-dir file, got %v", err)
	}
}

func TestValidateAllowedDirBlocksSensitiveHomeDirectories(t *testing.T) {
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)

	normalProj := filepath.Join(fakeHome, "Work", "myproj")
	if err := os.MkdirAll(normalProj, 0o700); err != nil {
		t.Fatalf("mkdir normalProj: %v", err)
	}

	// 普通项目目录允许通过（即使 allowed_roots 包含 $HOME）。
	if _, err := ValidateAllowedDir(normalProj, []string{fakeHome}); err != nil {
		t.Fatalf("expected normal project under HOME allowed, got %v", err)
	}

	// 全部敏感目录及其子目录必须拦截。
	for _, rel := range []string{".ssh", ".gnupg", ".aws", filepath.Join(".config", "pipi"), ".kube"} {
		denied := filepath.Join(fakeHome, rel)
		nested := filepath.Join(denied, "sub")
		if err := os.MkdirAll(nested, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", nested, err)
		}
		if _, err := ValidateAllowedDir(denied, []string{fakeHome}); !errors.Is(err, ErrCwdNotAllowed) {
			t.Fatalf("expected sensitive dir %q blocked, got %v", denied, err)
		}
		if _, err := ValidateAllowedDir(nested, []string{fakeHome}); !errors.Is(err, ErrCwdNotAllowed) {
			t.Fatalf("expected nested sensitive dir %q blocked, got %v", nested, err)
		}
	}

	// 指向 ~/.ssh 的符号链接必须在 EvalSymlinks 后被拦截。
	sshLink := filepath.Join(fakeHome, "Work", "sneaky-link")
	if err := os.Symlink(filepath.Join(fakeHome, ".ssh"), sshLink); err != nil {
		t.Fatalf("symlink sshLink: %v", err)
	}
	if _, err := ValidateAllowedDir(sshLink, []string{fakeHome}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected symlink to ~/.ssh blocked, got %v", err)
	}
}

func TestPiRPCProviderLifecycleEnvFilterUIAndProcessGroupTeardown(t *testing.T) {
	tmp := t.TempDir()
	workDir := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatalf("mkdir workDir: %v", err)
	}

	// 编写伪装 pi --mode rpc 脚本：
	// 1. 校验参数与 PLANNOTATOR_BROWSER=none / PLANNOTATOR_ORIGIN=pi 注入；
	// 2. 启动期先输出非阻塞 setStatus / notify（应被静默过滤）；
	// 3. 响应 get_state、prompt（含 text_delta、阻塞 confirm 弹窗及回复校验、turn_end）；
	// 4. 捕获 SIGINT 后故意不退出，验证 Close 在宽限期后升级至 SIGKILL 彻底回收进程组。
	fakePi := filepath.Join(tmp, "fake-pi.sh")
	const script = `#!/bin/sh
trap '' INT
if [ "$1" != "--mode" ] || [ "$2" != "rpc" ]; then
  echo '{"type":"agent_error","message":"bad args"}'
  exit 1
fi
if [ "$PLANNOTATOR_BROWSER" != "none" ] || [ "$PLANNOTATOR_ORIGIN" != "pi" ]; then
  echo '{"type":"agent_error","message":"missing plannotator env"}'
  exit 1
fi

echo '{"type":"extension_ui_request","id":"nb_1","method":"setStatus","statusKey":"lsp"}'
echo '{"type":"extension_ui_request","id":"nb_2","method":"notify","message":"ready"}'

while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      echo '{"id":"req_state","type":"response","command":"get_state","success":true,"data":{"model":{"id":"claude-sonnet-4-5","contextWindow":200000},"thinkingLevel":"high","isStreaming":false}}'
      ;;
    *'"type":"prompt"'*)
      echo '{"type":"turn_start"}'
      echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"hello from pi"}}'
      echo '{"type":"extension_ui_request","id":"ui_confirm_1","method":"confirm","title":"Confirm migration","message":"Proceed?"}'
      ;;
    *'"type":"extension_ui_response"'*)
      echo '{"type":"turn_end","stopReason":"end_turn"}'
      ;;
    *'"type":"steer"'*)
      echo '{"type":"text_delta","delta":"steered ok"}'
      ;;
    *'"type":"abort"'*)
      echo '{"type":"turn_end","stopReason":"aborted"}'
      ;;
  esac
done
sleep 30
`
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake-pi.sh: %v", err)
	}

	activeCounts := make(chan int, 32)
	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{tmp},
		ShutdownGrace: 150 * time.Millisecond,
		OnActiveCount: func(n int) {
			select {
			case activeCounts <- n:
			default:
			}
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 非白名单目录必须返回 ErrCwdNotAllowed。
	if _, err := provider.Start(ctx, SessionSpec{Cwd: "/tmp"}); !errors.Is(err, ErrCwdNotAllowed) {
		t.Fatalf("expected ErrCwdNotAllowed for /tmp, got %v", err)
	}

	handle, err := provider.Start(ctx, SessionSpec{
		Cwd:   workDir,
		Title: "Spike Verification",
	})
	if err != nil {
		t.Fatalf("Start pi rpc: %v", err)
	}

	// 等待 get_state 更新 model 与 thinkingLevel。
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		sum := handle.Summary()
		if sum.Model == "claude-sonnet-4-5" && sum.ThinkingLevel == "high" {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if sum := handle.Summary(); sum.Model != "claude-sonnet-4-5" || sum.Usage == nil || sum.Usage.ContextWindow != 200000 {
		t.Fatalf("expected get_state hydrated summary, got %+v", sum)
	}

	// 发送 prompt，并验证运行中再次 Prompt 返回 ErrSessionBusy。
	if err := handle.Prompt(ctx, "analyze repo", nil); err != nil {
		t.Fatalf("Prompt: %v", err)
	}
	if err := handle.Prompt(ctx, "duplicate while busy", nil); !errors.Is(err, ErrSessionBusy) {
		t.Fatalf("expected ErrSessionBusy while running, got %v", err)
	}

	// 收集事件：必须看到 text_delta 与阻塞型 ui_confirm_1，绝不能看到 setStatus / notify！
	var (
		gotTextDelta bool
		gotUIReq     *protocol.SessionUIRequestPayload
		gotTurnEnd   bool
	)
	readUntil := time.After(3 * time.Second)
loop:
	for {
		select {
		case ev, ok := <-handle.Events():
			if !ok {
				break loop
			}
			if ev.Kind == EventKindUIRequest && ev.UIRequest != nil {
				if ev.UIRequest.RequestID == "nb_1" || ev.UIRequest.RequestID == "nb_2" {
					t.Fatalf("non-blocking extension_ui_request leaked: %+v", ev.UIRequest)
				}
				if ev.UIRequest.RequestID == "ui_confirm_1" {
					gotUIReq = ev.UIRequest
					// 回复阻塞弹窗，解除 Pi 等待。
					if err := handle.RespondUI(ctx, UIResponse{
						RequestID: "ui_confirm_1",
						Cancelled: false,
						Value:     true,
					}); err != nil {
						t.Fatalf("RespondUI: %v", err)
					}
					// 重复回复已处理的 requestId 必须返回 ErrUIRequestExpired。
					if err := handle.RespondUI(ctx, UIResponse{RequestID: "ui_confirm_1", Value: true}); !errors.Is(err, ErrUIRequestExpired) {
						t.Fatalf("expected ErrUIRequestExpired for duplicate ui response, got %v", err)
					}
				}
			}
			if ev.Kind == EventKindSessionEvent && ev.SessionEvent != nil {
				if ev.SessionEvent.Kind == "text_delta" && strings.Contains(string(ev.SessionEvent.Data), "hello from pi") {
					gotTextDelta = true
				}
				if ev.SessionEvent.Kind == "turn_end" {
					gotTurnEnd = true
					break loop
				}
			}
		case <-readUntil:
			t.Fatalf("timed out waiting for pi rpc events (text=%v ui=%v turnEnd=%v)", gotTextDelta, gotUIReq != nil, gotTurnEnd)
		}
	}

	if !gotTextDelta || gotUIReq == nil || gotUIReq.Kind != "confirm" || !gotTurnEnd {
		t.Fatalf("incomplete rpc cycle: text=%v ui=%+v turnEnd=%v", gotTextDelta, gotUIReq, gotTurnEnd)
	}

	// 验证 steer 与 abort 正常写入。
	if err := handle.Steer(ctx, "focus on B"); err != nil {
		t.Fatalf("Steer: %v", err)
	}
	if err := handle.Abort(ctx); err != nil {
		t.Fatalf("Abort: %v", err)
	}

	// 验证 Close 通过 SIGINT -> 150ms -> SIGKILL 干净回收忽略 SIGINT 的子进程。
	closeStart := time.Now()
	if err := handle.Close(ctx); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if time.Since(closeStart) > 2*time.Second {
		t.Fatalf("Close took too long (%v); SIGKILL escalation may have failed", time.Since(closeStart))
	}
	if len(provider.ListActive()) != 0 {
		t.Fatalf("expected 0 active sessions after Close, got %d", len(provider.ListActive()))
	}
}

func TestPiRPCProviderPlanOnlyModeAndFollowUp(t *testing.T) {
	tmp := t.TempDir()
	workDir := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatalf("mkdir workDir: %v", err)
	}

	argsFile := filepath.Join(tmp, "args.txt")
	envFile := filepath.Join(tmp, "env.txt")
	fakePi := filepath.Join(tmp, "fake-pi-plan.sh")
	script := `#!/bin/sh
printf '%s\n' "$@" > "` + argsFile + `"
printf 'PIPI_SESSION_MODE=%s\nPLANNOTATOR_BROWSER=%s\n' "$PIPI_SESSION_MODE" "$PLANNOTATOR_BROWSER" > "` + envFile + `"
while IFS= read -r line; do
  case "$line" in
    *'"type":"follow_up"'*)
      echo '{"type":"text_delta","delta":"followup received"}'
      ;;
  esac
done
`
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake-pi-plan.sh: %v", err)
	}

	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{tmp},
		ShutdownGrace: 150 * time.Millisecond,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 非法 mode 必须拒绝。
	if _, err := provider.Start(ctx, SessionSpec{Cwd: workDir, Mode: "unsafe_mode"}); !errors.Is(err, ErrInvalidSessionMode) {
		t.Fatalf("expected ErrInvalidSessionMode, got %v", err)
	}

	handle, err := provider.Start(ctx, SessionSpec{
		Cwd:   workDir,
		Title: "Read Only Plan",
		Mode:  protocol.SessionModePlanOnly,
	})
	if err != nil {
		t.Fatalf("Start plan_only pi rpc: %v", err)
	}
	defer func() {
		if closeErr := handle.Close(context.Background()); closeErr != nil {
			t.Errorf("close plan_only handle: %v", closeErr)
		}
	}()

	if handle.Summary().Mode != protocol.SessionModePlanOnly {
		t.Fatalf("expected summary mode plan_only, got %q", handle.Summary().Mode)
	}

	// 等待子进程写入 args.txt 与 env.txt。
	deadline := time.Now().Add(2 * time.Second)
	var argsText, envText string
	for time.Now().Before(deadline) {
		if b, rErr := os.ReadFile(argsFile); rErr == nil && len(b) > 0 {
			argsText = string(b)
		}
		if b, rErr := os.ReadFile(envFile); rErr == nil && len(b) > 0 {
			envText = string(b)
		}
		if argsText != "" && envText != "" {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	for _, want := range []string{"--tools\n+grep,+find,+ls", "--exclude-tools\nbash,powershell,edit,write", "--append-system-prompt\nPipi Plan-Only safety mode is active."} {
		if !strings.Contains(argsText, want) {
			t.Fatalf("expected args to contain %q, got:\n%s", want, argsText)
		}
	}
	if !strings.Contains(envText, "PIPI_SESSION_MODE=plan_only") || !strings.Contains(envText, "PLANNOTATOR_BROWSER=none") {
		t.Fatalf("unexpected env vars:\n%s", envText)
	}

	// 验证 FollowUp 写入 stdin 并产生 delivery=follow_up 的 user_message 事件。
	if err := handle.FollowUp(ctx, "after this, run tests"); err != nil {
		t.Fatalf("FollowUp: %v", err)
	}
	var gotFollowUpEvent, gotFollowUpReply bool
	timeout := time.After(2 * time.Second)
loop:
	for !gotFollowUpEvent || !gotFollowUpReply {
		select {
		case ev, ok := <-handle.Events():
			if !ok {
				break loop
			}
			if ev.Kind == EventKindSessionEvent && ev.SessionEvent != nil {
				data := string(ev.SessionEvent.Data)
				if ev.SessionEvent.Kind == "user_message" && strings.Contains(data, `"delivery":"follow_up"`) {
					gotFollowUpEvent = true
				}
				if ev.SessionEvent.Kind == "text_delta" && strings.Contains(data, "followup received") {
					gotFollowUpReply = true
				}
			}
		case <-timeout:
			t.Fatalf("timed out waiting for follow_up events (userMsg=%v reply=%v)", gotFollowUpEvent, gotFollowUpReply)
		}
	}
}

func TestPiRPCProviderScratchpadSession(t *testing.T) {
	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "allowed")
	scratchRoot := filepath.Join(tmp, "scratchpad")
	if err := os.MkdirAll(allowedRoot, 0o700); err != nil {
		t.Fatalf("mkdir allowedRoot: %v", err)
	}

	fakePi := filepath.Join(tmp, "fake-pi-scratch.sh")
	script := "#!/bin/sh\nwhile IFS= read -r line; do :; done\n"
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake-pi-scratch.sh: %v", err)
	}

	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:       fakePi,
		AllowedRoots:   []string{allowedRoot},
		ScratchpadRoot: scratchRoot,
		ShutdownGrace:  150 * time.Millisecond,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	handle, err := provider.Start(ctx, SessionSpec{
		SessionID:  "sess_scratch_01",
		Cwd:        "",
		Scratchpad: true,
	})
	if err != nil {
		t.Fatalf("Start scratchpad session: %v", err)
	}
	defer func() {
		if closeErr := handle.Close(context.Background()); closeErr != nil {
			t.Errorf("close scratchpad handle: %v", closeErr)
		}
	}()

	summary := handle.Summary()
	if !summary.IsScratchpad {
		t.Fatalf("expected IsScratchpad=true, got false")
	}
	if summary.ProjectName != "Scratchpad" {
		t.Fatalf("expected ProjectName=Scratchpad, got %q", summary.ProjectName)
	}
	if summary.Title != "" {
		t.Fatalf("expected empty untitled Scratchpad Title, got %q", summary.Title)
	}
	canonicalScratchRoot, err := filepath.EvalSymlinks(scratchRoot)
	if err != nil {
		t.Fatalf("eval scratchRoot symlinks: %v", err)
	}
	wantDir := filepath.Join(canonicalScratchRoot, "sess_scratch_01")
	if summary.Cwd != wantDir {
		t.Fatalf("expected scratchpad Cwd %q, got %q", wantDir, summary.Cwd)
	}
	info, err := os.Stat(summary.Cwd)
	if err != nil || !info.IsDir() {
		t.Fatalf("expected scratchpad dir to exist: err=%v", err)
	}
}

func TestPiRPCProviderSessionFileAndInitialSeqAndTrustedResume(t *testing.T) {
	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "allowed")
	piSessionsDir := filepath.Join(tmp, "pi-sessions")
	if err := os.MkdirAll(allowedRoot, 0o700); err != nil {
		t.Fatalf("mkdir allowedRoot: %v", err)
	}
	if err := os.MkdirAll(piSessionsDir, 0o700); err != nil {
		t.Fatalf("mkdir piSessionsDir: %v", err)
	}
	sessionFile := filepath.Join(piSessionsDir, "session-abc.jsonl")
	if err := os.WriteFile(sessionFile, []byte("{}\n"), 0o600); err != nil {
		t.Fatalf("write sessionFile: %v", err)
	}
	outsideFile := filepath.Join(tmp, "outside.jsonl")
	if err := os.WriteFile(outsideFile, []byte("{}\n"), 0o600); err != nil {
		t.Fatalf("write outsideFile: %v", err)
	}
	symlinkEscape := filepath.Join(piSessionsDir, "escape.jsonl")
	if err := os.Symlink(outsideFile, symlinkEscape); err != nil {
		t.Fatalf("symlink escape: %v", err)
	}

	argsLog := filepath.Join(tmp, "args.log")
	fakePi := filepath.Join(tmp, "fake-pi-resume.sh")
	script := `#!/bin/sh
printf "%s\n" "$@" > "` + argsLog + `"
while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      echo '{"id":"req_state","type":"response","command":"get_state","success":true,"data":{"sessionFile":"` + sessionFile + `","thinkingLevel":"medium","isStreaming":false}}'
      ;;
    *'"type":"prompt"'*)
      echo '{"type":"turn_end","stopReason":"end_turn"}'
      ;;
  esac
done
`
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake-pi-resume.sh: %v", err)
	}

	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{allowedRoot},
		PiSessionsDir: piSessionsDir,
		ShutdownGrace: 150 * time.Millisecond,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. ValidateResumeSessionFile rejects symlink escape and non-.jsonl files.
	if _, err := ValidateResumeSessionFile(symlinkEscape, []string{allowedRoot}, piSessionsDir); err == nil {
		t.Fatal("expected symlink escape to be rejected")
	}
	nonJSONL := filepath.Join(piSessionsDir, "notes.txt")
	if err := os.WriteFile(nonJSONL, []byte("hi"), 0o600); err != nil {
		t.Fatalf("write nonJSONL: %v", err)
	}
	if _, err := ValidateResumeSessionFile(nonJSONL, []string{allowedRoot}, piSessionsDir); err == nil {
		t.Fatal("expected non-.jsonl file to be rejected")
	}

	// 2. TrustedResumeFile allows .jsonl inside piSessionsDir and seeds InitialSeq.
	handle, err := provider.Start(ctx, SessionSpec{
		SessionID:         "sess_resume_01",
		Cwd:               allowedRoot,
		ResumeSessionPath: sessionFile,
		TrustedResumeFile: true,
		InitialSeq:        10,
	})
	if err != nil {
		t.Fatalf("Start trusted resume: %v", err)
	}
	defer func() {
		if closeErr := handle.Close(context.Background()); closeErr != nil {
			t.Errorf("close handle: %v", closeErr)
		}
	}()

	if sfp, ok := handle.(SessionFileProvider); !ok || sfp.SessionFile() == "" {
		t.Fatalf("expected SessionFileProvider to expose resumed session file")
	}

	if promptErr := handle.Prompt(ctx, "continue", nil); promptErr != nil {
		t.Fatalf("prompt: %v", promptErr)
	}

	var gotUserSeq uint64
	var gotSessionFile string
	var gotTurnEnd bool
	deadline := time.After(3 * time.Second)
	for gotUserSeq == 0 || gotSessionFile == "" || !gotTurnEnd {
		select {
		case ev := <-handle.Events():
			if ev.Kind == EventKindSessionEvent && ev.SessionEvent != nil {
				if ev.SessionEvent.Kind == "user_message" {
					gotUserSeq = ev.SessionEvent.Seq
				}
				if ev.SessionEvent.Kind == "turn_end" {
					gotTurnEnd = true
				}
			}
			if ev.Kind == EventKindSessionUpdated && ev.SessionFile != "" {
				gotSessionFile = ev.SessionFile
			}
		case <-deadline:
			t.Fatalf("timed out waiting for resumed events (seq=%d sessionFile=%q turnEnd=%v)", gotUserSeq, gotSessionFile, gotTurnEnd)
		}
	}
	rawArgs, err := os.ReadFile(argsLog)
	if err != nil || !strings.Contains(string(rawArgs), "--session") {
		t.Fatalf("expected --session flag in args, got %q err=%v", string(rawArgs), err)
	}
	if gotUserSeq <= 10 {
		t.Fatalf("expected resumed event seq > 10, got %d", gotUserSeq)
	}
	if gotSessionFile != sessionFile {
		t.Fatalf("expected sessionFile %q, got %q", sessionFile, gotSessionFile)
	}
}

func TestPiRPCMultiStepAgentRunStaysRunning(t *testing.T) {
	tmp := t.TempDir()
	allowedRoot := filepath.Join(tmp, "repo")
	if err := os.MkdirAll(allowedRoot, 0o700); err != nil {
		t.Fatalf("mkdir repo: %v", err)
	}

	fakePi := filepath.Join(tmp, "fake-pi-multistep.sh")
	const script = `#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"type":"get_state"'*)
      echo '{"id":"req_state","type":"response","command":"get_state","success":true,"data":{"isStreaming":false}}'
      ;;
    *'"type":"prompt"'*)
      echo '{"type":"agent_start"}'
      echo '{"type":"turn_start"}'
      echo '{"type":"tool_execution_start","toolCallId":"t1","toolName":"bash","summary":"ls"}'
      echo '{"type":"tool_execution_end","toolCallId":"t1","isError":false,"result":"ok"}'
      echo '{"type":"turn_end","stopReason":"tool_use"}'
      echo '{"type":"turn_start"}'
      echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"final answer"}}'
      echo '{"type":"turn_end","stopReason":"end_turn"}'
      echo '{"type":"agent_end","stopReason":"end_turn"}'
      ;;
  esac
done
`
	if err := os.WriteFile(fakePi, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake script: %v", err)
	}

	provider := NewPiRPCProvider(PiRPCOptions{
		PiBinary:      fakePi,
		AllowedRoots:  []string{tmp},
		ShutdownGrace: 100 * time.Millisecond,
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	handle, err := provider.Start(ctx, SessionSpec{Cwd: allowedRoot})
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer func() {
		if closeErr := handle.Close(context.Background()); closeErr != nil {
			t.Errorf("close handle: %v", closeErr)
		}
	}()

	if err := handle.Prompt(ctx, "do multi-step", nil); err != nil {
		t.Fatalf("Prompt: %v", err)
	}

	var (
		turnStarts int
		turnEnds   int
		idleCount  int
		gotText    bool
	)
	deadline := time.After(3 * time.Second)
	for turnEnds == 0 {
		select {
		case ev := <-handle.Events():
			if ev.Kind == EventKindSessionEvent && ev.SessionEvent != nil {
				switch ev.SessionEvent.Kind {
				case "turn_start":
					turnStarts++
				case "turn_end":
					turnEnds++
				case "text_delta":
					if strings.Contains(string(ev.SessionEvent.Data), "final answer") {
						gotText = true
					}
				}
			}
			if ev.Kind == EventKindSessionUpdated && ev.Summary != nil && ev.Summary.State == protocol.SessionStateIdle {
				idleCount++
			}
		case <-deadline:
			t.Fatalf("timed out (starts=%d ends=%d idle=%d text=%v)", turnStarts, turnEnds, idleCount, gotText)
		}
	}

	if turnStarts != 1 || turnEnds != 1 || !gotText {
		t.Fatalf("expected single outer turn (starts=%d ends=%d gotText=%v)", turnStarts, turnEnds, gotText)
	}
	if handle.Summary().State != protocol.SessionStateIdle {
		t.Fatalf("expected idle after agent_end, got %s", handle.Summary().State)
	}
}
