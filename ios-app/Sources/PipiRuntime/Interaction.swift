import Foundation
import PipiProtocol
import PipiStorage

public struct Interaction: Identifiable, Sendable, Equatable {
    public struct RequestKey: Hashable, Sendable {
        let session: SessionKey
        let request: String
    }
    public let key: SessionKey
    public let payload: SessionUIRequestPayload
    public let deadline: Date
    public var id: RequestKey { RequestKey(session: key, request: payload.requestId) }
}

extension HostWorkspace {
    func enqueue(_ frame: InnerEnvelope) throws {
        let payload = try frame.decodePayload(SessionUIRequestPayload.self)
        guard let session = frame.sessionId, !payload.requestId.isEmpty,
              ["confirm", "select", "input"].contains(payload.kind) else {
            throw WorkspaceError("交互类型或会话无效")
        }
        let deadline = Date(timeIntervalSince1970: (Double(frame.timestampMs) + Double(payload.timeoutMs)) / 1000)
        let item = Interaction(key: stream(session).key, payload: payload, deadline: deadline)
        guard !interactions.contains(where: { $0.id == item.id }) else { return }
        interactions.append(item)
        timeouts[item.id] = Task { [weak self] in
            while deadline > .now {
                do { try await Task.sleep(for: .seconds(min(3600, deadline.timeIntervalSinceNow))) } catch { return }
            }
            await self?.expire(item)
        }
    }

    func remove(_ item: Interaction) {
        interactions.removeAll { $0 == item }
        timeouts.removeValue(forKey: item.id)?.cancel()
    }

    private func expire(_ item: Interaction) async {
        guard interactions.contains(item), !responding.contains(item.id) else { return }
        remove(item)
        issue = "交互请求已超时"
        // Pi 在等待扩展回复，在线时也要明确通知它取消。
        if ready {
            do { try await respond(item, value: nil) } catch { issue = "交互已超时，未能确认取消" }
        }
    }

    public func answer(_ item: Interaction, value: JSONValue?) async throws {
        guard item.key.hostId == hostId, interactions.contains(item), item.deadline > .now,
              !responding.contains(item.id) else {
            throw WorkspaceError(PipiErrorCode.uiRequestExpired.localizedRecoveryHint)
        }
        if let value {
            switch (item.payload.kind, value) {
            case ("confirm", .bool), ("input", .string): break
            case ("select", .string(let id)) where item.payload.options.contains(where: { $0.id == id }): break
            default: throw WorkspaceError("回复与当前请求不匹配")
            }
        }
        responding.insert(item.id)
        defer { responding.remove(item.id) }
        do {
            try await respond(item, value: value)
            remove(item)
        } catch {
            if item.deadline <= .now || (error as? WorkspaceError)?.code == .uiRequestExpired { remove(item) }
            throw error
        }
    }

    private func respond(_ item: Interaction, value: JSONValue?) async throws {
        let payload = SessionUIResponsePayload(requestId: item.payload.requestId, cancelled: value == nil,
                                               value: value ?? .null)
        _ = try await request(.make(type: .sessionUIResponse, sessionId: item.key.sessionId, payload: payload))
    }
}
