import Foundation
import PipiProtocol

/// `SessionStreamReducer` 处理单条更新后的状态机结果。
public enum StreamReductionOutcome: Sendable, Equatable {
    case applied(lastSeq: UInt64)
    case duplicate(seq: UInt64)
    case gapDetected(expectedSeq: UInt64, receivedSeq: UInt64)
}

/// 纯函数会话流状态机（零 UI 依赖，100% 确定性可单测）。
///
/// 核心不变量：
/// - 严格按 `(hostId, sessionId)` 维护单调 `lastAppliedSeq`；
/// - 丢弃重复序号（`seq <= lastAppliedSeq`）；
/// - 检测到序号缺口（`lastAppliedSeq > 0 && seq > lastAppliedSeq + 1`）时绝不跳过或推进游标，
///   由上层协调器触发 `session.attach(lastSeq: lastAppliedSeq)` 补帧；
/// - 收到 `SNAPSHOT_REQUIRED` 时对齐 `earliestSeq - 1` 并记录用户可读提示。
public enum SessionStreamReducer {
    private static let maxToolOutputCharacters = 65_536

    /// 应用一条 33ms 合并后的文本/思考增量批次。
    @discardableResult
    public static func applyDeltaBatch(
        _ batch: CoalescedDeltaBatch,
        to state: inout SessionStreamState
    ) -> StreamReductionOutcome {
        if let shortCircuit = validateSequence(
            firstSeq: batch.firstSeq,
            lastSeq: batch.lastSeq,
            state: &state
        ) {
            return shortCircuit
        }

        let index = ensureStreamingAssistantIndex(
            in: &state,
            seq: batch.firstSeq,
            turnId: batch.turnId,
            timestampMs: batch.timestampMs
        )
        if !batch.thinkingDelta.isEmpty {
            state.messages[index].thinking.append(batch.thinkingDelta)
        }
        if !batch.textDelta.isEmpty {
            state.messages[index].appendText(batch.textDelta)
        }
        state.messages[index].timestampMs = batch.timestampMs
        if state.earliestLoadedSeq == 0 {
            state.earliestLoadedSeq = batch.firstSeq
            if batch.firstSeq > 1 {
                state.hasMoreHistory = true
            }
        }
        state.lastAppliedSeq = batch.lastSeq
        state.hasSeqGap = false
        return .applied(lastSeq: state.lastAppliedSeq)
    }

    /// 应用一条标准化 `session.event`。
    @discardableResult
    public static func applyEvent(
        _ payload: SessionEventPayload,
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) -> StreamReductionOutcome {
        if let shortCircuit = validateSequence(
            firstSeq: payload.seq,
            lastSeq: payload.seq,
            state: &state
        ) {
            return shortCircuit
        }

        let dict = payload.data.objectValue ?? [:]
        reduceEventKind(payload: payload, dict: dict, timestampMs: timestampMs, to: &state)
        if state.earliestLoadedSeq == 0 {
            state.earliestLoadedSeq = payload.seq
            if payload.seq > 1 {
                state.hasMoreHistory = true
            }
        }
        state.lastAppliedSeq = payload.seq
        state.hasSeqGap = false
        return .applied(lastSeq: state.lastAppliedSeq)
    }

    static func reduceEventKind(
        payload: SessionEventPayload,
        dict: [String: JSONValue],
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        switch payload.kind {
        case "user_message":
            applyUserMessage(dict: dict, payload: payload, timestampMs: timestampMs, to: &state)
        case "turn_start":
            state.turnBoundary = payload.seq
            _ = ensureStreamingAssistantIndex(in: &state, seq: payload.seq, turnId: payload.turnId, timestampMs: timestampMs)
        case "thinking_delta":
            applyDelta(dict["delta"]?.stringValue, isThinking: true, payload: payload, timestampMs: timestampMs, to: &state)
        case "text_delta":
            applyDelta(dict["delta"]?.stringValue, isThinking: false, payload: payload, timestampMs: timestampMs, to: &state)
        case "tool_start":
            applyToolStart(dict: dict, payload: payload, timestampMs: timestampMs, to: &state)
        case "tool_output":
            applyToolOutput(dict: dict, to: &state)
        case "tool_end":
            applyToolEnd(dict: dict, to: &state)
        case "turn_end":
            state.turnBoundary = payload.seq
            finalizeStreamingAssistant(in: &state)
        case "agent_error":
            state.turnBoundary = payload.seq
            applyAgentError(dict: dict, payload: payload, timestampMs: timestampMs, to: &state)
        default:
            break
        }
    }

