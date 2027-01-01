import Foundation
import PipiMarkdown
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

@Suite("ChatTranscriptProjection Tests")
struct ChatTranscriptProjectionTests {
    private let sampleKey = SessionKey(hostId: "host_1", sessionId: "sess_1")

    @Test("Projects chrome, interleaved assistant blocks, copy bar, spacing tiers, and deduplicated footer spinner")
    func projectsFullTranscriptAndSpacingTiers() {
        let userMsg = ChatMessageItem(
            id: "user_seq_1",
            role: .user(delivery: .followUp),
            text: "重构消息列表",
            timestampMs: 1_000
        )
        let assistantMsg = ChatMessageItem(
            id: "assistant_seq_2",
            role: .assistant,
            blocks: [
                .thinking(id: "th_0", text: "先分析现有视图树", isStreaming: false),
                .tool(ChatToolCall(id: "tc_1", name: "read", summary: "MessageListView.swift", status: .succeeded)),
                .tool(ChatToolCall(id: "tc_2", name: "grep", summary: "LazyVStack", status: .succeeded)),
                .text(
                    id: "tx_1",
                    rawText: "# 方案\n\n第一段说明\n\n```swift\nlet x = 1\n```",
                    markdownBlocks: ChatMarkdownParser.parse(
                        "# 方案\n\n第一段说明\n\n```swift\nlet x = 1\n```",
                        idPrefix: "tx_1"
                    )
                ),
            ],
            timestampMs: 2_000,
            isStreaming: false
        )
        let errMsg = ChatMessageItem(
            id: "err_seq_3",
            role: .systemError,
            text: "模拟错误",
            timestampMs: 3_000
        )

        let state = SessionStreamState(
            key: sampleKey,
            messages: [userMsg, assistantMsg, errMsg],
            lastAppliedSeq: 3,
            earliestLoadedSeq: 2,
            hasMoreHistory: true,
            hasSeqGap: true,
            snapshotNotice: "已跳过更早缓冲"
        )

        let items = ChatTranscriptProjector.project(
            stream: state,
            sessionState: .running,
            config: ChatTranscriptRenderConfig(),
            expansion: ChatTranscriptExpansionState()
        )

        // IDs must be strictly unique for NSDiffableDataSourceSnapshot
        #expect(Set(items.map(\.id)).count == items.count)

        // Expected order:
        // 0: historyHeader (.none)
        // 1: snapshotNotice (.interItem)
        // 2: seqGap (.interItem)
        // 3: userBubble (.interItem)
        // 4: assistantThinking (.interItem)
        // 5: assistantToolRun (toolGroup tc_1+tc_2) (.intraAssistant)
        // 6: assistantMarkdownProse (heading + paragraph coalesced) (.intraAssistant)
        // 7: assistantMarkdownBlock (codeBlock) (.intraAssistant)
        // 8: assistantCopyBar (.intraAssistant)
        // 9: systemError (.interItem)
        // 10: streamingFooter (.interItem)
        #expect(items.count == 11)
        #expect(items[0].spacingTier == .none)
        #expect(items[3].spacingTier == .interItem)
        #expect(items[4].spacingTier == .interItem)
        #expect(items[5].spacingTier == .intraAssistant)
        #expect(items[6].spacingTier == .intraAssistant)
        #expect(items[7].spacingTier == .intraAssistant)
        #expect(items[8].spacingTier == .intraAssistant)
        #expect(items[9].spacingTier == .interItem)
        #expect(items[10].spacingTier == .interItem)

        if case let .assistantMarkdownProse(_, _, proseBlocks) = items[6].kind {
            #expect(proseBlocks.count == 2)
        } else {
            Issue.record("Expected coalesced assistantMarkdownProse item")
        }

        if case let .streamingFooter(statusText) = items[10].kind {
            #expect(statusText == "正在执行…")
        } else {
            Issue.record("Expected streaming footer indicator")
        }
    }

