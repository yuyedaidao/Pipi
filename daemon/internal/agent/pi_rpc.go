package agent

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	ProviderKindPiRPC         = "pi-rpc"
	defaultShutdownGrace      = 3 * time.Second
	defaultEventChanCapacity  = 256
	defaultMaxToolOutputBytes = 16 * 1024
	defaultUITimeoutMs        = 300000
	planOnlySystemPrompt      = "Pipi Plan-Only safety mode is active. Do NOT modify files, create files, or run shell commands. Only read and inspect the repository, analyze risks, and produce a structured implementation plan for user approval."
)

// PiRPCOptions 配置 PiRPCProvider 的可执行路径、目录白名单、超时及防休眠联动回调。
type PiRPCOptions struct {
	PiBinary           string
	AllowedRoots       []string
	ScratchpadRoot     string
	PiSessionsDir      string
	ExtraArgs          []string
	MaxLineBytes       int
	ShutdownGrace      time.Duration
	MaxToolOutputBytes int
	Now                func() time.Time
	Logger             *slog.Logger
	OnActiveCount      func(activeCount int)
}

// PiRPCProvider 通过 `pi --mode rpc` 子进程管理宿主机托管会话（M1 基础版，ADR-06）。
type PiRPCProvider struct {
	piBinary           string
	allowedRoots       []string
	scratchpadRoot     string
	piSessionsDir      string
	extraArgs          []string
	maxLineBytes       int
	shutdownGrace      time.Duration
	maxToolOutputBytes int
	now                func() time.Time
	logger             *slog.Logger
	onActiveCount      func(activeCount int)

	mu       sync.RWMutex
	sessions map[string]*piRPCSession
}

// 编译期断言：PiRPCProvider 实现 agent.Provider，piRPCSession 实现 agent.SessionHandle 与 SessionFileProvider。
var (
	_ Provider                    = (*PiRPCProvider)(nil)
	_ SessionHandle               = (*piRPCSession)(nil)
	_ SessionFileProvider         = (*piRPCSession)(nil)
	_ SessionCapabilitiesProvider = (*piRPCSession)(nil)
)

// NewPiRPCProvider 创建 PiRPCProvider 实例。
func NewPiRPCProvider(opts PiRPCOptions) *PiRPCProvider {
	if opts.PiBinary == "" {
		opts.PiBinary = "pi"
	}
	if opts.MaxLineBytes <= 0 {
		opts.MaxLineBytes = DefaultMaxJSONLLineBytes
	}
	if opts.ShutdownGrace <= 0 {
		opts.ShutdownGrace = defaultShutdownGrace
	}
	if opts.MaxToolOutputBytes <= 0 {
		opts.MaxToolOutputBytes = defaultMaxToolOutputBytes
	}
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	roots := append([]string(nil), opts.AllowedRoots...)
	extra := append([]string(nil), opts.ExtraArgs...)

	return &PiRPCProvider{
		piBinary:           opts.PiBinary,
		allowedRoots:       roots,
		scratchpadRoot:     strings.TrimSpace(opts.ScratchpadRoot),
		piSessionsDir:      strings.TrimSpace(opts.PiSessionsDir),
		extraArgs:          extra,
		maxLineBytes:       opts.MaxLineBytes,
		shutdownGrace:      opts.ShutdownGrace,
		maxToolOutputBytes: opts.MaxToolOutputBytes,
		now:                opts.Now,
		logger:             opts.Logger,
		onActiveCount:      opts.OnActiveCount,
		sessions:           make(map[string]*piRPCSession),
	}
}

func (p *PiRPCProvider) effectivePiSessionsDir() string {
	if p.piSessionsDir != "" {
		return p.piSessionsDir
	}
	return DefaultPiSessionsDir()
}

// Kind 返回该 Provider 的协议标识 "pi-rpc"。
func (p *PiRPCProvider) Kind() string {
	return ProviderKindPiRPC
}

// ListActive 返回当前所有未关闭托管会话的只读摘要快照。
func (p *PiRPCProvider) ListActive() []protocol.SessionSummary {
	p.mu.RLock()
	defer p.mu.RUnlock()
	out := make([]protocol.SessionSummary, 0, len(p.sessions))
	for _, s := range p.sessions {
		out = append(out, s.Summary())
	}
	return out
}

// CloseAll 在守护进程退出时优雅关闭所有活跃 Pi RPC 子进程。
func (p *PiRPCProvider) CloseAll(ctx context.Context) {
	p.mu.RLock()
	list := make([]*piRPCSession, 0, len(p.sessions))
	for _, s := range p.sessions {
		list = append(list, s)
	}
	p.mu.RUnlock()

	for _, s := range list {
		if err := s.Close(ctx); err != nil {
			p.logger.Warn("close pi rpc session during shutdown failed", "sessionId", s.id, "err", err)
		}
	}
}

