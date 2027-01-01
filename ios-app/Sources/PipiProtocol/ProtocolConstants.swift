import Foundation

/// Pipi v1 协议级全局常量。
public enum PipiProtocolConstants {
    /// 当前冻结的协议主版本号。
    public static let protocolVersion = 1
    /// 外层 E2EE 加密帧固定 `kind` 值。
    public static let outerKindE2EE = "e2ee"
    /// 中继明文控制帧固定 `kind` 值。
    public static let outerKindControl = "control"
    /// Default wire message cap in bytes, matching pipid and the relay (PROTOCOL.md §1).
    public static let defaultWebSocketFrameBytes = 4 * 1024 * 1024
    /// iOS App 统一 Bundle ID（对齐 APNs 与 DeepLink）。
    public static let bundleID = "com.wyq.pipi"
    /// 32 字节 X25519 公钥经无 padding Base64URL 编码后的固定字符数。
    public static let pubKeyBase64URLLength = 43
    /// 256-bit 一次性配对随机码的十六进制字符长度。
    public static let pairCodeHexLength = 64
}

/// 内层业务信封（`InnerEnvelope`）的全部 36 个合法消息类型（严格对齐 `envelope.schema.json`）。
public enum InnerMessageType: String, Sendable, Codable, CaseIterable, Hashable {
    case hostHello = "host.hello"
    case hostStatus = "host.status"
    case ack
    case error
    case sessionList = "session.list"
    case sessionSnapshot = "session.snapshot"
    case sessionHistory = "session.history"
    case sessionHistoryPage = "session.history_page"
    case sessionCreate = "session.create"
    case sessionAttach = "session.attach"
    case sessionDetach = "session.detach"
    case sessionGetEvents = "session.get_events"
    case sessionEventsPage = "session.events_page"
    case sessionUpdated = "session.updated"
    case sessionEvent = "session.event"
    case sessionPrompt = "session.prompt"
    case sessionSteer = "session.steer"
    case sessionFollowUp = "session.follow_up"
    case sessionAbort = "session.abort"
    case sessionUIRequest = "session.ui_request"
    case sessionUIResponse = "session.ui_response"
    case sessionSetModel = "session.set_model"
    case sessionSetThinkingLevel = "session.set_thinking_level"
    case sessionCompact = "session.compact"
    case sessionGetCapabilities = "session.get_capabilities"
    case sessionSearchFiles = "session.search_files"
    case sessionOpenDiffReview = "session.open_diff_review"
    case sessionRename = "session.rename"
    case sessionClose = "session.close"
    case fsListDir = "fs.list_dir"
    case plannotatorOpened = "plannotator.opened"
    case plannotatorClosed = "plannotator.closed"
    case reviewFetch = "review.fetch"
    case reviewDetail = "review.detail"
    case reviewApprove = "review.approve"
    case reviewDeny = "review.deny"
}

/// 协议规范 `PROTOCOL.md §7` 定义的全部 17 个标准错误码。
public enum PipiErrorCode: String, Sendable, Codable, CaseIterable, Hashable {
    case unauthorized = "UNAUTHORIZED"
    case pairCodeInvalid = "PAIR_CODE_INVALID"
    case e2eeDecryptFailed = "E2EE_DECRYPT_FAILED"
    case replayDetected = "REPLAY_DETECTED"
    case hostOffline = "HOST_OFFLINE"
    case cwdNotAllowed = "CWD_NOT_ALLOWED"
    case cwdConcurrentActive = "CWD_CONCURRENT_ACTIVE"
    case worktreeFailed = "WORKTREE_FAILED"
    case planOnlyDenied = "PLAN_ONLY_DENIED"
    case sessionNotFound = "SESSION_NOT_FOUND"
    case sessionBusy = "SESSION_BUSY"
    case uiRequestExpired = "UI_REQUEST_EXPIRED"
    case piStartFailed = "PI_START_FAILED"
    case reviewNotFound = "REVIEW_NOT_FOUND"
    case reviewStale = "REVIEW_STALE"
    case reviewAdapterFailed = "REVIEW_ADAPTER_FAILED"
    case snapshotRequired = "SNAPSHOT_REQUIRED"

