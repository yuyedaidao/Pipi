// Package protocol 定义 Pipi v1 跨端通信协议的数据结构、常量与边界校验。
//
// 本包与 protocol/PROTOCOL.md、protocol/schemas/envelope.schema.json 以及
// protocol/test-vectors/protocol_frames.json 保持 1:1 严格对齐。
package protocol

import (
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
)

// ProtocolVersion 为当前冻结的 Pipi 协议主版本号。
const ProtocolVersion = 1

// OuterKindE2EE 为外层加密帧的固定 kind 值。
const OuterKindE2EE = "e2ee"

// MessageType 定义内层业务信封（InnerEnvelope）的全部合法消息类型。
type MessageType string

const (
	TypeHostHello              MessageType = "host.hello"
	TypeHostStatus             MessageType = "host.status"
	TypeAck                    MessageType = "ack"
	TypeError                  MessageType = "error"
	TypeSessionList            MessageType = "session.list"
	TypeSessionSnapshot        MessageType = "session.snapshot"
	TypeSessionHistory         MessageType = "session.history"
	TypeSessionHistoryPage     MessageType = "session.history_page"
	TypeSessionCreate          MessageType = "session.create"
	TypeSessionAttach          MessageType = "session.attach"
	TypeSessionDetach          MessageType = "session.detach"
	TypeSessionGetEvents       MessageType = "session.get_events"
	TypeSessionEventsPage      MessageType = "session.events_page"
	TypeSessionUpdated         MessageType = "session.updated"
	TypeSessionEvent           MessageType = "session.event"
	TypeSessionPrompt          MessageType = "session.prompt"
	TypeSessionSteer           MessageType = "session.steer"
	TypeSessionFollowUp        MessageType = "session.follow_up"
	TypeSessionAbort           MessageType = "session.abort"
	TypeSessionUIRequest       MessageType = "session.ui_request"
	TypeSessionUIResponse      MessageType = "session.ui_response"
	TypeSessionSetModel        MessageType = "session.set_model"
	TypeSessionSetThinkingLvl  MessageType = "session.set_thinking_level"
	TypeSessionCompact         MessageType = "session.compact"
	TypeSessionGetCapabilities MessageType = "session.get_capabilities"
	TypeSessionSearchFiles     MessageType = "session.search_files"
	TypeSessionOpenDiffReview  MessageType = "session.open_diff_review"
	TypeSessionRename          MessageType = "session.rename"
	TypeSessionClose           MessageType = "session.close"
	TypeFsListDir              MessageType = "fs.list_dir"
	TypePlannotatorOpened      MessageType = "plannotator.opened"
	TypePlannotatorClosed      MessageType = "plannotator.closed"
	TypeReviewFetch            MessageType = "review.fetch"
	TypeReviewDetail           MessageType = "review.detail"
	TypeReviewApprove          MessageType = "review.approve"
	TypeReviewDeny             MessageType = "review.deny"
)

// AllMessageTypes 返回协议 v1 定义的全部合法消息类型集合，供校验与 Schema 对齐测试使用。
func AllMessageTypes() []MessageType {
	return []MessageType{
		TypeHostHello,
		TypeHostStatus,
		TypeAck,
		TypeError,
		TypeSessionList,
		TypeSessionSnapshot,
		TypeSessionHistory,
		TypeSessionHistoryPage,
		TypeSessionCreate,
		TypeSessionAttach,
		TypeSessionDetach,
		TypeSessionGetEvents,
		TypeSessionEventsPage,
		TypeSessionUpdated,
		TypeSessionEvent,
		TypeSessionPrompt,
		TypeSessionSteer,
		TypeSessionFollowUp,
		TypeSessionAbort,
		TypeSessionUIRequest,
		TypeSessionUIResponse,
		TypeSessionSetModel,
		TypeSessionSetThinkingLvl,
		TypeSessionCompact,
		TypeSessionGetCapabilities,
		TypeSessionSearchFiles,
		TypeSessionOpenDiffReview,
		TypeSessionRename,
		TypeSessionClose,
		TypeFsListDir,
		TypePlannotatorOpened,
		TypePlannotatorClosed,
		TypeReviewFetch,
		TypeReviewDetail,
		TypeReviewApprove,
		TypeReviewDeny,
	}
}

var validMessageTypes = func() map[MessageType]struct{} {
	all := AllMessageTypes()
	m := make(map[MessageType]struct{}, len(all))
	for _, mt := range all {
		m[mt] = struct{}{}
	}
	return m
}()

