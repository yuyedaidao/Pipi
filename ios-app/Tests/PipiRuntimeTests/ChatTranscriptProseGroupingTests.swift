import Foundation
import PipiMarkdown
import PipiProtocol
import PipiRuntime
import Testing

@Suite("ChatTranscriptProseGrouping Tests")
struct ChatTranscriptProseGroupingTests {
    private let sampleKey = SessionKey(hostId: "host_1", sessionId: "sess_1")

    @Test("Coalesces contiguous prose blocks and splits cleanly around tables and code blocks")
    func coalescesProseAroundTablesAndCodeBlocks() {
        let markdown = """
        ### 共 4 个 Host

        | Host | 端口 |
        | :--- | :--- |
        | `1.2.3.4` | 22 |

        `~/.ssh` 目录概览。

        > 引用说明

        1. 第一条注意
        2. 第二条注意

        ---

        ```bash
        ssh istore
        ```

        尾段总结
        """
        let msg = ChatMessageItem(id: "assistant_seq_1", role: .assistant, text: markdown, timestampMs: 1_000)
        let state = SessionStreamState(key: sampleKey, messages: [msg])
        let items = ChatTranscriptProjector.project(
            stream: state,
            sessionState: .idle,
            config: ChatTranscriptRenderConfig(),
            expansion: ChatTranscriptExpansionState()
        )

        #expect(items.count == 6)
        if case let .assistantMarkdownProse(_, _, firstProse) = items[0].kind {
            #expect(firstProse.count == 1)
        } else {
            Issue.record("Expected leading prose item")
        }
        if case let .assistantMarkdownBlock(_, _, block, _, _) = items[1].kind, case .table = block.kind {
            // OK
        } else {
            Issue.record("Expected standalone table item")
        }
        if case let .assistantMarkdownProse(_, _, middleProse) = items[2].kind {
            #expect(middleProse.count == 4)
        } else {
            Issue.record("Expected coalesced middle prose item with 4 blocks")
        }
        if case let .assistantMarkdownBlock(_, _, block, _, _) = items[3].kind, case .codeBlock = block.kind {
            // OK
        } else {
            Issue.record("Expected standalone codeBlock item")
        }
        if case let .assistantMarkdownProse(_, _, tailProse) = items[4].kind {
            #expect(tailProse.count == 1)
        } else {
            Issue.record("Expected trailing prose item")
        }
    }

    @Test("Soft-chunks oversized prose essays while freezing earlier prose groups during streaming")
    func softChunksLongProseAndFreezesPreCodeProse() {
        let paragraphs = (0 ..< 25).map { idx in
            "第 \(idx) 段正文：" + String(repeating: "甲", count: 220)
        }.joined(separator: "\n\n")
        let msg = ChatMessageItem(id: "assistant_long", role: .assistant, text: paragraphs, timestampMs: 1_000)
        let state = SessionStreamState(key: sampleKey, messages: [msg])
        let items = ChatTranscriptProjector.project(
            stream: state,
            sessionState: .idle,
            config: ChatTranscriptRenderConfig(),
            expansion: ChatTranscriptExpansionState()
        )
        let proseItems = items.filter {
            if case .assistantMarkdownProse = $0.kind { return true }
            return false
        }
        #expect(proseItems.count >= 2)
        #expect(Set(items.map(\.id)).count == items.count)

        var streamState = SessionStreamState(key: sampleKey)
        SessionStreamReducer.applyDeltaBatch(
            CoalescedDeltaBatch(
                key: sampleKey,
                firstSeq: 1,
                lastSeq: 1,
                turnId: "t_code",
                textDelta: "前序说明\n\n```swift\nlet a = 1\n```\n\n尾部说明",
                thinkingDelta: "",
                timestampMs: 2_000
            ),
            to: &streamState
        )
        let plan1 = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: streamState,
                sessionState: .running,
                config: ChatTranscriptRenderConfig(),
                expansion: ChatTranscriptExpansionState()
            )
        )
        SessionStreamReducer.applyDeltaBatch(
            CoalescedDeltaBatch(
                key: sampleKey,
                firstSeq: 2,
                lastSeq: 2,
                turnId: "t_code",
                textDelta: "继续追加",
                thinkingDelta: "",
                timestampMs: 2_033
            ),
            to: &streamState
        )
        let plan2 = ChatTranscriptProjector.planUpdate(
            previousIds: plan1.orderedIds,
            previousItemsById: plan1.itemsById,
            context: ChatTranscriptProjectionContext(
                stream: streamState,
                sessionState: .running,
                config: ChatTranscriptRenderConfig(),
                expansion: ChatTranscriptExpansionState()
            )
        )
        #expect(plan2.isStructureUnchanged)
        #expect(plan2.reconfiguredIds.count == 1)
        #expect(plan2.reconfiguredIds.first == plan2.orderedIds.last(where: { $0.contains(":prose:") }))
    }
}