    @Test("Suppresses duplicate footer spinner when tail assistant tool or thinking is actively streaming")
    func deduplicatesStreamingFooterSpinner() {
        let runningToolMsg = ChatMessageItem(
            id: "assistant_seq_1",
            role: .assistant,
            blocks: [
                .tool(ChatToolCall(id: "tc_run", name: "bash", summary: "swift test", status: .running)),
            ],
            timestampMs: 1_000,
            isStreaming: true
        )
        let state = SessionStreamState(key: sampleKey, messages: [runningToolMsg])
        let items = ChatTranscriptProjector.project(
            stream: state,
            sessionState: .running,
            config: ChatTranscriptRenderConfig(),
            expansion: ChatTranscriptExpansionState()
        )
        let hasFooter = items.contains {
            if case .streamingFooter = $0.kind { return true }
            return false
        }
        #expect(!hasFooter)
    }

    @Test("Streaming text delta reconfigures only the single active tail markdown block (O(1) diff)")
    func streamingDeltaReconfiguresOnlyTailBlock() {
        var state = SessionStreamState(key: sampleKey)
        let batch1 = CoalescedDeltaBatch(
            key: sampleKey,
            firstSeq: 1,
            lastSeq: 1,
            turnId: "t1",
            textDelta: "# 标题\n\n第一段已完成内容。\n\n正在流式输出的尾部",
            thinkingDelta: "",
            timestampMs: 1_000
        )
        SessionStreamReducer.applyDeltaBatch(batch1, to: &state)

        let config = ChatTranscriptRenderConfig()
        let expansion = ChatTranscriptExpansionState()
        let plan1 = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .running,
                config: config,
                expansion: expansion
            )
        )

        let batch2 = CoalescedDeltaBatch(
            key: sampleKey,
            firstSeq: 2,
            lastSeq: 2,
            turnId: "t1",
            textDelta: "追加更多字符",
            thinkingDelta: "",
            timestampMs: 1_033
        )
        SessionStreamReducer.applyDeltaBatch(batch2, to: &state)

        let plan2 = ChatTranscriptProjector.planUpdate(
            previousIds: plan1.orderedIds,
            previousItemsById: plan1.itemsById,
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .running,
                config: config,
                expansion: expansion
            )
        )

        #expect(plan2.isStructureUnchanged)
        // Even though message.timestampMs and copyableResponseText changed, only the single active tail prose cell reconfigures.
        #expect(plan2.reconfiguredIds.count == 1)
        let expectedTailId = plan2.orderedIds.last(where: { $0.contains(":prose:") })
        #expect(plan2.reconfiguredIds.first == expectedTailId)
        #expect(plan2.assistantMetaByMessageId["assistant_seq_1"]?.timestampMs == 1_033)
    }

    @Test("Expansion state survives cell reuse and preserves 1-to-2 tool group upgrade without touching sibling cards")
    func expansionStatePreservesUpgradeAndIsolatesDiff() {
        var expansion = ChatTranscriptExpansionState()
        let config = ChatTranscriptRenderConfig(toolCardDefaultState: .collapsed)

        var msg1 = ChatMessageItem(
            id: "assistant_seq_1",
            role: .assistant,
            blocks: [.tool(ChatToolCall(id: "t1", name: "read", summary: "A.swift", status: .succeeded))],
            timestampMs: 1_000,
            isStreaming: true
        )
        let msg2 = ChatMessageItem(
            id: "assistant_seq_2",
            role: .assistant,
            blocks: [.tool(ChatToolCall(id: "t9", name: "bash", summary: "ls", status: .succeeded))],
            timestampMs: 2_000,
            isStreaming: false
        )

        var state = SessionStreamState(key: sampleKey, messages: [msg1, msg2])
        let plan1 = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .running,
                config: config,
                expansion: expansion
            )
        )

        // User expands single tool card t1
        expansion.toggleToolEntry("tool_t1", singleToolId: "t1", defaultExpanded: false)
        expansion.showFullOutput(for: "t1")

        let plan2 = ChatTranscriptProjector.planUpdate(
            previousIds: plan1.orderedIds,
            previousItemsById: plan1.itemsById,
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .running,
                config: config,
                expansion: expansion
            )
        )
        // Sibling card t9 must NOT be reconfigured!
        #expect(plan2.reconfiguredIds == ["asst:assistant_seq_1:tool:tool_t1"])

        // Now second tool arrives -> singleTool upgrades to toolGroup keeping id "tool_t1"
        msg1.upsertToolStart(id: "t2", name: "edit", summary: "B.swift")
        state.messages[0] = msg1

        let plan3 = ChatTranscriptProjector.planUpdate(
            previousIds: plan2.orderedIds,
            previousItemsById: plan2.itemsById,
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .running,
                config: config,
                expansion: expansion
            )
        )
        let upgradedItem = plan3.itemsById["asst:assistant_seq_1:tool:tool_t1"]
        if case let .assistantToolRun(_, _, tools, isGroupExpanded, expandedSteps, fullOutputs, _, _) = upgradedItem?.kind {
            #expect(tools.count == 2)
            #expect(isGroupExpanded == true)
            #expect(expandedSteps == ["t1"])
            #expect(fullOutputs == ["t1"])
        } else {
            Issue.record("Expected upgraded assistantToolRun item")
        }
    }

    @Test("Pagination anchor chooses preserveMinY for unchanged visible items")
    func resolvesPaginationAnchorForNormalPrepend() {
        let config = ChatTranscriptRenderConfig()
        let expansion = ChatTranscriptExpansionState()

        var state = SessionStreamState(key: sampleKey)
        SessionStreamReducer.applyEvent(
            SessionEventPayload(seq: 10, kind: "user_message", data: .object(["text": .string("当前问题")])),
            timestampMs: 1_000,
            to: &state
        )
        let oldPlan = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: state,
                sessionState: .idle,
                config: config,
                expansion: expansion
            )
        )
        let oldUserItem = oldPlan.itemsById["msg:user:user_seq_10"]

        let olderPage = SessionEventsPagePayload(
            events: [
                SessionEventPayload(seq: 5, kind: "user_message", data: .object(["text": .string("历史问题")])),
            ],
            hasMore: true,
            earliestSeq: 5
        )
        SessionStreamReducer.prependHistoryPage(olderPage, fallbackTimestampMs: 500, to: &state)
        let newItems = ChatTranscriptProjector.project(
            stream: state,
            sessionState: .idle,
            config: config,
            expansion: expansion
        )
        let newItemsById = Dictionary(uniqueKeysWithValues: newItems.map { ($0.id, $0) })

        let anchor = ChatTranscriptProjector.resolvePaginationAnchor(
            visibleCandidates: [
                ChatVisibleAnchorCandidate(
                    itemId: "msg:user:user_seq_10",
                    anchorGroupId: oldUserItem?.anchorGroupId,
                    screenMinY: 48,
                    screenMaxY: 108
                ),
            ],
            oldItemsById: oldPlan.itemsById,
            newItems: newItems,
            newItemsById: newItemsById
        )
        #expect(anchor == .preserveMinY(itemId: "msg:user:user_seq_10", targetScreenMinY: 48))
    }

    @Test("Pagination anchor chooses preserveMaxY when only a boundary-merged entry is visible")
    func resolvesPaginationAnchorForBoundaryMergedPage() {
        let config = ChatTranscriptRenderConfig()
        let expansion = ChatTranscriptExpansionState()

        var mergedState = SessionStreamState(key: sampleKey)
        SessionStreamReducer.applyEvent(
            SessionEventPayload(seq: 20, kind: "text_delta", turnId: "t_same", data: .object(["delta": .string("后半段正文")])),
            timestampMs: 2_000,
            to: &mergedState
        )
        let mergedOldPlan = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: mergedState,
                sessionState: .idle,
                config: config,
                expansion: expansion
            )
        )
        let oldBlock = mergedOldPlan.orderedIds
            .compactMap { mergedOldPlan.itemsById[$0] }
            .first { $0.anchorGroupId != nil }

        let boundaryOlderPage = SessionEventsPagePayload(
            events: [
                SessionEventPayload(seq: 19, kind: "text_delta", turnId: "t_same", data: .object(["delta": .string("前半段标题\n\n")])),
            ],
            hasMore: false,
            earliestSeq: 19
        )
        SessionStreamReducer.prependHistoryPage(boundaryOlderPage, fallbackTimestampMs: 1_900, to: &mergedState)
        let mergedNewItems = ChatTranscriptProjector.project(
            stream: mergedState,
            sessionState: .idle,
            config: config,
            expansion: expansion
        )
        let mergedNewById = Dictionary(uniqueKeysWithValues: mergedNewItems.map { ($0.id, $0) })

        let anchor = ChatTranscriptProjector.resolvePaginationAnchor(
            visibleCandidates: [
                ChatVisibleAnchorCandidate(
                    itemId: oldBlock?.id ?? "",
                    anchorGroupId: oldBlock?.anchorGroupId,
                    screenMinY: 16,
                    screenMaxY: 420
                ),
            ],
            oldItemsById: mergedOldPlan.itemsById,
            newItems: mergedNewItems,
            newItemsById: mergedNewById
        )
        let expectedTailId = mergedNewItems.last { $0.anchorGroupId == oldBlock?.anchorGroupId }?.id
        #expect(anchor == .preserveMaxY(itemId: expectedTailId ?? "", targetScreenMaxY: 420))
    }
}

