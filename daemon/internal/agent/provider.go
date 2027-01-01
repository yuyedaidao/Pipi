// Package agent 定义跨引擎 Agent Provider 抽象接口（面向 Pi RPC、Pi Bridge 与未来 ACP）
// 以及工作目录白名单沙箱、严格 \n 16MB JSONL 分帧器和 PiRPCProvider 实现。
package agent

import (
	"context"
	"errors"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

// Provider / 会话执行层标准错误定义（上层按 errors.Is 映射为 PROTOCOL.md §7 标准错误码）。
var (
	ErrCwdNotAllowed    = errors.New("agent: cwd is outside allowed_roots")
	ErrSessionBusy      = errors.New("agent: session is currently running")
	ErrSessionNotFound  = errors.New("agent: session not found")
	ErrUIRequestExpired = errors.New("agent: extension ui request expired or already handled")
	ErrPiStartFailed      = errors.New("agent: failed to start pi rpc process")
	ErrLineTooLong        = errors.New("agent: jsonl record exceeds maximum allowed bytes")
	ErrSessionClosed      = errors.New("agent: session is closed")
	ErrInvalidSessionMode = errors.New("agent: unsupported session mode")
)

// Attachment 表示发送给 Agent 的附件引用（V1 预留，M3 启用图片上下文）。
type Attachment struct {
	ID        string
	MimeType  string
	Filename  string
	LocalPath string
}

// UIResponse 表示移动端回传给 Pi extension_ui_request 的交互响应。
type UIResponse struct {
	RequestID string
	Cancelled bool
	Value     any
}

// SessionSpec 描述启动一个 Agent 会话所需的参数。
type SessionSpec struct {
	SessionID         string
	Cwd               string
	Title             string
	Mode              string
	Scratchpad        bool
	ResumeSessionPath string
	TrustedResumeFile bool
	InitialSeq        uint64
}

// NormalizedEventKind 区分 Provider 向上游 Hub 派发的事件类别。
type NormalizedEventKind string

const (
	EventKindSessionEvent   NormalizedEventKind = "session.event"
	EventKindUIRequest      NormalizedEventKind = "session.ui_request"
	EventKindSessionUpdated NormalizedEventKind = "session.updated"
)

// NormalizedEvent 为各 Provider 统一输出的标准化会话事件。
type NormalizedEvent struct {
	Kind         NormalizedEventKind
	SessionID    string
	TS           int64
	SessionEvent *protocol.SessionEventPayload
	UIRequest    *protocol.SessionUIRequestPayload
	Summary      *protocol.SessionSummary
	SessionFile  string
}

// SessionFileProvider 为可选扩展接口：向 Hub 暴露当前会话对应的本地 Pi JSONL 路径，供重启/关闭后透明续聊。
type SessionFileProvider interface {
	SessionFile() string
}

// SessionTitleUpdater 为可选扩展接口：允许 Hub 在收到 session.rename 后同步更新活跃句柄内部摘要标题，避免后续事件携带旧标题。
type SessionTitleUpdater interface {
	SetTitle(title string)
}

// SessionCapabilitiesProvider 为可选扩展接口：暴露模型/思考档位/斜杠命令目录查询与带结果回执的切换能力。
type SessionCapabilitiesProvider interface {
	GetCapabilities(ctx context.Context) (protocol.SessionCapabilitiesResponse, error)
	SetModelWithResult(ctx context.Context, provider, modelID string) (protocol.SessionModelUpdateResult, error)
	SetThinkingLevelWithResult(ctx context.Context, level string) (protocol.SessionThinkingUpdateResult, error)
}

// Provider 抽象底层编码 Agent 引擎（pi-rpc / pi-bridge / 未来 ACP），对齐 docs/architecture.md §4.2。
type Provider interface {
	Kind() string
	Start(ctx context.Context, spec SessionSpec) (SessionHandle, error)
	ListActive() []protocol.SessionSummary
}

// SessionHandle 封装单个运行中 Agent 会话的控制与事件流接口。
type SessionHandle interface {
	ID() string
	Summary() protocol.SessionSummary
	Prompt(ctx context.Context, text string, attachments []Attachment) error
	Steer(ctx context.Context, text string) error
	FollowUp(ctx context.Context, text string) error
	Abort(ctx context.Context) error
	RespondUI(ctx context.Context, resp UIResponse) error
	SetModel(ctx context.Context, provider, modelID string) error
	SetThinkingLevel(ctx context.Context, level string) error
	Compact(ctx context.Context, customInstructions string) error
	Close(ctx context.Context) error
	Events() <-chan NormalizedEvent
}