// IsValid 判断消息类型是否属于协议 v1 白名单。
func (t MessageType) IsValid() bool {
	_, ok := validMessageTypes[t]
	return ok
}

// ErrorCode 定义 PROTOCOL.md §7 的全部标准错误码。
type ErrorCode string

const (
	ErrUnauthorized        ErrorCode = "UNAUTHORIZED"
	ErrPairCodeInvalid     ErrorCode = "PAIR_CODE_INVALID"
	ErrE2EEDecryptFailed   ErrorCode = "E2EE_DECRYPT_FAILED"
	ErrReplayDetected      ErrorCode = "REPLAY_DETECTED"
	ErrHostOffline         ErrorCode = "HOST_OFFLINE"
	ErrCwdNotAllowed       ErrorCode = "CWD_NOT_ALLOWED"
	ErrCwdConcurrentActive ErrorCode = "CWD_CONCURRENT_ACTIVE"
	ErrWorktreeFailed      ErrorCode = "WORKTREE_FAILED"
	ErrPlanOnlyDenied      ErrorCode = "PLAN_ONLY_DENIED"
	ErrSessionNotFound     ErrorCode = "SESSION_NOT_FOUND"
	ErrSessionBusy         ErrorCode = "SESSION_BUSY"
	ErrUIRequestExpired    ErrorCode = "UI_REQUEST_EXPIRED"
	ErrPiStartFailed       ErrorCode = "PI_START_FAILED"
	ErrReviewNotFound      ErrorCode = "REVIEW_NOT_FOUND"
	ErrReviewStale         ErrorCode = "REVIEW_STALE"
	ErrReviewAdapterFailed ErrorCode = "REVIEW_ADAPTER_FAILED"
	ErrSnapshotRequired    ErrorCode = "SNAPSHOT_REQUIRED"
)

// 常用枚举常量。
const (
	SessionSourceRPC      = "rpc"
	SessionSourceTerminal = "terminal"

	SessionModeNormal   = "normal"
	SessionModePlanOnly = "plan_only"

	SessionStateIdle          = "idle"
	SessionStateRunning       = "running"
	SessionStateWaitingReview = "waiting_review"
	SessionStateWaitingUI     = "waiting_ui"
	SessionStateError         = "error"
	SessionStateClosed        = "closed"

	ReviewModePlan     = "plan"
	ReviewModeAnnotate = "annotate"
	ReviewModeReview   = "review"
	ReviewModeUnknown  = "unknown"

	DiffTargetWorkingTree = "working_tree"
	DiffTargetStaged      = "staged"
	DiffTargetUnstaged    = "unstaged"

	DiffStatusModified  = "modified"
	DiffStatusAdded     = "added"
	DiffStatusDeleted   = "deleted"
	DiffStatusRenamed   = "renamed"
	DiffStatusUntracked = "untracked"

	DiffLineContext = "context"
	DiffLineAdd     = "add"
	DiffLineDel     = "del"

	APNsCategoryPlanReview = "PIPI_PLAN_REVIEW"
	APNsCategoryUIConfirm  = "PIPI_UI_CONFIRM"
	APNsCategoryTaskDone   = "PIPI_TASK_DONE"
)

var (
	base64URLPattern   = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	pubKeyB64Pattern   = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
	pairCodeHexPattern = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
)

// OuterE2EEEnvelope 表示经由中继或直连通道传输的外层 E2EE 加密信封（PROTOCOL.md §2.3）。
type OuterE2EEEnvelope struct {
	V          int    `json:"v"`
	Kind       string `json:"kind"`
	From       string `json:"from"`
	To         string `json:"to"`
	Epoch      uint32 `json:"epoch"`
	Counter    uint64 `json:"counter"`
	Ciphertext string `json:"ciphertext"`
}

// Validate 校验外层 E2EE 信封的协议版本、路由字段、Nonce 边界与密文编码。
func (e OuterE2EEEnvelope) Validate() error {
	if e.V != ProtocolVersion {
		return fmt.Errorf("invalid outer envelope version: %d", e.V)
	}
	if e.Kind != OuterKindE2EE {
		return fmt.Errorf("invalid outer envelope kind: %q", e.Kind)
	}
	if e.From == "" || e.To == "" {
		return errors.New("outer envelope from/to must be non-empty")
	}
	if e.Epoch == 0 {
		return errors.New("outer envelope epoch must be >= 1")
	}
	if e.Counter == 0 {
		return errors.New("outer envelope counter must be >= 1")
	}
	if !base64URLPattern.MatchString(e.Ciphertext) {
		return errors.New("outer envelope ciphertext must be unpadded base64url")
	}
	return nil
}

