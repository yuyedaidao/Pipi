// Package plannotator 严格隔离宿主机与本地 Plannotator 服务的全部交互（ADR-04）。
//
// 核心安全与架构不变量：
//   - 仅通过活跃白名单（Watcher 轮询维护）解析 reviewId 对应的本地服务地址；
//   - 强制校验目标 URL 为 http://127.0.0.1:<port>（并在 Dial 层二次限制仅连接 loopback IP），
//     禁用 HTTP 重定向，彻底杜绝 SSRF 与 DNS Rebinding；
//   - 同时支持「会话关联审批（sessionId != nil）」与「独立跨 Agent 审批（sessionId == nil）」，
//     电脑终端原生 pi、Claude Code、OpenCode 触发的本机 Plannotator 均可无缝纳管；
//   - 对齐 docs/spike-findings.md：区分 plan（POST /api/deny）与 annotate（POST /api/feedback）端点，
//     缓存 serverSession / planRevision 并将上游 HTTP 409 映射为 ErrReviewStale（REVIEW_STALE）。
package plannotator

import (
	"errors"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

// Plannotator 适配层标准错误（由 Hub 按 errors.Is 映射为 PROTOCOL.md §7 错误码）。
var (
	ErrReviewNotFound     = errors.New("plannotator: review not found or already closed")
	ErrReviewStale        = errors.New("plannotator: review session or plan revision is stale (HTTP 409)")
	ErrAdapterFailed      = errors.New("plannotator: upstream local adapter call failed")
	ErrSSRFBlocked        = errors.New("plannotator: target url blocked by loopback anti-ssrf policy")
	ErrInvalidReviewInput = errors.New("plannotator: invalid review request input")
)

// SessionEntry 对应 `plannotator sessions --json` 返回的单条原始记录（对齐 docs/spike-findings.md §3.1）。
type SessionEntry struct {
	Index     int    `json:"index"`
	ReviewID  string `json:"reviewId,omitempty"`
	Mode      string `json:"mode"`
	Target    string `json:"target"`
	URL       string `json:"url"`
	Port      int    `json:"port"`
	PID       int    `json:"pid"`
	Project   string `json:"project"`
	Label     string `json:"label"`
	StartedAt string `json:"startedAt"`
}

// BridgeReviewRegistration 描述经本机 PiBridge 上报的 @plannotator/pi-extension 审阅实例。
type BridgeReviewRegistration struct {
	OwnerID   string
	ReviewID  string
	Action    string // "plan-review" | "annotate" | "annotate-last" | "code-review"
	URL       string
	Cwd       string
	Project   string
	Title     string
	SessionID *string // 绑定到具体托管/桥接会话，nil 表示独立审批
	PID       int
	OpenedAt  int64
}

// ActiveReview 表示 Watcher 白名单中一条经过防 SSRF 校验的活跃本地 Plannotator 审阅实例。
type ActiveReview struct {
	ReviewID    string
	Mode        string
	Title       string
	Target      string
	ProjectName string
	BaseURL     string // 规范化后的 http://127.0.0.1:<port>
	Port        int
	PID         int
	SessionID   *string // 为 nil 表示独立（Standalone）跨 Agent 审批
	OpenedAt    int64
	Source      string // "cli" | "bridge"
	OwnerID     string // 仅 bridge 来源携带，用于断连宽限期归属清理
}

// ToOpenedPayload 将活跃审阅转换为 PROTOCOL.md §3.3 D 的 plannotator.opened 负载。
func (r ActiveReview) ToOpenedPayload() protocol.PlannotatorOpenedPayload {
	var sessCopy *string
	if r.SessionID != nil {
		v := *r.SessionID
		sessCopy = &v
	}
	return protocol.PlannotatorOpenedPayload{
		ReviewID:  r.ReviewID,
		Mode:      r.Mode,
		Title:     r.Title,
		Target:    r.Target,
		SessionID: sessCopy,
		OpenedAt:  r.OpenedAt,
	}
}

// WatcherEventKind 标识 Plannotator 实例的生命周期事件类型。
type WatcherEventKind string

const (
	WatcherEventOpened WatcherEventKind = "plannotator.opened"
	WatcherEventClosed WatcherEventKind = "plannotator.closed"
)

// WatcherEvent 表示 Watcher 检测到本机 Plannotator 实例上线或关闭时派发的标准化事件。
type WatcherEvent struct {
	Kind     WatcherEventKind
	Review   ActiveReview
	ClosedAt int64
}