    /// 面向 UI 展示的中文错误摘要与恢复建议。
    public var localizedRecoveryHint: String {
        switch self {
        case .unauthorized:
            return "设备凭证已失效或被吊销，请重新扫码配对。"
        case .pairCodeInvalid:
            return "配对码已过期或无效，请在电脑端重新运行 pipid pair。"
        case .e2eeDecryptFailed:
            return "端到端加密校验失败，请检查配对状态或重新配对。"
        case .replayDetected:
            return "消息验证异常，正在重新连接。"
        case .hostOffline:
            return "主机离线，请检查电脑连接后重试。"
        case .cwdNotAllowed:
            return "无权访问该目录，请选择其他项目目录。"
        case .cwdConcurrentActive:
            return "该目录已有运行中的会话，请确认是否继续或切换目录。"
        case .worktreeFailed:
            return "创建 Git Worktree 失败，请检查工作区状态。"
        case .planOnlyDenied:
            return "当前只生成计划，请先审阅计划或切换模式。"
        case .sessionNotFound:
            return "该会话不存在或已关闭，请刷新会话列表。"
        case .sessionBusy:
            return "任务正在执行，请排队发送或插话。"
        case .uiRequestExpired:
            return "该交互请求已超时或已在其他端处理。"
        case .piStartFailed:
            return "宿主机启动 pi 进程失败，请在电脑端运行 pipid doctor 排查。"
        case .reviewNotFound:
            return "该审阅已结束或不存在。"
        case .reviewStale:
            return "计划内容已更新，正在自动重新拉取最新版本。"
        case .reviewAdapterFailed:
            return "无法读取计划，请检查电脑上的审阅服务。"
        case .snapshotRequired:
            return "正在同步最新会话。"
        }
    }
}

/// 宿主机操作系统类型。
public enum HostOS: String, Sendable, Codable, Hashable {
    case darwin
    case linux
}

/// 会话来源枚举。
public enum SessionSource: String, Sendable, Codable, Hashable {
    case rpc
    case terminal
}

/// 会话安全模式枚举。
public enum SessionMode: String, Sendable, Codable, Hashable {
    case normal
    case planOnly = "plan_only"
}

/// 会话生命周期状态枚举。
public enum SessionState: String, Sendable, Codable, Hashable {
    case idle
    case running
    case waitingReview = "waiting_review"
    case waitingUI = "waiting_ui"
    case error
    case closed
}

/// Plannotator 审阅模式枚举。
public enum ReviewMode: String, Sendable, Codable, Hashable {
    case plan
    case annotate
    case review
    case unknown
}

/// APNs 通知类别枚举。
public enum APNsCategory: String, Sendable, Codable, Hashable {
    case planReview = "PIPI_PLAN_REVIEW"
    case uiConfirm = "PIPI_UI_CONFIRM"
    case taskDone = "PIPI_TASK_DONE"
}

/// 协议校验与编解码错误类型。
public enum PipiProtocolError: Error, Sendable, Equatable, LocalizedError {
    case invalidVersion(Int)
    case invalidKind(String)
    case emptyField(String)
    case invalidEpoch(UInt32)
    case invalidCounter(UInt64)
    case invalidBase64URL(String)
    case invalidPublicKeyFormat
    case invalidPairCodeFormat
    case invalidTimestamp(Int64)
    case unsupportedHostOS(String)
    case invalidDeepLink(String)
    case payloadNotObject
    case protocolError(code: PipiErrorCode, message: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidVersion(version):
            return "不支持的协议版本: \(version)"
        case let .invalidKind(kind):
            return "不支持的外层信封类型: \(kind)"
        case let .emptyField(field):
            return "协议必填字段为空: \(field)"
        case let .invalidEpoch(epoch):
            return "无效的 epoch 值: \(epoch)（必须 >= 1）"
        case let .invalidCounter(counter):
            return "无效的 counter 值: \(counter)（必须 >= 1）"
        case let .invalidBase64URL(field):
            return "字段 \(field) 不是合法的无 padding Base64URL 编码"
        case .invalidPublicKeyFormat:
            return "X25519 公钥必须为 43 字符无 padding Base64URL 字符串"
        case .invalidPairCodeFormat:
            return "配对码 pairCode 必须为 64 位十六进制字符串"
        case let .invalidTimestamp(timestampMs):
            return "无效的时间戳: \(timestampMs)"
        case let .unsupportedHostOS(hostOS):
            return "不支持的宿主机系统类型: \(hostOS)"
        case let .invalidDeepLink(detail):
            return "无法解析 Pipi 链接或二维码: \(detail)"
        case .payloadNotObject:
            return "内层信封 payload 必须为 JSON 对象"
        case let .protocolError(code, message):
            return "[\(code.rawValue)] \(message)"
        }
    }
}