// BuildAAD 按 PROTOCOL.md §2.3 生成用于 AES-256-GCM 的附加认证数据（AAD）。
func (e OuterE2EEEnvelope) BuildAAD() []byte {
	return []byte("pipi:v1:" + e.Kind + ":" + e.From + ":" + e.To)
}

// QRPairingPayload 表示 `pipid pair` 在终端打印的配对二维码 JSON 载荷（PROTOCOL.md §2.1）。
type QRPairingPayload struct {
	V          int     `json:"v"`
	HostID     string  `json:"hostId"`
	HostName   string  `json:"hostName"`
	OS         string  `json:"os"`
	RelayURL   *string `json:"relayUrl"`
	DirectURL  *string `json:"directUrl"`
	HostPubKey string  `json:"hostPubKey"`
	PairCode   string  `json:"pairCode"`
	ExpiresAt  int64   `json:"expiresAt"`
}

// Validate 校验配对二维码载荷格式。
func (q QRPairingPayload) Validate() error {
	if q.V != ProtocolVersion {
		return fmt.Errorf("invalid qr pairing version: %d", q.V)
	}
	if q.HostID == "" || q.HostName == "" {
		return errors.New("qr pairing hostId/hostName must be non-empty")
	}
	if q.OS != "darwin" && q.OS != "linux" {
		return fmt.Errorf("unsupported host os: %q", q.OS)
	}
	if !pubKeyB64Pattern.MatchString(q.HostPubKey) {
		return errors.New("qr pairing hostPubKey must be 43-char base64url")
	}
	if !pairCodeHexPattern.MatchString(q.PairCode) {
		return errors.New("qr pairing pairCode must be 64-char hex")
	}
	if q.ExpiresAt < 0 {
		return errors.New("qr pairing expiresAt must be non-negative")
	}
	return nil
}

// PairClaimRequest 表示 iOS 扫码后向 `POST /v1/pair/claim` 提交的配对认证请求（PROTOCOL.md §2.2）。
type PairClaimRequest struct {
	HostID       string `json:"hostId"`
	PairCodeHash string `json:"pairCodeHash"`
	DeviceID     string `json:"deviceId"`
	DeviceName   string `json:"deviceName"`
	BundleID     string `json:"bundleId"`
	DevicePubKey string `json:"devicePubKey"`
	Proof        string `json:"proof"`
}

// InnerEnvelope 表示 E2EE 解密后的内层统一业务信封（PROTOCOL.md §3.1）。
type InnerEnvelope struct {
	V         int             `json:"v"`
	ID        string          `json:"id"`
	Type      MessageType     `json:"type"`
	SessionID *string         `json:"sessionId,omitempty"`
	TS        int64           `json:"ts"`
	Payload   json.RawMessage `json:"payload"`
}

// NewInnerEnvelope 使用指定负载构造一条已编码的内层业务信封。
func NewInnerEnvelope(id string, msgType MessageType, sessionID *string, ts int64, payload any) (InnerEnvelope, error) {
	if payload == nil {
		payload = map[string]any{}
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return InnerEnvelope{}, fmt.Errorf("marshal inner payload: %w", err)
	}
	env := InnerEnvelope{
		V:         ProtocolVersion,
		ID:        id,
		Type:      msgType,
		SessionID: sessionID,
		TS:        ts,
		Payload:   raw,
	}
	if err := env.Validate(); err != nil {
		return InnerEnvelope{}, err
	}
	return env, nil
}

// Validate 校验内层业务信封的基本合法性。
func (e InnerEnvelope) Validate() error {
	if e.V != ProtocolVersion {
		return fmt.Errorf("invalid inner envelope version: %d", e.V)
	}
	if e.ID == "" {
		return errors.New("inner envelope id must be non-empty")
	}
	if !e.Type.IsValid() {
		return fmt.Errorf("unknown inner envelope type: %q", e.Type)
	}
	if e.TS < 0 {
		return errors.New("inner envelope ts must be non-negative")
	}
	if len(e.Payload) == 0 {
		return errors.New("inner envelope payload must be present")
	}
	return nil
}

// DecodePayload 将内层信封的 Payload 反序列化到目标结构体指针。
func (e InnerEnvelope) DecodePayload(dst any) error {
	if err := json.Unmarshal(e.Payload, dst); err != nil {
		return fmt.Errorf("decode payload for %q: %w", e.Type, err)
	}
	return nil
}

