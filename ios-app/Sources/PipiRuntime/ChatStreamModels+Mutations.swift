import Foundation
import PipiMarkdown

extension ChatMessageItem {
    /// 追加思考增量（合并到末尾思考块或开启新的交错思考块）。
    public mutating func appendThinking(_ delta: String) {
        guard !delta.isEmpty else { return }
        if case let .thinking(blockId, existingText, _) = blocks.last {
            blocks[blocks.count - 1] = .thinking(
                id: blockId,
                text: existingText + delta,
                isStreaming: true
            )
        } else {
            if case .tool = blocks.last {
                closeRunningToolCalls()
            }
            closeStreamingThinkingBlocks()
            let blockId = "\(id)_th_\(nextBlockCounter)"
            nextBlockCounter += 1
            blocks.append(.thinking(id: blockId, text: delta, isStreaming: true))
        }
        thinking.append(delta)
        renderEntries = Self.buildRenderEntries(from: blocks)
    }

    /// 追加正文增量（合并到末尾正文块并仅局部重解析该块 GFM Markdown）。
    public mutating func appendText(_ delta: String) {
        guard !delta.isEmpty else { return }
        if case .tool = blocks.last {
            closeRunningToolCalls()
        }
        closeStreamingThinkingBlocks()
        if case let .text(blockId, rawText, prevBlocks) = blocks.last {
            let updated = rawText + delta
            let parsed = ChatMarkdownParser.parseIncremental(
                previousText: rawText,
                previousBlocks: prevBlocks,
                newText: updated,
                idPrefix: blockId
            )
            blocks[blocks.count - 1] = .text(id: blockId, rawText: updated, markdownBlocks: parsed)
        } else {
            let blockId = "\(id)_tx_\(nextBlockCounter)"
            nextBlockCounter += 1
            let parsed = ChatMarkdownParser.parse(delta, idPrefix: blockId)
            blocks.append(.text(id: blockId, rawText: delta, markdownBlocks: parsed))
        }
        text.append(delta)
        renderEntries = Self.buildRenderEntries(from: blocks)
    }

    /// 插入或更新工具调用开始事件。
    public mutating func upsertToolStart(id toolId: String, name: String, summary: String) {
        closeStreamingThinkingBlocks()
        if let blockIdx = blocks.lastIndex(where: {
            if case let .tool(existing) = $0 { return existing.id == toolId }
            return false
        }), case var .tool(existing) = blocks[blockIdx] {
            existing.name = name
            existing.summary = summary
            existing.status = .running
            blocks[blockIdx] = .tool(existing)
        } else {
            blocks.append(.tool(ChatToolCall(id: toolId, name: name, summary: summary, status: .running)))
        }
        syncToolsSummary()
        renderEntries = Self.buildRenderEntries(from: blocks)
    }

    /// 更新指定工具的流式输出或结束状态。
    @discardableResult
    public mutating func updateTool(
        toolId: String,
        mutate: (inout ChatToolCall) -> Void
    ) -> Bool {
        let blockIdx: Int?
        if !toolId.isEmpty {
            blockIdx = blocks.lastIndex { block in
                if case let .tool(call) = block { return call.id == toolId }
                return false
            }
        } else {
            blockIdx = blocks.lastIndex { block in
                if case let .tool(call) = block { return call.status == .running }
                return false
            }
        }
        guard let blockIdx, case var .tool(call) = blocks[blockIdx] else {
            return false
        }
        mutate(&call)
        blocks[blockIdx] = .tool(call)
        syncToolsSummary()
        renderEntries = Self.buildRenderEntries(from: blocks)
        return true
    }

    /// 结束当前消息的流式态（含全部未闭合思考块与残留运行中工具调用）。
    public mutating func finalizeStreaming() {
        closeStreamingThinkingBlocks()
        closeRunningToolCalls()
        isStreaming = false
        renderEntries = Self.buildRenderEntries(from: blocks)
    }

