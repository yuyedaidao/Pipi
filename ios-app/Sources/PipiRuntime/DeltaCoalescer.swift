import Foundation
import PipiNetwork
import PipiProtocol

/// 每台主机只有一个消费循环。控制帧和增量共用队列，避免结束帧越过尾部文字。
public actor DeltaCoalescer {
    public enum Item: Sendable {
        case transport(TransportEvent)
        case delta(String, SessionEventPayload)
        case text(String, [SessionEventPayload], String)
    }

    private var pending: [Item] = []
    private var fragments: [SessionEventPayload] = []
    private var fragmentSession = ""
    private var epoch: TransportEvent?
    private var timer: Task<Void, Never>?
    private let output: AsyncStream<[Item]>.Continuation
    public nonisolated let batches: AsyncStream<[Item]>

    public init() {
        (batches, output) = AsyncStream.makeStream()
    }

    public func consume(_ events: AsyncStream<TransportEvent>) async {
        defer {
            timer?.cancel()
            flush()
            output.finish()
        }
        for await event in events {
            if Task.isCancelled { break }
            switch event {
            case .epochUpdated:
                epoch = event
            case .innerMessage(let frame) where frame.type == .sessionEvent:
                if let session = frame.sessionId, let value = try? frame.decodePayload(SessionEventPayload.self) {
                    append(value, session: session)
                } else {
                    finishText()
                    pending.append(.transport(event))
                }
            default:
                finishText()
                pending.append(.transport(event))
            }
            if timer == nil {
                timer = Task {
                    do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                    flush()
                }
            }
        }
    }

    private func append(_ value: SessionEventPayload, session: String) {
        if let last = fragments.last, fragmentSession != session || value.kind != last.kind ||
            last.turnId != value.turnId || value.seq == 0 || last.seq != value.seq - 1 {
            finishText()
        }
        if value.kind == "text_delta" || value.kind == "thinking_delta" {
            fragmentSession = session
            fragments.append(value)
        } else {
            pending.append(.delta(session, value))
        }
    }

    private func finishText() {
        guard !fragments.isEmpty else { return }
        let text = fragments.compactMap { $0.data.objectValue?["delta"]?.stringValue }.joined()
        pending.append(.text(fragmentSession, fragments, text))
        fragments = []
    }

    private func flush() {
        finishText()
        timer = nil
        if let epoch {
            pending.append(.transport(epoch))
            self.epoch = nil
        }
        guard !pending.isEmpty else { return }
        output.yield(pending)
        pending = []
    }
}