// Start 校验工作目录白名单后拉起 `pi --mode rpc` 子进程并建立双向 JSONL 管道。
func (p *PiRPCProvider) Start(ctx context.Context, spec SessionSpec) (SessionHandle, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	var err error
	sessionID := strings.TrimSpace(spec.SessionID)
	if sessionID == "" {
		sessionID, err = generateSessionID()
		if err != nil {
			return nil, err
		}
	}

	var canonicalCwd string
	var projectName string
	if spec.Scratchpad {
		baseDir := p.scratchpadRoot
		if baseDir == "" {
			if cacheDir, cacheErr := os.UserCacheDir(); cacheErr == nil && strings.TrimSpace(cacheDir) != "" {
				baseDir = filepath.Join(cacheDir, "pipi", "scratchpad")
			} else {
				baseDir = filepath.Join(os.TempDir(), "pipi-scratchpad")
			}
		}
		scratchDir := filepath.Join(baseDir, sessionID)
		if mkErr := os.MkdirAll(scratchDir, 0o700); mkErr != nil {
			return nil, fmt.Errorf("%w: create scratchpad dir: %w", ErrPiStartFailed, mkErr)
		}
		resolved, symErr := filepath.EvalSymlinks(scratchDir)
		if symErr != nil {
			return nil, fmt.Errorf("%w: resolve scratchpad dir: %w", ErrCwdNotAllowed, symErr)
		}
		canonicalCwd = filepath.Clean(resolved)
		if IsSensitivePath(canonicalCwd) {
			return nil, fmt.Errorf("%w: scratchpad dir %q is inside a protected sensitive directory", ErrCwdNotAllowed, canonicalCwd)
		}
		projectName = "Scratchpad"
	} else {
		canonicalCwd, err = ValidateAllowedDir(spec.Cwd, p.allowedRoots)
		if err != nil {
			return nil, err
		}
		projectName = filepath.Base(canonicalCwd)
	}

	var canonicalResume string
	if strings.TrimSpace(spec.ResumeSessionPath) != "" {
		if spec.TrustedResumeFile {
			canonicalResume, err = ValidateResumeSessionFile(spec.ResumeSessionPath, p.allowedRoots, p.effectivePiSessionsDir())
		} else {
			canonicalResume, err = ValidateAllowedPath(spec.ResumeSessionPath, p.allowedRoots)
		}
		if err != nil {
			return nil, fmt.Errorf("resumeSessionPath denied: %w", err)
		}
	}

	mode := strings.TrimSpace(spec.Mode)
	if mode == "" {
		mode = protocol.SessionModeNormal
	}
	if mode != protocol.SessionModeNormal && mode != protocol.SessionModePlanOnly {
		return nil, fmt.Errorf("%w: %q", ErrInvalidSessionMode, mode)
	}
	title := strings.TrimSpace(spec.Title)
	if IsDefaultSessionTitle(title, projectName, spec.Scratchpad) {
		title = ""
	}

	args := make([]string, 0, 10+len(p.extraArgs))
	args = append(args, "--mode", "rpc")
	if mode == protocol.SessionModePlanOnly {
		// 启用只读工具并禁用 bash/powershell/edit/write，同时保留扩展（如 plannotator）。
		args = append(args,
			"--tools", "+grep,+find,+ls",
			"--exclude-tools", "bash,powershell,edit,write",
			"--append-system-prompt", planOnlySystemPrompt,
		)
	}
	args = append(args, p.extraArgs...)
	if canonicalResume != "" {
		args = append(args, "--session", canonicalResume)
	}

	// #nosec G204 -- piBinary 来自受控配置 paths.pi_binary，参数为固定标志与白名单校验后的路径
	cmd := exec.Command(p.piBinary, args...)
	cmd.Dir = canonicalCwd
	cmd.Env = buildPiEnv(os.Environ(), mode, sessionID)
	// 独立进程组（Setpgid=true），确保 Close 时 SIGINT -> SIGKILL 完整回收子进程树。
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("%w: open stdin pipe: %w", ErrPiStartFailed, err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("%w: open stdout pipe: %w", ErrPiStartFailed, err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, fmt.Errorf("%w: open stderr pipe: %w", ErrPiStartFailed, err)
	}

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrPiStartFailed, err)
	}

	nowMs := p.now().UnixMilli()
	sess := &piRPCSession{
		id:          sessionID,
		provider:    p,
		cmd:         cmd,
		pgid:        cmd.Process.Pid,
		stdin:       stdin,
		eventsCh:    make(chan NormalizedEvent, defaultEventChanCapacity),
		waitDone:    make(chan struct{}),
		pendingUI:   make(map[string]string),
		pendingRPC:  make(map[string]chan rpcCommandResponse),
		sessionFile: canonicalResume,
		seq:         spec.InitialSeq,
		summary: protocol.SessionSummary{
			SessionID:    sessionID,
			Provider:     ProviderKindPiRPC,
			Source:       protocol.SessionSourceRPC,
			Mode:         mode,
			Cwd:          canonicalCwd,
			ProjectName:  projectName,
			Title:        title,
			State:        protocol.SessionStateIdle,
			LatestSeq:    spec.InitialSeq,
			IsScratchpad: spec.Scratchpad,
			UpdatedAt:    nowMs,
		},
	}

	p.mu.Lock()
	p.sessions[sessionID] = sess
	p.mu.Unlock()
	p.notifyActiveCount()

	p.logger.Info("started pi rpc session",
		"sessionId", sessionID,
		"cwd", canonicalCwd,
		"mode", mode,
		"pid", cmd.Process.Pid,
	)

	go sess.drainStderr(stderr)
	go sess.readStdoutLoop(stdout)

	// 按 docs/spike-findings.md §2.2 主动探测初始模型、上下文窗口与思考档位。
	if initErr := sess.sendCommand(map[string]any{
		"id":   sess.nextCmdID("state"),
		"type": "get_state",
	}); initErr != nil {
		p.logger.Debug("initial get_state send failed", "sessionId", sessionID, "err", initErr)
	}

	return sess, nil
}