    private static func applyUserMessage(
        dict: [String: JSONValue],
        payload: SessionEventPayload,
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        finalizeStreamingAssistant(in: &state)
        let text = dict["text"]?.stringValue ?? ""
        let deliveryRaw = dict["delivery"]?.stringValue ?? ChatDeliveryMode.prompt.rawValue
        let delivery = ChatDeliveryMode(rawValue: deliveryRaw) ?? .prompt
        state.messages.append(
            ChatMessageItem(
                id: "user_seq_\(payload.seq)",
                role: .user(delivery: delivery),
                turnId: payload.turnId,
                text: text,
                timestampMs: timestampMs,
                isStreaming: false
            )
        )
    }

    private static func applyDelta(
        _ delta: String?,
        isThinking: Bool,
        payload: SessionEventPayload,
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        guard let delta, !delta.isEmpty else { return }
        let idx = ensureStreamingAssistantIndex(
            in: &state,
            seq: payload.seq,
            turnId: payload.turnId,
            timestampMs: timestampMs
        )
        if isThinking {
            state.messages[idx].thinking.append(delta)
        } else {
            state.messages[idx].appendText(delta)
        }
        state.messages[idx].timestampMs = timestampMs
    }

    private static func applyAgentError(
        dict: [String: JSONValue],
        payload: SessionEventPayload,
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        finalizeStreamingAssistant(in: &state)
        let errorMessage = dict["message"]?.stringValue ?? "执行过程发生未知错误"
        state.messages.append(
            ChatMessageItem(
                id: "err_seq_\(payload.seq)",
                role: .systemError,
                turnId: payload.turnId,
                text: errorMessage,
                timestampMs: timestampMs,
                isStreaming: false
            )
        )
    }

    /// 收到宿主机 `SNAPSHOT_REQUIRED` 时对齐游标到 `earliestSeq - 1`，避免永久卡在缺口状态。
    public static func applySnapshotRequired(earliestSeq: UInt64?, to state: inout SessionStreamState) {
        if let earliestSeq, earliestSeq > 0 {
            let alignedCursor = earliestSeq - 1
            if alignedCursor > state.lastAppliedSeq {
                state.lastAppliedSeq = alignedCursor
            }
            if earliestSeq > 1 {
                state.hasMoreHistory = true
            }
            state.snapshotNotice = "断线时间较长，已跳过更早缓冲并从序号 #\(earliestSeq) 继续同步。"
        } else {
            state.snapshotNotice = "断线时间较长，已对齐最新会话状态。"
        }
        state.hasSeqGap = false
    }

    // MARK: - 私有辅助

    private static func validateSequence(
        firstSeq: UInt64,
        lastSeq: UInt64,
        state: inout SessionStreamState
    ) -> StreamReductionOutcome? {
        guard firstSeq > 0, lastSeq >= firstSeq else {
            return .duplicate(seq: firstSeq)
        }
        if lastSeq <= state.lastAppliedSeq {
            return .duplicate(seq: lastSeq)
        }
        if firstSeq <= state.lastAppliedSeq {
            // 部分重叠批次：防重放/重复追加，要求重同步或忽略
            return .duplicate(seq: firstSeq)
        }
        if state.lastAppliedSeq > 0, firstSeq > state.lastAppliedSeq + 1 {
            state.hasSeqGap = true
            return .gapDetected(expectedSeq: state.lastAppliedSeq + 1, receivedSeq: firstSeq)
        }
        return nil
    }

    private static func ensureStreamingAssistantIndex(
        in state: inout SessionStreamState,
        seq: UInt64,
        turnId: String?,
        timestampMs: Int64
    ) -> Int {
        if let lastIndex = state.messages.indices.last,
           state.messages[lastIndex].role == .assistant,
           state.messages[lastIndex].isStreaming {
            return lastIndex
        }
        state.messages.append(
            ChatMessageItem(
                id: "assistant_seq_\(seq)",
                role: .assistant,
                turnId: turnId,
                timestampMs: timestampMs,
                isStreaming: true
            )
        )
        return state.messages.count - 1
    }

