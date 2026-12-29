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

    @Test("DeltaCoalescer 与 SessionStreamReducer 严格保序交错时间线，并仅对连续 2+ 工具做步骤聚合")
    func interleavedTimelineOrderAndToolGrouping() async throws {
        let key = SessionKey(hostId: "host-1", sessionId: "sess-interleave")
        let coalescer = DeltaCoalescer(interval: .milliseconds(33))

        let events: [SessionEventPayload] = [
            SessionEventPayload(seq: 1, kind: "thinking_delta", turnId: "t1", data: .object(["delta": .string("先查代码")])),
            SessionEventPayload(seq: 2, kind: "text_delta", turnId: "t1", data: .object(["delta": .string("开始排查。")])),
            SessionEventPayload(
                seq: 3, kind: "tool_start", turnId: "t1",
                data: .object(["toolCallId": .string("c1"), "name": .string("read"), "summary": .string("a.swift")])
            ),
            SessionEventPayload(
                seq: 4, kind: "tool_end", turnId: "t1",
                data: .object(["toolCallId": .string("c1"), "ok": .bool(true), "durationMs": .int(20)])
            ),
            SessionEventPayload(
                seq: 5, kind: "tool_start", turnId: "t1",
                data: .object(["toolCallId": .string("c2"), "name": .string("bash"), "summary": .string("swift test")])
            ),
            SessionEventPayload(
                seq: 6, kind: "tool_end", turnId: "t1",
                data: .object(["toolCallId": .string("c2"), "ok": .bool(true), "durationMs": .int(80)])
            ),
            SessionEventPayload(seq: 7, kind: "thinking_delta", turnId: "t1", data: .object(["delta": .string("整理结论")])),
            SessionEventPayload(seq: 8, kind: "text_delta", turnId: "t1", data: .object(["delta": .string("## 完成\n\n一切正常。")])),
            SessionEventPayload(
                seq: 9, kind: "tool_start", turnId: "t1",
                data: .object(["toolCallId": .string("c3"), "name": .string("grep"), "summary": .string("TODO")])
            ),
            SessionEventPayload(
                seq: 10, kind: "tool_end", turnId: "t1",
                data: .object(["toolCallId": .string("c3"), "ok": .bool(true), "durationMs": .int(15)])
            ),
            SessionEventPayload(seq: 11, kind: "turn_end", turnId: "t1", data: .object(["stopReason": .string("end_turn")])),
        ]

        for event in events {
            await coalescer.push(key: key, payload: event, timestampMs: Int64(2000 + event.seq))
        }
        await coalescer.finish()

        var state = SessionStreamState(key: key)
        for await update in coalescer.updates {
            switch update {
            case let .deltaBatch(batch):
                SessionStreamReducer.applyDeltaBatch(batch, to: &state)
            case let .event(_, payload, timestampMs):
                SessionStreamReducer.applyEvent(payload, timestampMs: timestampMs, to: &state)
            }
        }

        let msg = try #require(state.messages.first)
        #expect(!msg.isStreaming)
        // renderEntries 应按精确时间线输出：思考 -> 正文 -> 2步工具组 -> 二次思考 -> 结论正文 -> 单个工具
        #expect(msg.renderEntries.count == 6)

        guard case let .thinking(_, th1, th1Streaming) = msg.renderEntries[0],
              case let .markdown(_, raw1, _) = msg.renderEntries[1],
              case let .toolGroup(_, groupTools) = msg.renderEntries[2],
              case let .thinking(_, th2, th2Streaming) = msg.renderEntries[3],
              case let .markdown(_, raw2, md2Blocks) = msg.renderEntries[4],
              case let .singleTool(lastTool) = msg.renderEntries[5]
        else {
            Issue.record("交错 renderEntries 顺序不符: \(msg.renderEntries)")
            return
        }

        #expect(th1 == "先查代码")
        #expect(!th1Streaming)
        #expect(raw1 == "开始排查。")
        #expect(groupTools.map(\.id) == ["c1", "c2"])
        #expect(th2 == "整理结论")
        #expect(!th2Streaming)
        #expect(raw2.contains("## 完成"))
        #expect(md2Blocks.count == 2)
        #expect(lastTool.id == "c3")
        #expect(msg.copyableResponseText == "开始排查。\n\n## 完成\n\n一切正常。")
    }
}
