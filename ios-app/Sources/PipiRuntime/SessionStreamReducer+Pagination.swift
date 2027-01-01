import Foundation
import PipiProtocol

extension SessionStreamReducer {
    /// 将 `session.events_page` 历史事件安全前置到当前消息流顶部（支持跨页边界有序 `blocks` 合并，
    /// 保持既有首块 ID 稳定并推进 `prependGeneration` 以防滚动条跳动）。
    public static func prependHistoryPage(
        _ page: SessionEventsPagePayload,
        fallbackTimestampMs: Int64,
        to state: inout SessionStreamState
    ) {
        let wasEmpty = state.messages.isEmpty && state.earliestLoadedSeq == 0 && state.lastAppliedSeq == 0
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
            for idx in olderState.messages.indices {
                olderState.messages[idx].reconcileDeferredTools(&state.deferredToolsById)
            }
            mergeDeferredTools(from: olderState.deferredToolsById, into: &state.deferredToolsById)
            let didModify = mergePrependedMessages(olderState.messages, into: &state)
            if !wasEmpty, didModify {
                state.prependGeneration &+= 1
            }

            if let firstSeq = filtered.first?.seq {
                let pageEarliest = page.earliestSeq > 0 ? min(page.earliestSeq, firstSeq) : firstSeq
                state.earliestLoadedSeq = state.earliestLoadedSeq == 0
                    ? pageEarliest
                    : min(state.earliestLoadedSeq, pageEarliest)
            }
            if let lastSeq = filtered.last?.seq, lastSeq > state.lastAppliedSeq {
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
        state.isInitialSyncing = false
        state.hasCompletedInitialSync = true
    }

    @discardableResult
    private static func mergePrependedMessages(
        _ olderMessages: [ChatMessageItem],
        into state: inout SessionStreamState
    ) -> Bool {
        guard !olderMessages.isEmpty else { return false }
        var toInsert = olderMessages
        var didModify = false

        // 若历史页末尾是尚未闭合的 assistant 流，且当前顶部也是同 turn 的 assistant 消息，
        // 则前置合并其有序 blocks 到当前首条消息并保留原首块 id，保证 SwiftUI 滚动锚点稳定。
        if let olderLast = toInsert.last,
           olderLast.role == .assistant,
           olderLast.isStreaming,
           let existingFirst = state.messages.first,
           existingFirst.role == .assistant,
           areTurnIdsCompatible(olderLast.turnId, existingFirst.turnId) {
            var merged = existingFirst
            merged.prependAssistantBlocks(from: olderLast)
            state.messages[0] = merged
            toInsert.removeLast()
            didModify = true
        } else if !state.messages.isEmpty,
                  let lastIdx = toInsert.indices.last,
                  toInsert[lastIdx].role == .assistant {
            toInsert[lastIdx].finalizeStreaming()
        }

        if !toInsert.isEmpty {
            state.messages.insert(contentsOf: toInsert, at: 0)
            didModify = true
        }
        return didModify
    }

    private static func mergeDeferredTools(
        from older: [String: DeferredToolCompletion],
        into current: inout [String: DeferredToolCompletion]
    ) {
        for (toolId, oldEntry) in older {
            if var existing = current[toolId] {
                if !oldEntry.output.isEmpty {
                    existing.output = existing.output.isEmpty
                        ? oldEntry.output
                        : oldEntry.output + existing.output
                }
                if !existing.hasEnded, oldEntry.hasEnded {
                    existing.hasEnded = true
                    existing.succeeded = oldEntry.succeeded
                }
                existing.durationMs = existing.durationMs ?? oldEntry.durationMs
                existing.preview = existing.preview ?? oldEntry.preview
                current[toolId] = existing
            } else {
                current[toolId] = oldEntry
            }
        }
    }

    private static func areTurnIdsCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, !lhs.isEmpty, let rhs, !rhs.isEmpty else {
            return true
        }
        return lhs == rhs
    }
}
