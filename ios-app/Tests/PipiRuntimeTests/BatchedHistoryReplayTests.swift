import Foundation
import PipiProtocol
import PipiRuntime
import Testing

@Suite("首次批量 session.events_page 回放与压缩游标测试")
struct BatchedHistoryReplayTests {
    @Test("运行中会话首次收到批量压缩页时保留流式态与原始 earliestSeq，后续实时事件无缝衔接")
    func initialBatchedPagePreservesRunningStreamAndCompactedCursor() throws {
        let key = SessionKey(hostId: "host-batch", sessionId: "sess-batch")
        var state = SessionStreamState(key: key, isAttached: true)

        // 模拟服务端将 seq 10..20 合并为 seq 20 的 text_delta，earliestSeq 为原始最小 seq 10，
        // 且会话仍在运行中（末尾有进行中的工具调用，未收到 turn_end）。
        let initialPage = SessionEventsPagePayload(
            events: [
                SessionEventPayload(
                    seq: 20,
                    kind: "text_delta",
                    turnId: "t1",
                    timestampMs: 1010,
                    data: .object(["delta": .string("正在排查问题")])
                ),
                SessionEventPayload(
                    seq: 21,
                    kind: "tool_start",
                    turnId: "t1",
                    timestampMs: 1021,
                    data: .object([
                        "toolCallId": .string("call_live"),
                        "name": .string("bash"),
                        "summary": .string("go test ./..."),
                    ])
                ),
            ],
            hasMore: true,
            earliestSeq: 10
        )

        SessionStreamReducer.prependHistoryPage(initialPage, fallbackTimestampMs: 1000, to: &state)

        #expect(state.earliestLoadedSeq == 10)
        #expect(state.lastAppliedSeq == 21)
        #expect(state.hasMoreHistory)
        #expect(state.prependGeneration == 0)
        #expect(!state.isInitialSyncing)
        #expect(state.hasCompletedInitialSync)

        let runningMsg = try #require(state.messages.first)
        #expect(runningMsg.isStreaming)
        #expect(runningMsg.tools.first?.status == .running)

        // 紧接着抵达 seq 22（tool_end）与 seq 23（turn_end），应无缺口直接追加到同一气泡。
        let endOutcome = SessionStreamReducer.applyEvent(
            SessionEventPayload(
                seq: 22,
                kind: "tool_end",
                turnId: "t1",
                data: .object([
                    "toolCallId": .string("call_live"),
                    "ok": .bool(true),
                    "durationMs": .int(180),
                    "preview": .string("PASS"),
                ])
            ),
            timestampMs: 1200,
            to: &state
        )
        #expect(endOutcome == .applied(lastSeq: 22))
        SessionStreamReducer.applyEvent(
            SessionEventPayload(
                seq: 23,
                kind: "turn_end",
                turnId: "t1",
                data: .object(["stopReason": .string("end_turn")])
            ),
            timestampMs: 1210,
            to: &state
        )

        #expect(state.messages.count == 1)
        #expect(state.messages[0].isStreaming == false)
        #expect(state.messages[0].tools.first?.status == .succeeded)
        #expect(state.messages[0].tools.first?.durationMs == 180)
    }
}
