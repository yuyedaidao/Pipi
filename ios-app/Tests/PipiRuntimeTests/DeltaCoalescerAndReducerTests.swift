import Foundation
import PipiProtocol
import PipiRuntime
import Testing

@Suite("PipiRuntime 33ms 合帧与会话流状态机测试")
struct DeltaCoalescerAndReducerTests {
    @Test("DeltaCoalescer 33ms 合帧不丢字且在结构事件前保序刷出")
    func coalescerBatchingAndOrdering() async throws {
        let key = SessionKey(hostId: "host-1", sessionId: "sess-1")
        let coalescer = DeltaCoalescer(interval: .milliseconds(33))

        for idx in 1 ... 20 {
            let payload = SessionEventPayload(
                seq: UInt64(idx),
                kind: "text_delta",
                turnId: "turn_01",
                data: .object(["delta": .string("c\(idx)-")])
            )
            await coalescer.push(key: key, payload: payload, timestampMs: Int64(1000 + idx))
        }
        await pushSampleToolAndTailEvents(to: coalescer, key: key)
        await coalescer.finish()

        var updates: [CoalescedSessionUpdate] = []
        for await update in coalescer.updates {
            updates.append(update)
        }
        #expect(updates.count < 10)

        var state = SessionStreamState(key: key)
        for update in updates {
            switch update {
            case let .deltaBatch(batch):
                #expect(SessionStreamReducer.applyDeltaBatch(batch, to: &state) == .applied(lastSeq: batch.lastSeq))
            case let .event(_, payload, timestampMs):
                #expect(
                    SessionStreamReducer.applyEvent(payload, timestampMs: timestampMs, to: &state)
                        == .applied(lastSeq: payload.seq)
                )
            }
        }

        let expectedPrefix = (1 ... 20).map { "c\($0)-" }.joined()
        #expect(state.lastAppliedSeq == 25)
        #expect(state.messages.count == 1)
        let assistant = try #require(state.messages.first)
        #expect(assistant.text == expectedPrefix + "done")
        #expect(assistant.tools.count == 1)
        #expect(assistant.tools[0].status == .succeeded)
        #expect(assistant.tools[0].output == "PASS\n")
        #expect(assistant.tools[0].durationMs == 120)
        #expect(!assistant.isStreaming)
    }

    private func pushSampleToolAndTailEvents(to coalescer: DeltaCoalescer, key: SessionKey) async {
        let trailingPayloads: [SessionEventPayload] = [
            SessionEventPayload(
                seq: 21, kind: "tool_start", turnId: "turn_01",
                data: .object(["toolCallId": .string("t1"), "name": .string("bash"), "summary": .string("go test")])
            ),
            SessionEventPayload(
                seq: 22, kind: "tool_output", turnId: "turn_01",
                data: .object(["toolCallId": .string("t1"), "chunk": .string("PASS\n")])
            ),
            SessionEventPayload(
                seq: 23, kind: "tool_end", turnId: "turn_01",
                data: .object(["toolCallId": .string("t1"), "ok": .bool(true), "durationMs": .int(120)])
            ),
            SessionEventPayload(
                seq: 24, kind: "text_delta", turnId: "turn_01",
                data: .object(["delta": .string("done")])
            ),
            SessionEventPayload(
                seq: 25, kind: "turn_end", turnId: "turn_01",
                data: .object(["stopReason": .string("end_turn")])
            ),
        ]
        for payload in trailingPayloads {
            await coalescer.push(key: key, payload: payload, timestampMs: Int64(1000 + payload.seq))
        }
    }

    @Test("SessionStreamReducer 拒绝重复序号、识别缺口并支持 SNAPSHOT_REQUIRED 对齐")
    func reducerDeduplicationGapAndSnapshotAlignment() {
        let key = SessionKey(hostId: "host-1", sessionId: "sess-gap")
        var state = SessionStreamState(key: key)

        let ev1 = SessionEventPayload(
            seq: 1,
            kind: "user_message",
            data: .object(["text": .string("hello"), "delivery": .string("prompt")])
        )
        #expect(SessionStreamReducer.applyEvent(ev1, timestampMs: 100, to: &state) == .applied(lastSeq: 1))

        // 重复序号直接忽略
        #expect(SessionStreamReducer.applyEvent(ev1, timestampMs: 101, to: &state) == .duplicate(seq: 1))
        #expect(state.messages.count == 1)

        // 跳号 1 -> 4：报告缺口且不推进 lastAppliedSeq
        let ev4 = SessionEventPayload(
            seq: 4,
            kind: "text_delta",
            data: .object(["delta": .string("future")])
        )
        #expect(
            SessionStreamReducer.applyEvent(ev4, timestampMs: 104, to: &state)
                == .gapDetected(expectedSeq: 2, receivedSeq: 4)
        )
        #expect(state.lastAppliedSeq == 1)
        #expect(state.hasSeqGap)

        // 收到 SNAPSHOT_REQUIRED(earliestSeq: 10) 对齐后可无缝继续接收 seq 10
        SessionStreamReducer.applySnapshotRequired(earliestSeq: 10, to: &state)
        #expect(state.lastAppliedSeq == 9)
        #expect(!state.hasSeqGap)
        #expect(state.snapshotNotice != nil)

        let ev10 = SessionEventPayload(
            seq: 10,
            kind: "text_delta",
            data: .object(["delta": .string("synced")])
        )
        #expect(SessionStreamReducer.applyEvent(ev10, timestampMs: 110, to: &state) == .applied(lastSeq: 10))
        #expect(state.messages.last?.text == "synced")
    }

    @Test("ChatMessageItem 围栏代码块预解析支持语言标注与流式未闭合围栏")
    func fencedCodeSegmentParsing() {
        let sample = """
        审计结果如下：
        ```swift
        actor Guard {}
        ```
        接下来继续流式输出：
        ```go
        fmt.Println("hi")
        """
        let segments = ChatMessageItem.parseSegments(from: sample, messageId: "m1")
        #expect(segments.count == 4)
        guard case let .prose(_, firstProse) = segments[0],
              case let .code(_, swiftLang, swiftCode) = segments[1],
              case let .prose(_, secondProse) = segments[2],
              case let .code(_, goLang, goCode) = segments[3]
        else {
            Issue.record("unexpected segment sequence: \(segments)")
            return
        }
        #expect(firstProse == "审计结果如下：")
        #expect(swiftLang == "swift")
        #expect(swiftCode == "actor Guard {}")
        #expect(secondProse == "接下来继续流式输出：")
        #expect(goLang == "go")
        #expect(goCode == "fmt.Println(\"hi\")")
    }
}