func (p *PiRPCProvider) removeSession(sessionID string) {
	p.mu.Lock()
	delete(p.sessions, sessionID)
	p.mu.Unlock()
	p.notifyActiveCount()
}

func (p *PiRPCProvider) notifyActiveCount() {
	if p.onActiveCount == nil {
		return
	}
	p.mu.RLock()
	active := 0
	for _, s := range p.sessions {
		st := s.Summary().State
		if st == protocol.SessionStateRunning ||
			st == protocol.SessionStateWaitingReview ||
			st == protocol.SessionStateWaitingUI {
			active++
		}
	}
	p.mu.RUnlock()
	p.onActiveCount(active)
}

type piRPCSession struct {
	id       string
	provider *PiRPCProvider
	cmd      *exec.Cmd
	pgid     int

	stdinMu sync.Mutex
	stdin   io.WriteCloser

	stateMu     sync.Mutex
	summary     protocol.SessionSummary
	sessionFile string
	pendingUI   map[string]string // requestId -> Pi method ("confirm"|"select"|"input"|"editor")
	seq         uint64
	turnSeq     uint64
	curTurnID   string
	inAgentRun  bool
	closed      bool

	cmdCounter   atomic.Uint64
	pendingRPCMu sync.Mutex
	pendingRPC   map[string]chan rpcCommandResponse
	emitMu       sync.RWMutex
	eventsClosed bool
	eventsCh     chan NormalizedEvent
	waitDone     chan struct{}
	closeOnce    sync.Once
}

type rpcCommandResponse struct {
	command string
	success bool
	errMsg  string
	data    map[string]any
}

func (s *piRPCSession) ID() string {
	return s.id
}

func (s *piRPCSession) SessionFile() string {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	return s.sessionFile
}

func (s *piRPCSession) SetTitle(title string) {
	cleaned := NormalizeExplicitSessionTitle(title)
	if cleaned == "" {
		return
	}
	s.stateMu.Lock()
	s.summary.Title = cleaned
	s.stateMu.Unlock()
}

func (s *piRPCSession) Events() <-chan NormalizedEvent {
	return s.eventsCh
}

func (s *piRPCSession) Summary() protocol.SessionSummary {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	cp := s.summary
	if s.summary.Usage != nil {
		u := *s.summary.Usage
		cp.Usage = &u
	}
	if s.summary.PendingReviewID != nil {
		v := *s.summary.PendingReviewID
		cp.PendingReviewID = &v
	}
	if s.summary.PendingUIRequestID != nil {
		v := *s.summary.PendingUIRequestID
		cp.PendingUIRequestID = &v
	}
	return cp
}

func (s *piRPCSession) Prompt(ctx context.Context, text string, attachments []Attachment) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return ErrSessionClosed
	}
	if s.summary.State == protocol.SessionStateRunning {
		s.stateMu.Unlock()
		return ErrSessionBusy
	}
	s.summary.State = protocol.SessionStateRunning
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	s.stateMu.Unlock()
	s.provider.notifyActiveCount()

	cmdPayload := map[string]any{
		"id":      s.nextCmdID("prompt"),
		"type":    "prompt",
		"message": text,
	}
	if len(attachments) > 0 {
		cmdPayload["attachments"] = attachments
	}
	if err := s.sendCommand(cmdPayload); err != nil {
		return err
	}
	s.emitSessionEvent("user_message", map[string]any{
		"text":     text,
		"delivery": "prompt",
	})
	s.emitSummaryUpdate()
	return nil
}

func (s *piRPCSession) Steer(ctx context.Context, text string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	if err := s.sendCommand(map[string]any{
		"id":      s.nextCmdID("steer"),
		"type":    "steer",
		"message": text,
	}); err != nil {
		return err
	}
	s.emitSessionEvent("user_message", map[string]any{
		"text":     text,
		"delivery": "steer",
	})
	return nil
}

func (s *piRPCSession) FollowUp(ctx context.Context, text string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	if err := s.sendCommand(map[string]any{
		"id":      s.nextCmdID("followup"),
		"type":    "follow_up",
		"message": text,
	}); err != nil {
		return err
	}
	s.emitSessionEvent("user_message", map[string]any{
		"text":     text,
		"delivery": "follow_up",
	})
	return nil
}

func (s *piRPCSession) Abort(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendCommand(map[string]any{
		"id":   s.nextCmdID("abort"),
		"type": "abort",
	})
}

func (s *piRPCSession) SetModel(ctx context.Context, providerName, modelID string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendCommand(map[string]any{
		"id":       s.nextCmdID("model"),
		"type":     "set_model",
		"provider": providerName,
		"modelId":  modelID,
	})
}

func (s *piRPCSession) SetThinkingLevel(ctx context.Context, level string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	return s.sendCommand(map[string]any{
		"id":    s.nextCmdID("thinking"),
		"type":  "set_thinking_level",
		"level": level,
	})
}

func (s *piRPCSession) Compact(ctx context.Context, customInstructions string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := s.ensureOpen(); err != nil {
		return err
	}
	payload := map[string]any{
		"id":   s.nextCmdID("compact"),
		"type": "compact",
	}
	if customInstructions != "" {
		payload["customInstructions"] = customInstructions
	}
	return s.sendCommand(payload)
}