@Suite("ChatScrollMetrics Tests")
struct ChatScrollMetricsTests {
    private let sampleKey = SessionKey(hostId: "host_1", sessionId: "sess_1")

    @Test("Scroll metrics enforce top-snap for short content and near-bottom / near-top thresholds for long content")
    func scrollMetricsThresholds() {
        // Short conversation slightly displaced after keyboard dismiss -> needsTopSnap
        let shortMetrics = ChatScrollMetrics(
            boundsHeight: 800,
            contentHeight: 240,
            contentOffsetY: 36,
            adjustedInsetTop: 0,
            adjustedInsetBottom: 92
        )
        #expect(!shortMetrics.isContentOverflowing)
        #expect(shortMetrics.isNearBottom)
        #expect(!shortMetrics.isNearTop)
        #expect(shortMetrics.needsTopSnap)
        #expect(shortMetrics.minOffsetY == 0)

        // Long conversation scrolled near top -> enters nearTop, not nearBottom
        let topMetrics = ChatScrollMetrics(
            boundsHeight: 800,
            contentHeight: 3_000,
            contentOffsetY: 40,
            adjustedInsetTop: 0,
            adjustedInsetBottom: 92
        )
        #expect(topMetrics.isContentOverflowing)
        #expect(!topMetrics.isNearBottom)
        #expect(topMetrics.isNearTop)
        #expect(!topMetrics.needsTopSnap)
        #expect(topMetrics.maxOffsetY == 2_292)

        // Long conversation within 72pt of bottom -> nearBottom
        let bottomMetrics = ChatScrollMetrics(
            boundsHeight: 800,
            contentHeight: 3_000,
            contentOffsetY: 2_240,
            adjustedInsetTop: 0,
            adjustedInsetBottom: 92
        )
        #expect(bottomMetrics.isContentOverflowing)
        #expect(bottomMetrics.isNearBottom)
        #expect(!bottomMetrics.isNearTop)
    }

