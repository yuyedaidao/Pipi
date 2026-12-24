import Foundation
import PipiNetwork
import PipiProtocol
@testable import PipiRuntime
import PipiStorage
import Testing

@MainActor
private final class Link: RemoteTransport {
    nonisolated let events = AsyncStream<TransportEvent> { $0.finish() }
    var sent: [InnerEnvelope] = []
    var tracked: [String: UInt64] = [:]
    var reject: PipiErrorCode?
    lazy var host = HostWorkspace(hostId: name, transport: self)
    let name: String

    init(_ name: String = "studio") { self.name = name }

    func start() async {}
    func stop() async {}
    func reconnectNow() async {}
    func currentState() async -> TransportConnectionState { .connected }
    func trackActiveSession(sessionId: String, lastSeq: UInt64) async { tracked[sessionId] = lastSeq }
    func untrackActiveSession(sessionId: String) async { tracked[sessionId] = nil }

    func connect() async throws {
        let status = HostStatusPayload(hostId: name, hostName: name, allowedRoots: ["/alpha", "/alpha", ""],
                                       providers: ["pi-rpc"], plannotatorAvailable: true, sleepPrevented: false)
        try await host.receive(.make(type: .hostStatus, payload: status))
    }

    func update(_ state: SessionState, latest: UInt64 = 0) async throws {
        let summary = SessionSummary(sessionId: "s", provider: "pi-rpc", source: .rpc, mode: .normal,
                                     cwd: "/alpha", worktreePath: nil, projectName: "alpha", title: "",
                                     state: state, latestSeq: latest, pendingReviewId: nil,
                                     pendingUIRequestId: nil, updatedAt: 1)
        try await host.receive(.make(type: .sessionUpdated, sessionId: "s", payload: summary))
    }

    func send(_ frame: InnerEnvelope) async throws {
        sent.append(frame)
        if let reject {
            let error = ErrorPayload(replyTo: frame.id, code: reject, message: "rejected")
            try await host.receive(.make(type: .error, sessionId: frame.sessionId, payload: error))
        } else if frame.type != .sessionList {
            try await host.receive(.make(type: .ack, payload: AckPayload(replyTo: "unrelated")))
            let ack = AckPayload(replyTo: frame.id, data: .object(["sessionId": .string("s")]))
            try await host.receive(.make(type: .ack, sessionId: frame.sessionId ?? "s", payload: ack))
        }
    }
}

@MainActor
struct RuntimeTests {
    @Test("只有在线白名单可创建，同一主机回执确认，运行中插话和中止")
    func commands() async throws {
        let link = Link()
        let host = link.host
        await #expect(throws: PipiNetworkError.self) { try await host.create(cwd: "/alpha") }
        try await link.connect()
        #expect(link.sent.map(\.type) == [.sessionList])
        #expect(host.roots == ["/alpha"])
        await #expect(throws: WorkspaceError.self) { try await host.create(cwd: "/other") }
        link.reject = .piStartFailed
        await #expect(throws: WorkspaceError.self) { try await host.create(cwd: "/alpha") }
        link.reject = nil
        let stream = try await host.create(cwd: "/alpha")
        #expect(stream.key == SessionKey(hostId: link.name, sessionId: "s"))
        try await link.update(.idle)
        await host.open(stream)
        try await host.send("first", to: stream)
        try await link.update(.running)
        try await host.send("second", to: stream)
        try await host.abort(stream)
        #expect(link.sent.suffix(3).map(\.type) == [.sessionPrompt, .sessionSteer, .sessionAbort])
        link.reject = .sessionBusy
        await #expect(throws: WorkspaceError.self) { try await host.send("retry", to: stream) }
        host.disconnected()
        #expect(!host.ready && host.roots.isEmpty)
    }

    @Test("补帧只登记已连续应用的序号；重复、乱序、切换、关闭和迟到帧")
    func replay() async throws {
        let link = Link()
        try await link.connect()
        let host = link.host
        try await link.update(.idle)
        let stream = host.stream("s")
        await host.open(stream)
        func delta(_ seq: UInt64, _ text: String) {
            host.apply("s", event: .init(seq: seq, kind: "text_delta", data: .object(["delta": .string(text)])))
        }
        delta(1, "A")
        delta(3, "C")
        delta(1, "A")
        await host.checkpoint()
        #expect(link.tracked == ["s": 1])
        let attach = try #require(link.sent.last)
        #expect(try attach.decodePayload(SessionAttachPayload.self).lastSeq == 1)
        let count = link.sent.count
        await host.checkpoint()
        #expect(link.sent.count == count)
        let overlap = ["A", "B", "C"].enumerated().map { index, text in
            SessionEventPayload(seq: UInt64(index + 1), kind: "text_delta", data: .object(["delta": .string(text)]))
        }
        host.applyText("s", events: overlap, joined: "ABC")
        delta(3, "C")
        await host.checkpoint()
        #expect(link.tracked == ["s": 3])
        #expect(stream.messages.map(\.text) == ["ABC"])
        host.disconnected()
        try await link.connect()
        try await link.update(.running, latest: 250)
        await host.checkpoint()
        #expect(link.tracked["s"] == 3)
        let expired = ErrorPayload(code: .snapshotRequired, message: "", details: ["earliestSeq": .int(10)])
        try await host.receive(.make(type: .error, sessionId: "s", payload: expired))
        #expect(link.sent.last?.type == .sessionList)
        for seq: UInt64 in 10...209 { delta(seq, "x") }
        await host.checkpoint()
        #expect(try link.sent.last?.decodePayload(SessionAttachPayload.self).lastSeq == 209)
        #expect(stream.messages.last?.text.count == 200)
        let second = host.stream("new")
        await host.open(second)
        delta(210, "late")
        await host.close(stream)
        #expect(link.tracked == ["new": 0])
        await host.close(second)
        #expect(link.tracked.isEmpty && stream.lastSeq == 209)
        #expect(link.sent.last?.type == .sessionDetach)
    }

