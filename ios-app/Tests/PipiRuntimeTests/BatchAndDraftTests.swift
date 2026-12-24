import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

@Test("33ms 批量消费，两个并发会话均保序且不丢尾帧")
func batches() async throws {
    let source = AsyncStream.makeStream(of: TransportEvent.self)
    let coalescer = DeltaCoalescer()
    async let consume: Void = coalescer.consume(source.stream)
    try await withThrowingTaskGroup(of: Void.self) { group in
        for id in ["s", "t"] {
            group.addTask {
                for seq: UInt64 in 1...500 {
                    let event = SessionEventPayload(seq: seq, kind: id == "s" ? "text_delta" : "thinking_delta",
                                                    data: .object(["delta": .string(String(seq))]))
                    let frame = try InnerEnvelope.make(type: .sessionEvent, sessionId: id, payload: event)
                    source.continuation.yield(.innerMessage(frame))
                }
            }
        }
        try await group.waitForAll()
    }
    source.continuation.finish()
    var frames: [String: [UInt64]] = [:]
    var count = 0
    for await batch in coalescer.batches {
        count += 1
        for case .text(let id, let events, let text) in batch {
            #expect(text == events.map { String($0.seq) }.joined())
            frames[id, default: []].append(contentsOf: events.map(\.seq))
        }
    }
    _ = await consume
    #expect((1..<1000).contains(count))
    #expect(frames["s"] == Array(1...500))
    #expect(frames["s"] == frames["t"])
}

@Test("300ms 草稿防抖、后台立即保存、跨主机与跨会话恢复、清空后旧写入不复活")
func drafts() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = DraftStore(directory: dir)
    let first = SessionKey(hostId: "mac", sessionId: "s")
    let second = SessionKey(hostId: "linux", sessionId: "s")
    let third = SessionKey(hostId: "mac", sessionId: "../other")
    let old = Task { try await store.edit("a", for: first) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await store.load().isEmpty)
    try await store.edit("ab", for: first)
    try await old.value
    #expect(try await store.load() == [first: "ab"])
    try await store.edit("offline", for: second, immediately: true)
    try await store.edit("third", for: third, immediately: true)
    let restored = DraftStore(directory: dir)
    #expect(try await restored.load() == [first: "ab", second: "offline", third: "third"])
    #expect(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    try await restored.edit("", for: first, immediately: true)
    #expect(try await restored.load().count == 2)
    let pending = Task { try await restored.edit("unsent", for: second) }
    try await Task.sleep(for: .milliseconds(50))
    try await restored.clear()
    try await pending.value
    #expect(try await DraftStore(directory: dir).load().isEmpty)
}
