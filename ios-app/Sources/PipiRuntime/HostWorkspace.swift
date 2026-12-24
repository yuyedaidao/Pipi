import Foundation
import Observation
import PipiNetwork
import PipiProtocol
import PipiStorage

public struct WorkspaceError: LocalizedError, Sendable {
    public let errorDescription: String?
    let code: PipiErrorCode?
    init(_ message: String, code: PipiErrorCode? = nil) {
        errorDescription = message
        self.code = code
    }
}

/// 每个加密通道独占请求表、会话和订阅，允许不同主机使用相同 sessionId。
@MainActor @Observable
public final class HostWorkspace {
    public nonisolated let hostId: String
    let transport: any RemoteTransport
    public private(set) var roots: [String] = []
    public private(set) var ready = false
    public internal(set) var reviews: [String: PlannotatorOpenedPayload] = [:]
    public internal(set) var interactions: [Interaction] = []
    @ObservationIgnored var timeouts: [Interaction.ID: Task<Void, Never>] = [:]
    @ObservationIgnored var responding: Set<Interaction.ID> = []
    public private(set) var sessions: [String: SessionStream] = [:]
    public var issue: String?
    @ObservationIgnored var active: SessionStream?
    @ObservationIgnored private var pending: [String: (String?, CheckedContinuation<AckPayload, any Error>)] = [:]

    public init(hostId: String, transport: any RemoteTransport) {
        self.hostId = hostId
        self.transport = transport
    }

    public func stream(_ sessionId: String) -> SessionStream {
        if let current = sessions[sessionId] { return current }
        let stream = SessionStream(key: SessionKey(hostId: hostId, sessionId: sessionId))
        sessions[sessionId] = stream
        return stream
    }

    public func disconnected() {
        active?.requestedFrom = nil
        ready = false
        roots = []
        for (_, reply) in pending.values {
            reply.resume(throwing: PipiNetworkError.transportDisconnected)
        }
        pending.removeAll()
    }

    public func receive(_ frame: InnerEnvelope) async throws {
        switch frame.type {
        case .hostStatus:
            try await connected(frame)
        case .sessionSnapshot:
            try align(frame)
        case .plannotatorOpened:
            let review = try frame.decodePayload(PlannotatorOpenedPayload.self)
            reviews[review.id] = review
        case .plannotatorClosed:
            let closed = try frame.decodePayload(PlannotatorClosedPayload.self)
            reviews[closed.reviewId] = nil
        case .sessionUIRequest:
            try enqueue(frame)
        case .sessionUpdated:
            let summary = try frame.decodePayload(SessionSummary.self)
            guard frame.sessionId == nil || frame.sessionId == summary.sessionId else { return }
            update(summary)
        case .ack, .error:
            try await resolve(frame)
        default:
            break
        }
    }

    private func connected(_ frame: InnerEnvelope) async throws {
        let status = try frame.decodePayload(HostStatusPayload.self)
        guard status.hostId == hostId else { throw WorkspaceError("主机身份不匹配") }
        var unique: Set<String> = []
        roots = status.allowedRoots.filter { $0.hasPrefix("/") && unique.insert($0).inserted }
        ready = true
        issue = nil
        try await transport.send(.makeEmpty(type: .sessionList))
    }

    private func align(_ frame: InnerEnvelope) throws {
        let snapshot = try frame.decodePayload(SessionSnapshotPayload.self)
        let ids = Set(snapshot.sessions.map(\.sessionId))
        for (id, session) in sessions where !ids.contains(id) { session.summary = nil }
        for summary in snapshot.sessions { update(summary) }
        reviews.removeAll()
        for review in snapshot.reviews { reviews[review.id] = review }
        for item in interactions where !ids.contains(item.key.sessionId) { remove(item) }
    }

    private func resolve(_ frame: InnerEnvelope) async throws {
        switch frame.type {
        case .ack:
            let ack = try frame.decodePayload(AckPayload.self)
            guard let (session, reply) = pending[ack.replyTo],
                  session == nil || frame.sessionId == session || frame.sessionId == nil else { return }
            pending[ack.replyTo] = nil
            if session == nil, let id = frame.sessionId, id != ack.data?.objectValue?["sessionId"]?.stringValue {
                reply.resume(throwing: WorkspaceError("创建回执中的会话不匹配"))
            } else {
                reply.resume(returning: ack)
            }
        case .error:
            let error = try frame.decodePayload(ErrorPayload.self)
            if error.code == .snapshotRequired, let active, frame.sessionId == active.key.sessionId {
                if let first = error.details?["earliestSeq"]?.intValue, first > 0 {
                    active.historyExpired(earliest: UInt64(first))
                }
                try await transport.send(.makeEmpty(type: .sessionList))
                return
            }
            if let id = error.replyTo, let (_, reply) = pending.removeValue(forKey: id) {
                reply.resume(throwing: WorkspaceError(error.code.localizedRecoveryHint, code: error.code))
            } else {
                issue = error.code.localizedRecoveryHint
            }
        default: break
        }
    }

