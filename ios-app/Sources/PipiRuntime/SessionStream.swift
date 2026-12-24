import Foundation
import Observation
import PipiProtocol
import PipiStorage

public struct ChatMessage: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable { case user, reply, thinking, tool, notice }
    public let id: UInt64
    public let kind: Kind
    public private(set) var text: String
    public var name = ""
    public var succeeded: Bool?

    mutating func append(_ chunk: String) {
        text.append(chunk)
    }
}

/// 摘要中的 latestSeq 只代表远端水位，不能当作已展示的游标。
@MainActor @Observable
public final class SessionStream {
    public nonisolated let key: SessionKey
    public internal(set) var summary: SessionSummary?
    public private(set) var messages: [ChatMessage] = []
    public private(set) var lastSeq: UInt64 = 0
    public var running: Bool { summary?.state == .running }
    @ObservationIgnored private var tailKind: ChatMessage.Kind?
    @ObservationIgnored private var tools: [String: Int] = [:]

    init(key: SessionKey) {
        self.key = key
    }

    @ObservationIgnored private var buffered: [UInt64: SessionEventPayload] = [:]
    @ObservationIgnored var requestedFrom: UInt64?
    var missing: Bool { !buffered.isEmpty || lastSeq < (summary?.latestSeq ?? 0) }

    // 正常批次只写一次尾消息。回放与实时流重叠时逐帧对齐，避免重复拼接。
    func applyText(_ events: [SessionEventPayload], joined: String) {
        guard let first = events.first, let last = events.last, last.seq > lastSeq else { return }
        if first.seq == lastSeq + 1, buffered.isEmpty {
            consume(.init(seq: last.seq, kind: first.kind, turnId: first.turnId, data: .object(["delta": .string(joined)])))
        } else {
            for event in events { apply(event) }
        }
    }

    func apply(_ event: SessionEventPayload) {
        guard event.seq > lastSeq else { return }
        guard event.seq == lastSeq + 1 else {
            // 限制异常乱序流占用的内存，超出窗口仍可从持久化游标重新拉取。
            if buffered.count < 200 { buffered[event.seq] = event }
            return
        }
        consume(event)
        drain()
    }

    private func drain() {
        while lastSeq < UInt64.max, let next = buffered.removeValue(forKey: lastSeq + 1) {
            consume(next)
        }
    }

    func historyExpired(earliest: UInt64) {
        guard earliest > 1, earliest - 1 > lastSeq else { return }
        lastSeq = earliest - 1
        tailKind = nil
        tools.removeAll()
        buffered = buffered.filter { $0.key >= earliest }
        messages.append(ChatMessage(id: lastSeq, kind: .notice, text: "部分历史已过期，从可用记录继续。"))
        drain()
    }

    private func consume(_ event: SessionEventPayload) {
        lastSeq = event.seq
        let data = event.data.objectValue ?? [:]
        let tool = data["toolCallId"]?.stringValue ?? ""
        let previous = tailKind
        tailKind = nil
        switch event.kind {
        case "user_message":
            messages.append(ChatMessage(id: event.seq, kind: .user, text: data["text"]?.stringValue ?? ""))
        case "text_delta", "thinking_delta":
            let kind: ChatMessage.Kind = event.kind == "text_delta" ? .reply : .thinking
            let chunk = data["delta"]?.stringValue ?? ""
            if previous == kind, !messages.isEmpty {
                messages[messages.count - 1].append(chunk)
            } else {
                messages.append(ChatMessage(id: event.seq, kind: kind, text: chunk))
            }
            tailKind = kind
        case "tool_start":
            tools[tool] = messages.count
            let name = data["name"]?.stringValue ?? "工具"
            let detail = data["summary"]?.stringValue ?? ""
            messages.append(ChatMessage(id: event.seq, kind: .tool, text: detail == name ? "" : detail, name: name))
        case "tool_output", "tool_end":
            updateTool(tool, kind: event.kind, data: data)
        case "agent_error":
            messages.append(ChatMessage(id: event.seq, kind: .notice, text: data["message"]?.stringValue ?? "执行失败"))
        default:
            break
        }
    }

    private func updateTool(_ tool: String, kind: String, data: [String: JSONValue]) {
        guard let index = tools[tool] else { return }
        if kind == "tool_end" {
            messages[index].succeeded = data["ok"]?.boolValue
            tools[tool] = nil
        }
        if let text = (data["chunk"] ?? data["preview"])?.stringValue, !text.isEmpty {
            messages[index].append(text)
        }
    }
}