func (s *piRPCSession) callRPC(ctx context.Context, cmdType string, fields map[string]any) (rpcCommandResponse, error) {
	if err := ctx.Err(); err != nil {
		return rpcCommandResponse{}, err
	}
	if err := s.ensureOpen(); err != nil {
		return rpcCommandResponse{}, err
	}

	callCtx := ctx
	cancel := func() {}
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		callCtx, cancel = context.WithTimeout(ctx, 8*time.Second)
	}
	defer cancel()

	id := s.nextCmdID(cmdType)
	ch := make(chan rpcCommandResponse, 1)

	s.pendingRPCMu.Lock()
	if s.pendingRPC == nil {
		s.pendingRPC = make(map[string]chan rpcCommandResponse)
	}
	s.pendingRPC[id] = ch
	s.pendingRPCMu.Unlock()

	defer func() {
		s.pendingRPCMu.Lock()
		delete(s.pendingRPC, id)
		s.pendingRPCMu.Unlock()
	}()

	payload := make(map[string]any, len(fields)+2)
	for k, v := range fields {
		payload[k] = v
	}
	payload["id"] = id
	payload["type"] = cmdType

	if err := s.sendCommand(payload); err != nil {
		return rpcCommandResponse{}, err
	}

	select {
	case resp := <-ch:
		return resp, nil
	case <-s.waitDone:
		return rpcCommandResponse{}, ErrSessionClosed
	case <-callCtx.Done():
		return rpcCommandResponse{}, callCtx.Err()
	}
}

func (s *piRPCSession) applyStateData(data map[string]any) (providerName, modelID, modelName, thinkingLevel string, reasoning bool, levelMap any) {
	s.stateMu.Lock()
	if modelObj, hasModel := data["model"].(map[string]any); hasModel {
		if prov, okProv := modelObj["provider"].(string); okProv && strings.TrimSpace(prov) != "" {
			providerName = strings.TrimSpace(prov)
			s.summary.ModelProvider = providerName
		}
		if id, okID := modelObj["id"].(string); okID && strings.TrimSpace(id) != "" {
			modelID = strings.TrimSpace(id)
			s.summary.Model = modelID
		}
		if name, okName := modelObj["name"].(string); okName && strings.TrimSpace(name) != "" {
			modelName = strings.TrimSpace(name)
		}
		if r, okR := modelObj["reasoning"].(bool); okR {
			reasoning = r
		}
		levelMap = modelObj["thinkingLevelMap"]
		if cw, okCW := modelObj["contextWindow"].(float64); okCW && cw > 0 {
			if s.summary.Usage == nil {
				s.summary.Usage = &protocol.UsageSummary{}
			}
			s.summary.Usage.ContextWindow = int(cw)
		}
	}
	if lvl, okLvl := data["thinkingLevel"].(string); okLvl && strings.TrimSpace(lvl) != "" {
		thinkingLevel = strings.TrimSpace(lvl)
		s.summary.ThinkingLevel = thinkingLevel
	}
	if streaming, okStr := data["isStreaming"].(bool); okStr && streaming {
		s.summary.State = protocol.SessionStateRunning
	}
	if sf, okSF := data["sessionFile"].(string); okSF && strings.TrimSpace(sf) != "" {
		s.sessionFile = strings.TrimSpace(sf)
	}
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	if providerName == "" {
		providerName = s.summary.ModelProvider
	}
	if modelID == "" {
		modelID = s.summary.Model
	}
	if modelName == "" {
		modelName = modelID
	}
	if thinkingLevel == "" {
		thinkingLevel = s.summary.ThinkingLevel
	}
	s.stateMu.Unlock()
	s.provider.notifyActiveCount()
	s.emitSummaryUpdate()
	return providerName, modelID, modelName, thinkingLevel, reasoning, levelMap
}

func (s *piRPCSession) fetchAvailableThinkingLevels(ctx context.Context, reasoning bool, levelMap any) []string {
	resp, err := s.callRPC(ctx, "get_available_thinking_levels", nil)
	if err == nil && resp.success {
		if parsed := parseThinkingLevelsFromRPCData(resp.data); len(parsed) > 0 {
			return parsed
		}
	}
	return thinkingLevelsFromMap(levelMap, reasoning)
}

func (s *piRPCSession) GetCapabilities(ctx context.Context) (protocol.SessionCapabilitiesResponse, error) {
	stateResp, err := s.callRPC(ctx, "get_state", nil)
	if err != nil {
		return protocol.SessionCapabilitiesResponse{}, err
	}
	if !stateResp.success {
		return protocol.SessionCapabilitiesResponse{}, fmt.Errorf("pi get_state failed: %s", stateResp.errMsg)
	}
	prov, modelID, modelName, thinkingLevel, reasoning, levelMap := s.applyStateData(stateResp.data)

	models := []protocol.ModelDescriptor{}
	if modelsResp, mErr := s.callRPC(ctx, "get_available_models", nil); mErr == nil && modelsResp.success {
		models = parseModelsFromRPCData(modelsResp.data)
	}

	availableLevels := s.fetchAvailableThinkingLevels(ctx, reasoning, levelMap)
	if len(availableLevels) == 0 {
		availableLevels = []string{"off"}
	}

	commands := parseCommandsFromRPCData(nil)
	if cmdResp, cErr := s.callRPC(ctx, "get_commands", nil); cErr == nil && cmdResp.success {
		commands = parseCommandsFromRPCData(cmdResp.data)
	}

	return protocol.SessionCapabilitiesResponse{
		CurrentProvider:         prov,
		CurrentModelID:          modelID,
		CurrentModelName:        modelName,
		ThinkingLevel:           thinkingLevel,
		AvailableThinkingLevels: availableLevels,
		Models:                  models,
		Commands:                commands,
	}, nil
}