    /// 将跨页先抵达的孤儿 `tool_output` / `tool_end` 精确回填到对应工具块。
    mutating func reconcileDeferredTools(
        _ deferred: inout [String: DeferredToolCompletion],
        maxOutputChars: Int = 65_536
    ) {
        guard !deferred.isEmpty else { return }
        var changed = false
        for idx in blocks.indices {
            guard case var .tool(call) = blocks[idx],
                  let entry = deferred.removeValue(forKey: call.id)
            else {
                continue
            }
            if !entry.output.isEmpty, call.output.count < maxOutputChars {
                let remaining = maxOutputChars - call.output.count
                if entry.output.count <= remaining {
                    call.output.append(entry.output)
                } else {
                    call.output.append(String(entry.output.prefix(remaining)))
                    call.output.append("\n…（输出过长已截断）")
                }
            }
            if entry.hasEnded {
                call.status = entry.succeeded ? .succeeded : .failed
                if let durationMs = entry.durationMs {
                    call.durationMs = durationMs
                }
                if let preview = entry.preview, !preview.isEmpty {
                    call.preview = preview
                }
            }
            blocks[idx] = .tool(call)
            changed = true
        }
        if changed {
            syncToolsSummary()
            renderEntries = Self.buildRenderEntries(from: blocks)
        }
    }

    /// 跨页向上加载时，将更早同 turn 助手消息的 `blocks` 安全前置到本消息之前，并保留原首块 ID 稳定。
    public mutating func prependAssistantBlocks(from older: ChatMessageItem) {
        guard !older.blocks.isEmpty else { return }
        var prefix = Self.makePrefixedHistoryBlocks(from: older.blocks)
        var current = blocks
        Self.mergeAdjacentBoundaryBlock(prefix: &prefix, current: &current)
        let dedupedPrefix = Self.deduplicateOverlappingTools(prefix: prefix, current: &current)
        blocks = dedupedPrefix + current
        if !isStreaming {
            closeStreamingThinkingBlocks()
            closeRunningToolCalls()
        }
        rebuildDerivedState()
    }

    private mutating func closeRunningToolCalls() {
        var changed = false
        for idx in blocks.indices {
            if case var .tool(call) = blocks[idx], call.status == .running {
                call.status = .succeeded
                blocks[idx] = .tool(call)
                changed = true
            }
        }
        if changed {
            syncToolsSummary()
        }
    }

    func closeStreamingThinkingBlocksMutating(_ items: inout [ChatMessageBlock]) {
        for idx in items.indices {
            if case let .thinking(blockId, value, true) = items[idx] {
                items[idx] = .thinking(id: blockId, text: value, isStreaming: false)
            }
        }
    }

    private mutating func closeStreamingThinkingBlocks() {
        closeStreamingThinkingBlocksMutating(&blocks)
    }

    private mutating func syncToolsSummary() {
        tools = blocks.compactMap { block in
            if case let .tool(call) = block { return call }
            return nil
        }
    }

    mutating func rebuildDerivedState() {
        if role == .assistant {
            var textParts: [String] = []
            var thinkingParts: [String] = []
            var toolList: [ChatToolCall] = []
            for block in blocks {
                switch block {
                case let .thinking(_, value, _):
                    thinkingParts.append(value)
                case let .text(_, rawText, _):
                    textParts.append(rawText)
                case let .tool(call):
                    toolList.append(call)
                }
            }
            text = textParts.joined()
            thinking = thinkingParts.joined()
            tools = toolList
        }
        renderEntries = Self.buildRenderEntries(from: blocks)
    }

    private static func makePrefixedHistoryBlocks(from olderBlocks: [ChatMessageBlock]) -> [ChatMessageBlock] {
        olderBlocks.map { block in
            switch block {
            case let .thinking(blockId, text, _):
                return .thinking(id: "prev_\(blockId)", text: text, isStreaming: false)
            case let .text(blockId, rawText, _):
                let prefixedId = "prev_\(blockId)"
                return .text(
                    id: prefixedId,
                    rawText: rawText,
                    markdownBlocks: ChatMarkdownParser.parse(rawText, idPrefix: prefixedId)
                )
            case let .tool(call):
                return .tool(call)
            }
        }
    }