// --- 全局与响应 Payload ---

type HostHelloPayload struct {
	DeviceID   string `json:"deviceId"`
	AppVersion string `json:"appVersion"`
	Platform   string `json:"platform"`
}

type HostStatusPayload struct {
	HostID               string   `json:"hostId"`
	HostName             string   `json:"hostName"`
	AllowedRoots         []string `json:"allowedRoots"`
	Providers            []string `json:"providers"`
	PlannotatorAvailable bool     `json:"plannotatorAvailable"`
	SleepPrevented       bool     `json:"sleepPrevented"`
}

type AckPayload struct {
	ReplyTo string          `json:"replyTo"`
	Data    json.RawMessage `json:"data,omitempty"`
}

type ErrorPayload struct {
	ReplyTo string         `json:"replyTo,omitempty"`
	Code    ErrorCode      `json:"code"`
	Message string         `json:"message"`
	Details map[string]any `json:"details,omitempty"`
}

// --- 会话控制与事件 Payload ---

type WorktreeSpec struct {
	Enabled bool    `json:"enabled"`
	Branch  *string `json:"branch"`
}

type SessionCreatePayload struct {
	Cwd               string        `json:"cwd"`
	Title             string        `json:"title,omitempty"`
	Mode              string        `json:"mode,omitempty"`
	Scratchpad        bool          `json:"scratchpad,omitempty"`
	Worktree          *WorktreeSpec `json:"worktree,omitempty"`
	ResumeSessionPath *string       `json:"resumeSessionPath"`
	ForceConcurrent   bool          `json:"forceConcurrent"`
}

type SessionAttachPayload struct {
	LastSeq uint64 `json:"lastSeq"`
}

type SessionHistoryPayload struct {
	Cwd    string  `json:"cwd,omitempty"`
	Limit  int     `json:"limit"`
	Cursor *string `json:"cursor"`
}

type SessionGetEventsPayload struct {
	BeforeSeq uint64 `json:"beforeSeq"`
	Limit     int    `json:"limit"`
}

type AttachmentRef struct {
	ID       string `json:"id"`
	MimeType string `json:"mimeType"`
	Filename string `json:"filename"`
}

type SessionPromptPayload struct {
	Text        string          `json:"text"`
	Attachments []AttachmentRef `json:"attachments"`
}

type SessionSteerPayload struct {
	Text string `json:"text"`
}

type SessionFollowUpPayload struct {
	Text string `json:"text"`
}

type SessionSetModelPayload struct {
	Provider string `json:"provider"`
	ModelID  string `json:"modelId"`
}

type SessionSetThinkingLevelPayload struct {
	Level string `json:"level"`
}

type SessionCompactPayload struct {
	CustomInstructions *string `json:"customInstructions"`
}

type SessionSearchFilesPayload struct {
	Query string `json:"query"`
	Limit int    `json:"limit"`
}

type WorkspaceFileEntry struct {
	Path  string `json:"path"`
	IsDir bool   `json:"isDir"`
}

type SessionSearchFilesResponse struct {
	Query     string               `json:"query"`
	Truncated bool                 `json:"truncated"`
	Files     []WorkspaceFileEntry `json:"files"`
}

type ModelDescriptor struct {
	Provider                string   `json:"provider"`
	ID                      string   `json:"id"`
	Name                    string   `json:"name"`
	Reasoning               bool     `json:"reasoning"`
	ContextWindow           int      `json:"contextWindow"`
	AvailableThinkingLevels []string `json:"availableThinkingLevels,omitempty"`
}