func (s *piRPCSession) SetModelWithResult(ctx context.Context, providerName, modelID string) (protocol.SessionModelUpdateResult, error) {
	prov := strings.TrimSpace(providerName)
	mid := strings.TrimSpace(modelID)
	if prov == "" || mid == "" {
		return protocol.SessionModelUpdateResult{}, errors.New("provider and modelId are required")
	}

	resp, err := s.callRPC(ctx, "set_model", map[string]any{
		"provider": prov,
		"modelId":  mid,
	})
	if err != nil {
		return protocol.SessionModelUpdateResult{}, err
	}
	if !resp.success {
		if resp.errMsg == "" {
			resp.errMsg = "set_model rejected by pi"
		}
		return protocol.SessionModelUpdateResult{}, errors.New(resp.errMsg)
	}

	stateResp, stateErr := s.callRPC(ctx, "get_state", nil)
	if stateErr == nil && stateResp.success {
		curProv, curID, curName, thinkingLevel, reasoning, levelMap := s.applyStateData(stateResp.data)
		levels := s.fetchAvailableThinkingLevels(ctx, reasoning, levelMap)
		return protocol.SessionModelUpdateResult{
			CurrentProvider:         curProv,
			CurrentModelID:          curID,
			CurrentModelName:        curName,
			ThinkingLevel:           thinkingLevel,
			AvailableThinkingLevels: levels,
		}, nil
	}

	s.stateMu.Lock()
	s.summary.ModelProvider = prov
	s.summary.Model = mid
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	lvl := s.summary.ThinkingLevel
	s.stateMu.Unlock()
	s.emitSummaryUpdate()

	return protocol.SessionModelUpdateResult{
		CurrentProvider:         prov,
		CurrentModelID:          mid,
		CurrentModelName:        mid,
		ThinkingLevel:           lvl,
		AvailableThinkingLevels: thinkingLevelsFromMap(nil, true),
	}, nil
}

func (s *piRPCSession) SetThinkingLevelWithResult(ctx context.Context, level string) (protocol.SessionThinkingUpdateResult, error) {
	lvl := strings.ToLower(strings.TrimSpace(level))
	if lvl == "" {
		return protocol.SessionThinkingUpdateResult{}, errors.New("thinking level is required")
	}
	resp, err := s.callRPC(ctx, "set_thinking_level", map[string]any{
		"level": lvl,
	})
	if err != nil {
		return protocol.SessionThinkingUpdateResult{}, err
	}
	if !resp.success {
		if resp.errMsg == "" {
			resp.errMsg = "set_thinking_level rejected by pi"
		}
		return protocol.SessionThinkingUpdateResult{}, errors.New(resp.errMsg)
	}

	actualLevel := lvl
	if stateResp, stateErr := s.callRPC(ctx, "get_state", nil); stateErr == nil && stateResp.success {
		_, _, _, stateLevel, _, _ := s.applyStateData(stateResp.data)
		if stateLevel != "" {
			actualLevel = stateLevel
		}
	} else {
		s.stateMu.Lock()
		s.summary.ThinkingLevel = actualLevel
		s.summary.UpdatedAt = s.provider.now().UnixMilli()
		s.stateMu.Unlock()
		s.emitSummaryUpdate()
	}

	return protocol.SessionThinkingUpdateResult{
		ThinkingLevel: actualLevel,
	}, nil
}

func (s *piRPCSession) RespondUI(ctx context.Context, resp UIResponse) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	s.stateMu.Lock()
	if s.closed {
		s.stateMu.Unlock()
		return ErrSessionClosed
	}
	method, ok := s.pendingUI[resp.RequestID]
	if !ok {
		s.stateMu.Unlock()
		return fmt.Errorf("%w: requestId=%s", ErrUIRequestExpired, resp.RequestID)
	}
	delete(s.pendingUI, resp.RequestID)
	if s.summary.PendingUIRequestID != nil && *s.summary.PendingUIRequestID == resp.RequestID {
		s.summary.PendingUIRequestID = nil
	}
	if len(s.pendingUI) == 0 && s.summary.State == protocol.SessionStateWaitingUI {
		s.summary.State = protocol.SessionStateRunning
	}
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	s.stateMu.Unlock()
	s.provider.notifyActiveCount()

	wire := map[string]any{
		"type": "extension_ui_response",
		"id":   resp.RequestID,
	}
	if resp.Cancelled {
		wire["cancelled"] = true
	} else if method == "confirm" {
		confirmed, ok := resp.Value.(bool)
		if !ok {
			confirmed = false
		}
		wire["confirmed"] = confirmed
	} else {
		wire["value"] = resp.Value
	}

	if err := s.sendCommand(wire); err != nil {
		return err
	}
	s.emitSummaryUpdate()
	return nil
}