    @Test("Auto-backfill triggers only when viewport is underfilled and more history exists with bounded retries")
    func autoBackfillUnderfilledViewportGuards() {
        let underfilled = ChatScrollMetrics(
            boundsHeight: 800,
            contentHeight: 320,
            contentOffsetY: 0,
            adjustedInsetTop: 0,
            adjustedInsetBottom: 102
        )
        let overflowing = ChatScrollMetrics(
            boundsHeight: 800,
            contentHeight: 1_400,
            contentOffsetY: 702,
            adjustedInsetTop: 0,
            adjustedInsetBottom: 102
        )

        let msg = ChatMessageItem(id: "assistant_seq_51", role: .assistant, text: "山居秋瞑", timestampMs: 1_000)
        var state = SessionStreamState(
            key: sampleKey,
            messages: [msg],
            lastAppliedSeq: 250,
            earliestLoadedSeq: 51,
            hasMoreHistory: true,
            isInitialSyncing: false,
            hasCompletedInitialSync: true
        )

        #expect(underfilled.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 0, lastAttemptEarliestSeq: nil))
        // Do not auto-backfill when viewport already overflows
        #expect(!overflowing.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 0, lastAttemptEarliestSeq: nil))
        // Guard against duplicate request for same earliestLoadedSeq or exceeding cap
        #expect(!underfilled.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 1, lastAttemptEarliestSeq: 51))
        #expect(!underfilled.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 3, lastAttemptEarliestSeq: 120))
        // Guard against loading/error/complete history
        state.isLoadingHistory = true
        #expect(!underfilled.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 0, lastAttemptEarliestSeq: nil))
        state.isLoadingHistory = false
        state.earliestLoadedSeq = 1
        state.hasMoreHistory = false
        #expect(!underfilled.shouldAutoBackfillUnderfilledViewport(stream: state, attempts: 0, lastAttemptEarliestSeq: nil))
    }
}