    private static func finalizeStreamingAssistant(in state: inout SessionStreamState) {
        guard let lastIndex = state.messages.indices.last,
              state.messages[lastIndex].role == .assistant,
              state.messages[lastIndex].isStreaming
        else {
            return
        }
        let msg = state.messages[lastIndex]
        if msg.text.isEmpty, msg.thinking.isEmpty, msg.tools.isEmpty {
            state.messages.remove(at: lastIndex)
            return
        }
        state.messages[lastIndex].isStreaming = false
    }

    private static func applyToolStart(
        dict: [String: JSONValue],
        payload: SessionEventPayload,
        timestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        let toolId = nonEmptyString(dict["toolCallId"]?.stringValue) ?? "tool_seq_\(payload.seq)"
        let name = nonEmptyString(dict["name"]?.stringValue) ?? "tool"
        let summary = nonEmptyString(dict["summary"]?.stringValue) ?? name
        let msgIndex = ensureStreamingAssistantIndex(
            in: &state,
            seq: payload.seq,
            turnId: payload.turnId,
            timestampMs: timestampMs
        )
        if let toolIndex = state.messages[msgIndex].tools.firstIndex(where: { $0.id == toolId }) {
            state.messages[msgIndex].tools[toolIndex].name = name
            state.messages[msgIndex].tools[toolIndex].summary = summary
            state.messages[msgIndex].tools[toolIndex].status = .running
        } else {
            state.messages[msgIndex].tools.append(
                ChatToolCall(id: toolId, name: name, summary: summary, status: .running)
            )
        }
        state.messages[msgIndex].timestampMs = timestampMs
    }

    private static func applyToolOutput(dict: [String: JSONValue], to state: inout SessionStreamState) {
        let toolId = dict["toolCallId"]?.stringValue ?? ""
        let chunk = dict["chunk"]?.stringValue ?? ""
        guard !chunk.isEmpty, let location = locateTool(toolId: toolId, in: state.messages) else {
            return
        }
        var current = state.messages[location.messageIndex].tools[location.toolIndex].output
        if current.count < maxToolOutputCharacters {
            let remaining = maxToolOutputCharacters - current.count
            if chunk.count <= remaining {
                current.append(chunk)
            } else {
                current.append(String(chunk.prefix(remaining)))
                current.append("\n…（输出过长已截断）")
            }
            state.messages[location.messageIndex].tools[location.toolIndex].output = current
        }
    }

    private static func applyToolEnd(dict: [String: JSONValue], to state: inout SessionStreamState) {
        let toolId = dict["toolCallId"]?.stringValue ?? ""
        guard let location = locateTool(toolId: toolId, in: state.messages) else {
            return
        }
        let succeeded = dict["ok"]?.boolValue ?? true
        let durationMs = dict["durationMs"]?.intValue.map(Int.init)
        let preview = dict["preview"]?.stringValue
        state.messages[location.messageIndex].tools[location.toolIndex].status = succeeded ? .succeeded : .failed
        if let durationMs {
            state.messages[location.messageIndex].tools[location.toolIndex].durationMs = durationMs
        }
        if let preview, !preview.isEmpty {
            state.messages[location.messageIndex].tools[location.toolIndex].preview = preview
        }
    }

    private static func locateTool(
        toolId: String,
        in messages: [ChatMessageItem]
    ) -> (messageIndex: Int, toolIndex: Int)? {
        for msgIdx in messages.indices.reversed() {
            if !toolId.isEmpty,
               let toolIdx = messages[msgIdx].tools.lastIndex(where: { $0.id == toolId }) {
                return (msgIdx, toolIdx)
            }
            if toolId.isEmpty,
               let runningIdx = messages[msgIdx].tools.lastIndex(where: { $0.status == .running }) {
                return (msgIdx, runningIdx)
            }
        }
        return nil
    }

    private static func nonEmptyString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