// Close 按进程组执行 SIGINT -> 3s 宽限期 -> SIGKILL 优雅回收，杜绝孤儿进程泄漏。
func (s *piRPCSession) Close(ctx context.Context) error {
	var closeErr error
	s.closeOnce.Do(func() {
		s.stateMu.Lock()
		s.closed = true
		s.stateMu.Unlock()

		s.stdinMu.Lock()
		if s.stdin != nil {
			if err := s.stdin.Close(); err != nil && !errors.Is(err, os.ErrClosed) {
				s.provider.logger.Debug("close pi stdin error", "sessionId", s.id, "err", err)
			}
		}
		s.stdinMu.Unlock()

		// 先向整个进程组发送 SIGINT，给予优雅清理窗口。
		if s.pgid > 0 {
			if err := syscall.Kill(-s.pgid, syscall.SIGINT); err != nil && !errors.Is(err, syscall.ESRCH) {
				s.provider.logger.Debug("send SIGINT to pgid failed", "sessionId", s.id, "pgid", s.pgid, "err", err)
			}
		}

		timer := time.NewTimer(s.provider.shutdownGrace)
		defer timer.Stop()

		select {
		case <-s.waitDone:
		case <-timer.C:
			if s.pgid > 0 {
				if err := syscall.Kill(-s.pgid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
					closeErr = fmt.Errorf("sigkill pgid %d: %w", s.pgid, err)
				}
			}
			<-s.waitDone
		case <-ctx.Done():
			if s.pgid > 0 {
				if err := syscall.Kill(-s.pgid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
					closeErr = fmt.Errorf("sigkill pgid %d on ctx cancel: %w", s.pgid, err)
				}
			}
			<-s.waitDone
		}

		s.provider.removeSession(s.id)
	})
	return closeErr
}

func (s *piRPCSession) ensureOpen() error {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	if s.closed {
		return ErrSessionClosed
	}
	return nil
}

func (s *piRPCSession) nextCmdID(prefix string) string {
	return fmt.Sprintf("cmd_%s_%d", prefix, s.cmdCounter.Add(1))
}

func (s *piRPCSession) sendCommand(payload map[string]any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("marshal pi rpc command: %w", err)
	}
	raw = append(raw, '\n')

	s.stdinMu.Lock()
	defer s.stdinMu.Unlock()
	if _, err := s.stdin.Write(raw); err != nil {
		return fmt.Errorf("write pi rpc stdin: %w", err)
	}
	return nil
}

func (s *piRPCSession) drainStderr(r io.Reader) {
	br := bufio.NewReaderSize(r, 8*1024)
	for {
		line, err := br.ReadString('\n')
		trimmed := strings.TrimSpace(line)
		if trimmed != "" {
			if len(trimmed) > 512 {
				trimmed = trimmed[:512] + "..."
			}
			s.provider.logger.Debug("pi rpc stderr", "sessionId", s.id, "line", trimmed)
		}
		if err != nil {
			return
		}
	}
}

func (s *piRPCSession) readStdoutLoop(stdout io.Reader) {
	defer func() {
		if waitErr := s.cmd.Wait(); waitErr != nil {
			s.provider.logger.Debug("pi rpc process exited", "sessionId", s.id, "err", waitErr)
		}
		s.stateMu.Lock()
		s.closed = true
		s.summary.State = protocol.SessionStateClosed
		s.summary.PendingUIRequestID = nil
		s.summary.UpdatedAt = s.provider.now().UnixMilli()
		s.stateMu.Unlock()
		s.emitSummaryUpdate()
		s.provider.removeSession(s.id)
		s.closeEvents()
		close(s.waitDone)
	}()

	reader := NewJSONLReader(stdout, s.provider.maxLineBytes)
	for {
		rec, err := reader.NextRecord()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return
			}
			s.provider.logger.Warn("pi rpc stdout jsonl read error", "sessionId", s.id, "err", err)
			s.emitSessionEvent("agent_error", map[string]any{
				"message": err.Error(),
			})
			return
		}
		s.handleRawRecord(rec)
	}
}

