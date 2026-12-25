import Foundation
import PipiProtocol

extension SessionStreamReducer {
    /// 将 `session.events_page` 历史事件安全前置到当前消息流顶部（支持跨页边界消息合并，保持既有首条消息 `id` 稳定以防滚动条跳动）。
    public static func prependHistoryPage(
        _ page: SessionEventsPagePayload,
        fallbackTimestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        let upperBound = state.earliestLoadedSeq
        let sorted = page.events.sorted { $0.seq < $1.seq }
        var seenSeqs = Set<UInt64>()
        let filtered = sorted.filter { event in
            guard event.seq > 0 else { return false }
            if upperBound > 0, event.seq >= upperBound {
                return false
            }
            return seenSeqs.insert(event.seq).inserted
        }

        if !filtered.isEmpty {
            var olderState = SessionStreamState(key: state.key)
            for event in filtered {
                let dict = event.data.objectValue ?? [:]
                let eventTimestampMs = event.timestampMs ?? fallbackTimestampMs
                reduceEventKind(payload: event, dict: dict, timestampMs: eventTimestampMs, to: &olderState)
            }
            mergePrependedMessages(olderState.messages, into: &state)

            if let firstSeq = filtered.first?.seq {
                state.earliestLoadedSeq = state.earliestLoadedSeq == 0
                    ? firstSeq
                    : min(state.earliestLoadedSeq, firstSeq)
            }
            if state.lastAppliedSeq == 0, let lastSeq = filtered.last?.seq {
                state.lastAppliedSeq = lastSeq
            }
        } else if page.earliestSeq > 0 {
            state.earliestLoadedSeq = state.earliestLoadedSeq == 0
                ? page.earliestSeq
                : min(state.earliestLoadedSeq, page.earliestSeq)
        }

        state.hasMoreHistory = page.hasMore && state.earliestLoadedSeq > 1
        state.isLoadingHistory = false
        state.historyError = nil
    }

    private static func mergePrependedMessages(
        _ olderMessages: [ChatMessageItem],
        into state: inout SessionStreamState
    ) {
        guard !olderMessages.isEmpty else { return }
        var toInsert = olderMessages

        // 若历史页末尾是尚未闭合的 assistant 流，且当前顶部也是同 turn 的 assistant 消息，
        // 则合并到当前首条消息并保留其既有 id，保证 SwiftUI 滚动锚点稳定。
        if let olderLast = toInsert.last,
           olderLast.role == .assistant,
           olderLast.isStreaming,
           let existingFirst = state.messages.first,
           existingFirst.role == .assistant,
           areTurnIdsCompatible(olderLast.turnId, existingFirst.turnId) {
            var merged = existingFirst
            if !olderLast.thinking.isEmpty {
                merged.thinking = olderLast.thinking + merged.thinking
            }
            if !olderLast.text.isEmpty {
                merged.text = olderLast.text + merged.text
                merged.segments = ChatMessageItem.parseSegments(from: merged.text, messageId: merged.id)
            }
            if !olderLast.tools.isEmpty {
                merged.tools = mergeTools(older: olderLast.tools, newer: merged.tools)
            }
            state.messages[0] = merged
            toInsert.removeLast()
        } else if let lastIdx = toInsert.indices.last, toInsert[lastIdx].role == .assistant {
            toInsert[lastIdx].isStreaming = false
        }

        if !toInsert.isEmpty {
            state.messages.insert(contentsOf: toInsert, at: 0)
        }
    }

    private static func areTurnIdsCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, !lhs.isEmpty, let rhs, !rhs.isEmpty else {
            return true
        }
        return lhs == rhs
    }

    private static func mergeTools(older: [ChatToolCall], newer: [ChatToolCall]) -> [ChatToolCall] {
        var result = older
        for item in newer {
            if let existingIdx = result.firstIndex(where: { $0.id == item.id }) {
                var merged = result[existingIdx]
                merged.name = item.name
                merged.summary = item.summary
                if !item.output.isEmpty {
                    merged.output = merged.output.isEmpty ? item.output : merged.output + item.output
                }
                merged.status = item.status
                merged.durationMs = item.durationMs ?? merged.durationMs
                merged.preview = item.preview ?? merged.preview
                result[existingIdx] = merged
            } else {
                result.append(item)
            }
        }
        return result
    }
}