    @Test("从连续文本切到工具、思考和下一轮时，不跨消息合并")
    func boundaries() async throws {
        let link = Link()
        try await link.connect()
        try await link.update(.running)
        let stream = link.host.stream("s")
        await link.host.open(stream)
        let events: [SessionEventPayload] = [
            .init(seq: 1, kind: "text_delta", data: .object(["delta": .string("A")])),
            .init(seq: 2, kind: "text_delta", data: .object(["delta": .string("B")]))
        ]
        link.host.applyText("s", events: events, joined: "AB")
        link.host.applyText("s", events: events, joined: "AB")
        for (index, kind) in ["tool_start", "tool_output", "tool_end", "thinking_delta", "turn_end", "text_delta"].enumerated() {
            let value: JSONValue = .object(["toolCallId": .string("tool"), "ok": .bool(true),
                                            "delta": .string("C"), "chunk": .string("out")])
            link.host.apply("s", event: .init(seq: UInt64(index + 3), kind: kind, data: value))
        }
        #expect(stream.messages.map(\.kind) == [.reply, .tool, .thinking, .reply])
        #expect(stream.messages.first?.text == "AB")
        #expect(stream.messages.first(where: { $0.kind == .tool })?.succeeded == true)
        #expect(stream.lastSeq == 8)
    }

    @Test("两个主机的同名会话、独立/关联待审和快照相互隔离")
    func hosts() async throws {
        let first = Link("mac")
        let second = Link("linux")
        for link in [first, second] {
            try await link.connect()
            try await link.update(.idle)
            let item = PlannotatorOpenedPayload(reviewId: "review", mode: .plan, title: "", target: "",
                                                sessionId: link === first ? nil : "s", openedAt: 0)
            try await link.host.receive(.make(type: .plannotatorOpened, payload: item))
        }
        #expect(first.host.reviews["review"]?.isStandalone == true)
        #expect(second.host.reviews["review"]?.isStandalone == false)
        let closed = PlannotatorClosedPayload(reviewId: "review", sessionId: nil, closedAt: 1)
        try await first.host.receive(.make(type: .plannotatorClosed, payload: closed))
        let empty = SessionSnapshotPayload(sessions: [], reviews: [])
        try await first.host.receive(.make(type: .sessionSnapshot, payload: empty))
        #expect(first.host.reviews.isEmpty && first.host.sessions["s"]?.summary == nil)
        #expect(second.host.reviews.count == 1 && second.host.sessions["s"]?.summary != nil)
    }

    @Test("阻塞交互绑定原主机、会话和请求，拒绝无效选项，确认、取消和超时均正确回传")
    func interactions() async throws {
        let link = Link()
        let other = Link("another")
        try await link.connect()
        try await other.connect()
        for (kind, answer) in [("confirm", JSONValue.bool(false)), ("input", .string("a")),
                               ("select", .string("x")), ("input", nil), ("timeout", nil)] {
            let payload = SessionUIRequestPayload(requestId: kind, kind: kind == "timeout" ? "confirm" : kind,
                                                  title: "title", message: "", options: [.init(id: "x", label: "X")],
                                                  timeoutMs: kind == "timeout" ? 0 : 5000)
            let frame = try InnerEnvelope.make(type: .sessionUIRequest, sessionId: "s", payload: payload)
            try await link.host.receive(frame)
            if kind == "timeout" {
                try await Task.sleep(for: .milliseconds(80))
            } else {
                try await link.host.receive(frame)
                #expect(link.host.interactions.count == 1)
                let item = try #require(link.host.interactions.first)
                await #expect(throws: WorkspaceError.self) { try await other.host.answer(item, value: answer) }
                if kind == "select" {
                    await #expect(throws: WorkspaceError.self) { try await link.host.answer(item, value: .string("y")) }
                }
                try await link.host.answer(item, value: answer)
            }
            #expect(link.host.interactions.isEmpty)
            let reply = try #require(link.sent.last)
            #expect(reply.type == .sessionUIResponse && reply.sessionId == "s")
            let value = try reply.decodePayload(SessionUIResponsePayload.self)
            #expect(value.requestId == kind && value.cancelled == (answer == nil))
            #expect(value.value == (answer ?? .null))
        }
        #expect(other.sent.count == 1)
    }
}