func (s *piRPCSession) handleRawRecord(raw []byte) {
	var msg map[string]any
	if err := json.Unmarshal(raw, &msg); err != nil {
		s.provider.logger.Debug("ignore non-json line from pi rpc stdout", "sessionId", s.id, "bytes", len(raw))
		return
	}
	evType, ok := msg["type"].(string)
	if !ok {
		return
	}
	switch evType {
	case "response":
		s.handleRPCResponse(msg)
	case "extension_ui_request":
		s.handleExtensionUIRequest(msg)
	case "agent_start":
		s.stateMu.Lock()
		s.inAgentRun = true
		s.turnSeq++
		s.curTurnID = fmt.Sprintf("turn_%02d", s.turnSeq)
		s.summary.State = protocol.SessionStateRunning
		s.summary.UpdatedAt = s.provider.now().UnixMilli()
		s.stateMu.Unlock()
		s.provider.notifyActiveCount()
		s.emitSessionEvent("turn_start", map[string]any{})
		s.emitSummaryUpdate()
	case "turn_start":
		s.stateMu.Lock()
		if s.inAgentRun {
			s.stateMu.Unlock()
			return
		}
		s.turnSeq++
		s.curTurnID = fmt.Sprintf("turn_%02d", s.turnSeq)
		s.summary.State = protocol.SessionStateRunning
		s.summary.UpdatedAt = s.provider.now().UnixMilli()
		s.stateMu.Unlock()
		s.provider.notifyActiveCount()
		s.emitSessionEvent("turn_start", map[string]any{})
		s.emitSummaryUpdate()
	case "message_update":
		s.handleMessageUpdate(msg)
	case "text_delta":
		if delta, ok := msg["delta"].(string); ok && delta != "" {
			s.emitSessionEvent("text_delta", map[string]any{"delta": delta})
		}
	case "thinking_delta":
		if delta, ok := msg["delta"].(string); ok && delta != "" {
			s.emitSessionEvent("thinking_delta", map[string]any{"delta": delta})
		}
	case "tool_execution_start", "tool_start":
		s.emitSessionEvent("tool_start", map[string]any{
			"toolCallId": firstString(msg, "toolCallId", "id"),
			"name":       firstString(msg, "toolName", "name"),
			"summary":    firstString(msg, "summary", "toolName", "name"),
		})
	case "tool_execution_update", "tool_output":
		chunk := firstString(msg, "chunk", "delta", "partialResult")
		if len(chunk) > s.provider.maxToolOutputBytes {
			chunk = chunk[:s.provider.maxToolOutputBytes]
		}
		s.emitSessionEvent("tool_output", map[string]any{
			"toolCallId": firstString(msg, "toolCallId", "id"),
			"chunk":      chunk,
		})
	case "tool_execution_end", "tool_end":
		isError, ok := msg["isError"].(bool)
		if !ok {
			isError = false
		}
		okVal := !isError
		if explicitOK, hasOK := msg["ok"].(bool); hasOK {
			okVal = explicitOK
		}
		preview := firstString(msg, "preview", "result")
		if len(preview) > 1024 {
			preview = preview[:1024]
		}
		s.emitSessionEvent("tool_end", map[string]any{
			"toolCallId": firstString(msg, "toolCallId", "id"),
			"ok":         okVal,
			"durationMs": msg["durationMs"],
			"preview":    preview,
		})
	case "turn_end":
		s.stateMu.Lock()
		if s.inAgentRun {
			s.stateMu.Unlock()
			return
		}
		if s.summary.State != protocol.SessionStateClosed {
			s.summary.State = protocol.SessionStateIdle
			s.summary.UpdatedAt = s.provider.now().UnixMilli()
		}
		s.stateMu.Unlock()
		stopReason := firstString(msg, "stopReason")
		if stopReason == "" {
			stopReason = "end_turn"
		}
		s.provider.notifyActiveCount()
		s.emitSessionEvent("turn_end", map[string]any{
			"stopReason": stopReason,
		})
		s.emitSummaryUpdate()
	case "agent_end":
		stopReason := firstString(msg, "stopReason")
		if stopReason == "" {
			stopReason = "end_turn"
		}
		s.stateMu.Lock()
		s.inAgentRun = false
		if s.summary.State != protocol.SessionStateClosed {
			s.summary.State = protocol.SessionStateIdle
			s.summary.UpdatedAt = s.provider.now().UnixMilli()
		}
		s.stateMu.Unlock()
		s.provider.notifyActiveCount()
		s.emitSessionEvent("turn_end", map[string]any{
			"stopReason": stopReason,
		})
		s.emitSummaryUpdate()
	case "agent_error", "error":
		errMsg := firstString(msg, "message", "error")
		s.stateMu.Lock()
		s.inAgentRun = false
		if s.summary.State != protocol.SessionStateClosed {
			s.summary.State = protocol.SessionStateError
			s.summary.UpdatedAt = s.provider.now().UnixMilli()
		}
		s.stateMu.Unlock()
		s.provider.notifyActiveCount()
		s.emitSessionEvent("agent_error", map[string]any{
			"message": errMsg,
		})
		s.emitSummaryUpdate()
	}
}

func (s *piRPCSession) handleRPCResponse(msg map[string]any) {
	cmdName, okCmd := msg["command"].(string)
	if !okCmd {
		cmdName = ""
	}
	success, okSuccess := msg["success"].(bool)
	if !okSuccess {
		success = false
	}
	errText := firstString(msg, "error", "message")
	data, okData := msg["data"].(map[string]any)
	if !okData {
		data = nil
	}

	if id := firstString(msg, "id"); id != "" {
		s.pendingRPCMu.Lock()
		waiter, hasWaiter := s.pendingRPC[id]
		if hasWaiter {
			delete(s.pendingRPC, id)
		}
		s.pendingRPCMu.Unlock()
		if hasWaiter {
			waiter <- rpcCommandResponse{
				command: cmdName,
				success: success,
				errMsg:  errText,
				data:    data,
			}
			return
		}
	}

	if !success {
		if errText != "" {
			s.emitSessionEvent("agent_error", map[string]any{"message": errText})
		}
		return
	}
	if cmdName == "compact" {
		// Async compaction finished; refresh state to update context tokens/usage.
		go func() {
			if err := s.sendCommand(map[string]any{
				"id":   s.nextCmdID("state"),
				"type": "get_state",
			}); err != nil {
				s.provider.logger.Debug("post-compact get_state failed", "sessionId", s.id, "err", err)
			}
		}()
		return
	}
	if cmdName != "get_state" || data == nil {
		return
	}
	s.applyStateData(data)
}

func (s *piRPCSession) handleMessageUpdate(msg map[string]any) {
	ame, ok := msg["assistantMessageEvent"].(map[string]any)
	if !ok {
		return
	}
	subType, ok := ame["type"].(string)
	if !ok {
		return
	}
	delta, ok := ame["delta"].(string)
	if !ok || delta == "" {
		return
	}
	switch subType {
	case "text_delta":
		s.emitSessionEvent("text_delta", map[string]any{"delta": delta})
	case "thinking_delta":
		s.emitSessionEvent("thinking_delta", map[string]any{"delta": delta})
	}
}

