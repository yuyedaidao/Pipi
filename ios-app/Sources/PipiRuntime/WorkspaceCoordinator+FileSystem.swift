import Foundation
import PipiNetwork
import PipiProtocol

extension WorkspaceCoordinator {
    // MARK: - 远程目录浏览（M3-02 `fs.list_dir` -> `ack.data`）

    /// 浏览目标在线主机 `allowed_roots` 白名单内的子目录列表。
    public func listDirectory(hostId: String, path: String) async throws -> FsListDirResponse {
        guard let transport = transportsByHostId[hostId] else {
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
        }

        let maxAttempts = 2
        for attempt in 1 ... maxAttempts {
            try await waitForHostConnectedIfNeeded(hostId: hostId, transport: transport)
            let envelope = try InnerEnvelope.make(
                type: .fsListDir,
                payload: FsListDirPayload(path: path)
            )
            do {
                let reply = try await sendAndAwaitReply(
                    hostId: hostId,
                    envelope: envelope,
                    action: "浏览远程目录"
                )
                let ack = try reply.decodePayload(AckPayload.self)
                guard let dataValue = ack.data else {
                    throw WorkspaceCoordinatorError.invalidAck("fs.list_dir ack 缺少 data")
                }
                let rawData = try JSONEncoder().encode(dataValue)
                return try JSONDecoder().decode(FsListDirResponse.self, from: rawData)
            } catch WorkspaceCoordinatorError.hostDisconnected where attempt < maxAttempts {
                let current = await transport.currentState()
                if case .hostOffline = current {
                    throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
                }
                if case .unauthorized = current {
                    throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
                }
            }
        }
        throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
    }
}