    private func update(_ summary: SessionSummary) {
        let session = stream(summary.sessionId)
        session.summary = summary.state == .closed ? nil : summary
        if summary.pendingUIRequestId == nil, summary.state != .waitingUI {
            for item in interactions where item.key == session.key { remove(item) }
        }
    }

    public func create(cwd: String) async throws -> SessionStream {
        guard ready else { throw PipiNetworkError.transportDisconnected }
        guard roots.contains(cwd) else { throw WorkspaceError(PipiErrorCode.cwdNotAllowed.localizedRecoveryHint) }
        let ack = try await request(.make(type: .sessionCreate, payload: SessionCreatePayload(cwd: cwd)))
        guard let id = ack.data?.objectValue?["sessionId"]?.stringValue, !id.isEmpty else {
            throw WorkspaceError("未收到新会话编号，请刷新列表")
        }
        return stream(id)
    }

    public func send(_ text: String, to session: SessionStream) async throws {
        guard session.key.hostId == hostId, session.summary != nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError("请检查会话和指令内容")
        }
        let id = session.key.sessionId
        let frame = try session.running
            ? InnerEnvelope.make(type: .sessionSteer, sessionId: id, payload: SessionSteerPayload(text: text))
            : InnerEnvelope.make(type: .sessionPrompt, sessionId: id, payload: SessionPromptPayload(text: text))
        _ = try await request(frame)
    }

    public func abort(_ session: SessionStream) async throws {
        guard session.key.hostId == hostId, session.running else { return }
        _ = try await request(.makeEmpty(type: .sessionAbort, sessionId: session.key.sessionId))
    }

    // 先登记再发送，避免快速回执早于 send 返回。写入 socket 不能代替宿主机确认。
    func request(_ frame: InnerEnvelope) async throws -> AckPayload {
        guard ready else { throw PipiNetworkError.transportDisconnected }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            pending.removeValue(forKey: frame.id)?.1.resume(throwing: WorkspaceError("主机未确认，请核对会话后重试"))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { reply in
            pending[frame.id] = (frame.sessionId, reply)
            Task {
                guard pending[frame.id] != nil else { return }
                do { try await transport.send(frame) } catch {
                    pending.removeValue(forKey: frame.id)?.1.resume(throwing: error)
                }
            }
        }
    }

    public func open(_ session: SessionStream) async {
        guard session.key.hostId == hostId else { return }
        if let previous = active, previous !== session { await close(previous) }
        active = session
        session.requestedFrom = nil
        await transport.trackActiveSession(sessionId: session.key.sessionId, lastSeq: session.lastSeq)
        guard ready, active === session else { return }
        await attach(session)
    }

    private func attach(_ session: SessionStream) async {
        session.requestedFrom = session.lastSeq
        do {
            try await transport.send(.make(type: .sessionAttach, sessionId: session.key.sessionId,
                                          payload: SessionAttachPayload(lastSeq: session.lastSeq)))
        } catch { issue = error.localizedDescription }
    }

    public func close(_ session: SessionStream) async {
        guard active === session else { return }
        active = nil
        let id = session.key.sessionId
        await transport.untrackActiveSession(sessionId: id)
        guard ready, active !== session else { return }
        do { try await transport.send(.makeEmpty(type: .sessionDetach, sessionId: id)) } catch {
            issue = error.localizedDescription
        }
    }

    public func applyText(_ id: String, events: [SessionEventPayload], joined: String) {
        guard let active, active.key.sessionId == id else { return }
        active.applyText(events, joined: joined)
        if !active.missing { active.requestedFrom = nil }
    }

    public func apply(_ id: String, event: SessionEventPayload) {
        guard let active, active.key.sessionId == id else { return }
        active.apply(event)
        if !active.missing { active.requestedFrom = nil }
    }

    public func checkpoint() async {
        guard let active else { return }
        await transport.trackActiveSession(sessionId: active.key.sessionId, lastSeq: active.lastSeq)
        // pipid 每次最多回放 200 条；仅在游标推进或首次发现缺口时续拉。
        guard ready, self.active === active, active.summary != nil else { return }
        if active.missing, active.requestedFrom != active.lastSeq {
            await attach(active)
        }
    }
}