// handleExtensionUIRequest 严格按 docs/spike-findings.md §2.1 白名单过滤阻塞交互类弹窗。
func (s *piRPCSession) handleExtensionUIRequest(msg map[string]any) {
	method, ok := msg["method"].(string)
	if !ok {
		return
	}
	var kind string
	switch method {
	case "confirm":
		kind = "confirm"
	case "select":
		kind = "select"
	case "input", "editor":
		kind = "input"
	default:
		// setStatus / setWidget / notify / setTitle 等单向状态事件严禁弹窗或触发 APNs。
		s.provider.logger.Debug("ignoring non-blocking extension_ui_request",
			"sessionId", s.id,
			"method", method,
		)
		return
	}

	reqID := firstString(msg, "id")
	if reqID == "" {
		reqID = fmt.Sprintf("ui_%d", s.cmdCounter.Add(1))
	}
	title := firstString(msg, "title")
	message := firstString(msg, "message", "placeholder")
	timeoutMs := int64(defaultUITimeoutMs)
	if t, ok := msg["timeout"].(float64); ok && t > 0 {
		timeoutMs = int64(t)
	}

	options := parseUIOptions(msg["options"])

	s.stateMu.Lock()
	s.pendingUI[reqID] = method
	reqIDCopy := reqID
	s.summary.State = protocol.SessionStateWaitingUI
	s.summary.PendingUIRequestID = &reqIDCopy
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	s.stateMu.Unlock()
	s.provider.notifyActiveCount()

	uiPayload := &protocol.SessionUIRequestPayload{
		RequestID:    reqID,
		Kind:         kind,
		Title:        title,
		Message:      message,
		Options:      options,
		DefaultValue: msg["prefill"],
		TimeoutMs:    timeoutMs,
	}
	s.tryEmit(NormalizedEvent{
		Kind:      EventKindUIRequest,
		SessionID: s.id,
		TS:        s.provider.now().UnixMilli(),
		UIRequest: uiPayload,
	})
	s.emitSummaryUpdate()
}

func (s *piRPCSession) emitSessionEvent(kind string, data any) {
	raw, err := json.Marshal(data)
	if err != nil {
		return
	}
	s.stateMu.Lock()
	s.seq++
	seq := s.seq
	turnID := s.curTurnID
	s.summary.LatestSeq = seq
	s.summary.UpdatedAt = s.provider.now().UnixMilli()
	s.stateMu.Unlock()

	s.tryEmit(NormalizedEvent{
		Kind:      EventKindSessionEvent,
		SessionID: s.id,
		TS:        s.provider.now().UnixMilli(),
		SessionEvent: &protocol.SessionEventPayload{
			Seq:    seq,
			Kind:   kind,
			TurnID: turnID,
			Data:   raw,
		},
	})
}

func (s *piRPCSession) emitSummaryUpdate() {
	sum := s.Summary()
	sessionFile := s.SessionFile()
	s.tryEmit(NormalizedEvent{
		Kind:        EventKindSessionUpdated,
		SessionID:   s.id,
		TS:          s.provider.now().UnixMilli(),
		Summary:     &sum,
		SessionFile: sessionFile,
	})
}

func (s *piRPCSession) closeEvents() {
	s.emitMu.Lock()
	defer s.emitMu.Unlock()
	if !s.eventsClosed {
		s.eventsClosed = true
		close(s.eventsCh)
	}
}

func (s *piRPCSession) tryEmit(ev NormalizedEvent) {
	s.emitMu.RLock()
	defer s.emitMu.RUnlock()
	if s.eventsClosed {
		return
	}
	select {
	case s.eventsCh <- ev:
	default:
		s.provider.logger.Warn("agent session event buffer full; dropping event",
			"sessionId", s.id,
			"kind", ev.Kind,
		)
	}
}

func buildPiEnv(base []string, mode, sessionID string) []string {
	out := make([]string, 0, len(base)+5)
	for _, kv := range base {
		if strings.HasPrefix(kv, "PLANNOTATOR_BROWSER=") ||
			strings.HasPrefix(kv, "PLANNOTATOR_ORIGIN=") ||
			strings.HasPrefix(kv, "PIPI_BRIDGE_DISABLED=") ||
			strings.HasPrefix(kv, "PIPI_SESSION_MODE=") ||
			strings.HasPrefix(kv, "PIPI_RPC_SESSION_ID=") {
			continue
		}
		out = append(out, kv)
	}
	out = append(out,
		"PLANNOTATOR_BROWSER=none",
		"PLANNOTATOR_ORIGIN=pi",
		"PIPI_BRIDGE_DISABLED=1",
		"PIPI_SESSION_MODE="+mode,
	)
	if trimmedID := strings.TrimSpace(sessionID); trimmedID != "" {
		out = append(out, "PIPI_RPC_SESSION_ID="+trimmedID)
	}
	return out
}

func parseUIOptions(raw any) []protocol.UIOption {
	arr, ok := raw.([]any)
	if !ok || len(arr) == 0 {
		return []protocol.UIOption{}
	}
	out := make([]protocol.UIOption, 0, len(arr))
	for i, item := range arr {
		switch v := item.(type) {
		case string:
			out = append(out, protocol.UIOption{ID: v, Label: v})
		case map[string]any:
			id := firstString(v, "id", "value", "label")
			label := firstString(v, "label", "value", "id")
			if id == "" {
				id = fmt.Sprintf("opt_%d", i)
			}
			if label == "" {
				label = id
			}
			out = append(out, protocol.UIOption{
				ID:          id,
				Label:       label,
				Description: firstString(v, "description"),
			})
		}
	}
	return out
}

func firstString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k].(string); ok && v != "" {
			return v
		}
	}
	return ""
}

func generateSessionID() (string, error) {
	var raw [8]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate sessionId: %w", err)
	}
	return "sess_" + hex.EncodeToString(raw[:]), nil
}