    private static func mergeAdjacentBoundaryBlock(
        prefix: inout [ChatMessageBlock],
        current: inout [ChatMessageBlock]
    ) {
        guard let lastOld = prefix.last, let firstCur = current.first else { return }
        switch (lastOld, firstCur) {
        case let (.text(_, oldRaw, _), .text(curId, curRaw, _)):
            let combined = oldRaw + curRaw
            current[0] = .text(
                id: curId,
                rawText: combined,
                markdownBlocks: ChatMarkdownParser.parse(combined, idPrefix: curId)
            )
            prefix.removeLast()

        case let (.thinking(_, oldThinking, _), .thinking(curId, curThinking, curStreaming)):
            current[0] = .thinking(
                id: curId,
                text: oldThinking + curThinking,
                isStreaming: curStreaming
            )
            prefix.removeLast()

        default:
            break
        }
    }

    private static func deduplicateOverlappingTools(
        prefix: [ChatMessageBlock],
        current: inout [ChatMessageBlock]
    ) -> [ChatMessageBlock] {
        let existingToolIds = Set(current.compactMap { block -> String? in
            if case let .tool(call) = block { return call.id }
            return nil
        })
        var result: [ChatMessageBlock] = []
        for block in prefix {
            guard case let .tool(oldCall) = block, existingToolIds.contains(oldCall.id) else {
                result.append(block)
                continue
            }
            if let idx = current.firstIndex(where: {
                if case let .tool(cur) = $0 { return cur.id == oldCall.id }
                return false
            }), case var .tool(curCall) = current[idx] {
                if !oldCall.output.isEmpty {
                    curCall.output = curCall.output.isEmpty ? oldCall.output : oldCall.output + curCall.output
                }
                curCall.durationMs = curCall.durationMs ?? oldCall.durationMs
                curCall.preview = curCall.preview ?? oldCall.preview
                current[idx] = .tool(curCall)
            }
        }
        return result
    }

    /// 将有序 `blocks` 折叠为渲染条目：连续 2+ 个工具合并为 `.toolGroup`，单个工具保留 `.singleTool`。
    public static func buildRenderEntries(from blocks: [ChatMessageBlock]) -> [ChatRenderEntry] {
        var entries: [ChatRenderEntry] = []
        var pendingTools: [ChatToolCall] = []

        func flushPendingTools() {
            guard !pendingTools.isEmpty else { return }
            if pendingTools.count == 1, let only = pendingTools.first {
                entries.append(.singleTool(only))
            } else if let first = pendingTools.first {
                entries.append(.toolGroup(id: "tool_\(first.id)", tools: pendingTools))
            }
            pendingTools.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            switch block {
            case let .tool(call):
                pendingTools.append(call)
            case let .thinking(id, text, isStreaming):
                flushPendingTools()
                entries.append(.thinking(id: id, text: text, isStreaming: isStreaming))
            case let .text(id, rawText, markdownBlocks):
                flushPendingTools()
                if !markdownBlocks.isEmpty || !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    entries.append(.markdown(id: id, rawText: rawText, blocks: markdownBlocks))
                }
            }
        }
        flushPendingTools()
        return entries
    }

    /// 轻量围栏代码块拆分器（保留供既有单测与降级工具复用）。
    public static func parseSegments(from text: String, messageId: String) -> [ChatContentSegment] {
        guard !text.isEmpty else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [ChatContentSegment] = []
        var proseLines: [Substring] = []
        var codeLines: [Substring] = []
        var inCodeFence = false
        var codeLanguage: String?
        var segmentIndex = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: "\(messageId)_p_\(segmentIndex)", text: joined))
                segmentIndex += 1
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let joined = codeLines.joined(separator: "\n")
            result.append(.code(id: "\(messageId)_c_\(segmentIndex)", language: codeLanguage, code: joined))
            segmentIndex += 1
            codeLines.removeAll(keepingCapacity: true)
            codeLanguage = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    flushCode()
                    inCodeFence = false
                } else {
                    flushProse()
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                    inCodeFence = true
                }
            } else if inCodeFence {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }

        if inCodeFence {
            flushCode()
        } else {
            flushProse()
        }
        return result
    }
}