type SlashCommandDescriptor struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`
}

type SessionCapabilitiesResponse struct {
	CurrentProvider         string                   `json:"currentProvider"`
	CurrentModelID          string                   `json:"currentModelId"`
	CurrentModelName        string                   `json:"currentModelName"`
	ThinkingLevel           string                   `json:"thinkingLevel"`
	AvailableThinkingLevels []string                 `json:"availableThinkingLevels"`
	Models                  []ModelDescriptor        `json:"models"`
	Commands                []SlashCommandDescriptor `json:"commands"`
}

type SessionModelUpdateResult struct {
	CurrentProvider         string   `json:"currentProvider"`
	CurrentModelID          string   `json:"currentModelId"`
	CurrentModelName        string   `json:"currentModelName"`
	ThinkingLevel           string   `json:"thinkingLevel"`
	AvailableThinkingLevels []string `json:"availableThinkingLevels"`
}

type SessionThinkingUpdateResult struct {
	ThinkingLevel string `json:"thinkingLevel"`
}

type SessionOpenDiffReviewPayload struct {
	Target string `json:"target"`
}

type SessionRenamePayload struct {
	Title string `json:"title"`
}

type SessionClosePayload struct {
	CleanupWorktree bool `json:"cleanupWorktree"`
}

type FsListDirPayload struct {
	Path string `json:"path"`
}

type DirEntry struct {
	Name      string `json:"name"`
	Path      string `json:"path"`
	IsGitRepo bool   `json:"isGitRepo"`
}

type FsListDirResponse struct {
	Path       string     `json:"path"`
	ParentPath *string    `json:"parentPath,omitempty"`
	CanGoUp    bool       `json:"canGoUp"`
	Truncated  bool       `json:"truncated"`
	Entries    []DirEntry `json:"entries"`
}

type UIOption struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
}

type SessionUIRequestPayload struct {
	RequestID    string     `json:"requestId"`
	Kind         string     `json:"kind"`
	Title        string     `json:"title"`
	Message      string     `json:"message"`
	Options      []UIOption `json:"options"`
	DefaultValue any        `json:"defaultValue"`
	TimeoutMs    int64      `json:"timeoutMs"`
}

type SessionUIResponsePayload struct {
	RequestID string `json:"requestId"`
	Cancelled bool   `json:"cancelled"`
	Value     any    `json:"value"`
}

type UsageSummary struct {
	ContextTokens int     `json:"contextTokens"`
	ContextWindow int     `json:"contextWindow"`
	Percent       float64 `json:"percent"`
}

type GitStatusSummary struct {
	IsGitRepo      bool   `json:"isGitRepo"`
	Branch         string `json:"branch,omitempty"`
	ChangedFiles   int    `json:"changedFiles"`
	StagedFiles    int    `json:"stagedFiles"`
	UnstagedFiles  int    `json:"unstagedFiles"`
	UntrackedFiles int    `json:"untrackedFiles"`
	Additions      int    `json:"additions"`
	Deletions      int    `json:"deletions"`
	UpdatedAt      int64  `json:"updatedAt"`
}

type DiffLine struct {
	Kind    string `json:"kind"`
	OldLine *int   `json:"oldLine,omitempty"`
	NewLine *int   `json:"newLine,omitempty"`
	Content string `json:"content"`
}

type DiffHunk struct {
	Header   string     `json:"header"`
	OldStart int        `json:"oldStart"`
	OldCount int        `json:"oldCount"`
	NewStart int        `json:"newStart"`
	NewCount int        `json:"newCount"`
	Lines    []DiffLine `json:"lines"`
}

type DiffFile struct {
	Path      string     `json:"path"`
	OldPath   string     `json:"oldPath,omitempty"`
	Status    string     `json:"status"`
	Additions int        `json:"additions"`
	Deletions int        `json:"deletions"`
	IsBinary  bool       `json:"isBinary"`
	Truncated bool       `json:"truncated"`
	Hunks     []DiffHunk `json:"hunks"`
}

type DiffReviewSnapshot struct {
	Target    string           `json:"target"`
	Summary   GitStatusSummary `json:"summary"`
	Truncated bool             `json:"truncated"`
	Files     []DiffFile       `json:"files"`
}

type SessionSummary struct {
	SessionID          string            `json:"sessionId"`
	Provider           string            `json:"provider"`
	Source             string            `json:"source"`
	Mode               string            `json:"mode"`
	Cwd                string            `json:"cwd"`
	WorktreePath       *string           `json:"worktreePath"`
	ProjectName        string            `json:"projectName"`
	Title              string            `json:"title"`
	State              string            `json:"state"`
	Model              string            `json:"model,omitempty"`
	ModelProvider      string            `json:"modelProvider,omitempty"`
	ThinkingLevel      string            `json:"thinkingLevel,omitempty"`
	Usage              *UsageSummary     `json:"usage,omitempty"`
	LatestSeq          uint64            `json:"latestSeq"`
	PendingReviewID    *string           `json:"pendingReviewId"`
	PendingUIRequestID *string           `json:"pendingUIRequestId"`
	GitStatus          *GitStatusSummary `json:"gitStatus,omitempty"`
	IsScratchpad       bool              `json:"isScratchpad,omitempty"`
	Resumable          bool              `json:"resumable,omitempty"`
	UpdatedAt          int64             `json:"updatedAt"`
}

type SessionSnapshotPayload struct {
	Sessions []SessionSummary           `json:"sessions"`
	Reviews  []PlannotatorOpenedPayload `json:"reviews"`
}

type SessionEventPayload struct {
	Seq    uint64          `json:"seq"`
	Kind   string          `json:"kind"`
	TurnID string          `json:"turnId,omitempty"`
	TS     int64           `json:"ts,omitempty"`
	Data   json.RawMessage `json:"data"`
}

// SessionEventsPagePayload 表示 session.get_events 的历史分页响应（按 seq 升序返回）。
type SessionEventsPagePayload struct {
	ReplyTo     string                `json:"replyTo,omitempty"`
	Events      []SessionEventPayload `json:"events"`
	HasMore     bool                  `json:"hasMore"`
	EarliestSeq uint64                `json:"earliestSeq"`
}

// --- 纯原生 Plannotator 审阅与批注 Payload（PROTOCOL.md §3.3 D & §4） ---

type PlannotatorOpenedPayload struct {
	ReviewID  string  `json:"reviewId"`
	Mode      string  `json:"mode"`
	Title     string  `json:"title"`
	Target    string  `json:"target"`
	SessionID *string `json:"sessionId"`
	OpenedAt  int64   `json:"openedAt"`
}

type PlannotatorClosedPayload struct {
	ReviewID  string  `json:"reviewId"`
	SessionID *string `json:"sessionId"`
	ClosedAt  int64   `json:"closedAt"`
}

type ReviewAnnotation struct {
	ID      string `json:"id"`
	Quote   string `json:"quote"`
	Comment string `json:"comment"`
}

type ReviewComment struct {
	BlockID string `json:"blockId"`
	Quote   string `json:"quote"`
	Comment string `json:"comment"`
}

type ReviewAnswer struct {
	Question string   `json:"question"`
	Selected []string `json:"selected"`
	Note     string   `json:"note"`
}

type ReviewFetchPayload struct {
	ReviewID string `json:"reviewId"`
}

type ReviewDetailPayload struct {
	ReplyTo             string             `json:"replyTo"`
	ReviewID            string             `json:"reviewId"`
	Mode                string             `json:"mode"`
	Title               string             `json:"title"`
	Target              string             `json:"target"`
	Markdown            string             `json:"markdown"`
	CanApprove          bool               `json:"canApprove"`
	ExistingAnnotations []ReviewAnnotation `json:"existingAnnotations"`
}

type ReviewApprovePayload struct {
	ReviewID string  `json:"reviewId"`
	Note     *string `json:"note"`
}

type ReviewDenyPayload struct {
	ReviewID string          `json:"reviewId"`
	Summary  string          `json:"summary"`
	Comments []ReviewComment `json:"comments"`
	Answers  []ReviewAnswer  `json:"answers"`
}

// --- 集中 APNs 推送 Payload（PROTOCOL.md §6） ---

type PushRegisterRequest struct {
	DeviceID    string `json:"deviceId"`
	DeviceToken string `json:"deviceToken"`
	BundleID    string `json:"bundleId"`
	APNsEnv     string `json:"apnsEnv"`
}

type PushNotifyRequest struct {
	HostID          string   `json:"hostId"`
	TargetDeviceIDs []string `json:"targetDeviceIds"`
	Event           string   `json:"event"`
	HostName        string   `json:"hostName"`
	ProjectName     string   `json:"projectName"`
	SessionID       *string  `json:"sessionId"`
	ReviewID        *string  `json:"reviewId"`
	RequestID       *string  `json:"requestId"`
}

type APNsAlert struct {
	Title    string `json:"title"`
	Subtitle string `json:"subtitle"`
	Body     string `json:"body"`
}

type APNsAPS struct {
	Alert             APNsAlert `json:"alert"`
	Category          string    `json:"category"`
	Sound             string    `json:"sound"`
	InterruptionLevel string    `json:"interruption-level"`
	ThreadID          string    `json:"thread-id"`
}

type APNsPipiData struct {
	V         int     `json:"v"`
	Event     string  `json:"event"`
	HostID    string  `json:"hostId"`
	SessionID *string `json:"sessionId"`
	ReviewID  *string `json:"reviewId"`
	DeepLink  string  `json:"deepLink"`
}

type APNsPayload struct {
	APS  APNsAPS      `json:"aps"`
	Pipi APNsPipiData `json:"pipi"`
}
