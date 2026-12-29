import Foundation
import PipiProtocol

/// 合并后的高频文本/思考增量批次（保证连续序号 `[firstSeq...lastSeq]` 与严格顺序）。
public struct CoalescedDeltaBatch: Sendable, Equatable {
    public let key: SessionKey
    public let firstSeq: UInt64
    public let lastSeq: UInt64
    public let turnId: String?
    public let textDelta: String
    public let thinkingDelta: String
    public let timestampMs: Int64

    public init(
        key: SessionKey,
        firstSeq: UInt64,
        lastSeq: UInt64,
        turnId: String?,
        textDelta: String,
        thinkingDelta: String,
        timestampMs: Int64
    ) {
        self.key = key
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.turnId = turnId
        self.textDelta = textDelta
        self.thinkingDelta = thinkingDelta
        self.timestampMs = timestampMs
    }
}

/// 经 `DeltaCoalescer` 节流并严格保序输出给状态机的会话更新单元。
public enum CoalescedSessionUpdate: Sendable, Equatable {
    case deltaBatch(CoalescedDeltaBatch)
    case event(key: SessionKey, payload: SessionEventPayload, timestampMs: Int64)
}

/// 后台 33ms 节流合帧引擎（`docs/ios-design.md §3.3`）。
///
/// 设计要点：
/// 1. 仅对连续序号（`seq == buffer.lastSeq + 1`）的 `text_delta` / `thinking_delta` 做 33ms 窗口合并；
/// 2. 遇到任意非增量事件（`tool_start`、`tool_end`、`turn_end`、`user_message`、`agent_error` 等）、
///    `turnId` 切换或非连续序号（重复/缺口）时，先同步刷出已缓冲增量再按原顺序投递该事件，
///    确保单一 `AsyncStream` 严格 FIFO，彻底杜绝丢字与乱序。
public actor DeltaCoalescer {
    private struct PendingBuffer {
        var firstSeq: UInt64
        var lastSeq: UInt64
        var turnId: String?
        var isThinking: Bool
        var textDelta: String
        var thinkingDelta: String
        var timestampMs: Int64
    }

    public nonisolated let updates: AsyncStream<CoalescedSessionUpdate>

    private let interval: Duration
    private let continuation: AsyncStream<CoalescedSessionUpdate>.Continuation
    private var buffers: [SessionKey: PendingBuffer] = [:]
    private var insertionOrder: [SessionKey] = []
    private var flushTask: Task<Void, Never>?

    public init(interval: Duration = .milliseconds(33)) {
        self.interval = interval
        let pair = AsyncStream.makeStream(of: CoalescedSessionUpdate.self)
        updates = pair.stream
        continuation = pair.continuation
    }

    deinit {
        flushTask?.cancel()
        continuation.finish()
    }

    private struct DeltaInput {
        let key: SessionKey
        let seq: UInt64
        let turnId: String?
        let isThinking: Bool
        let delta: String
        let timestampMs: Int64
    }

    /// 推入一条原始 `session.event`；高频连续增量按 33ms 合并，结构化事件立即刷出屏障并保序投递。
    public func push(key: SessionKey, payload: SessionEventPayload, timestampMs: Int64) {
        if payload.kind == "text_delta" || payload.kind == "thinking_delta" {
            let delta = payload.data.objectValue?["delta"]?.stringValue ?? ""
            guard !delta.isEmpty else {
                flush(for: key)
                continuation.yield(.event(key: key, payload: payload, timestampMs: timestampMs))
                return
            }
            enqueueDelta(
                DeltaInput(
                    key: key,
                    seq: payload.seq,
                    turnId: payload.turnId,
                    isThinking: payload.kind == "thinking_delta",
                    delta: delta,
                    timestampMs: timestampMs
                )
            )
            return
        }

        flush(for: key)
        continuation.yield(.event(key: key, payload: payload, timestampMs: timestampMs))
    }

    /// 立即刷出指定会话的待合并增量（用于切换/退出会话或遇到控制屏障）。
    public func flush(for key: SessionKey) {
        guard let buffer = buffers.removeValue(forKey: key) else { return }
        insertionOrder.removeAll { $0 == key }
        yieldBuffer(buffer, for: key)
        if buffers.isEmpty {
            flushTask?.cancel()
            flushTask = nil
        }
    }

    /// 立即刷出全部会话的待合并增量。
    public func flushAll() {
        flushTask?.cancel()
        flushTask = nil
        let keys = insertionOrder
        insertionOrder.removeAll(keepingCapacity: true)
        for key in keys {
            if let buffer = buffers.removeValue(forKey: key) {
                yieldBuffer(buffer, for: key)
            }
        }
    }

    /// 丢弃指定会话未刷出的增量（例如主机解绑清理）。
    public func discard(for key: SessionKey) {
        buffers.removeValue(forKey: key)
        insertionOrder.removeAll { $0 == key }
        if buffers.isEmpty {
            flushTask?.cancel()
            flushTask = nil
        }
    }

    /// 结束输出流（用于优雅停机与单测收尾）。
    public func finish() {
        flushAll()
        continuation.finish()
    }

    private func enqueueDelta(_ input: DeltaInput) {
        if var existing = buffers[input.key] {
            let isContiguous = existing.lastSeq > 0 && input.seq == existing.lastSeq + 1
            let isSameTurn = existing.turnId == input.turnId
            let isSameKind = existing.isThinking == input.isThinking
            if isContiguous, isSameTurn, isSameKind {
                existing.lastSeq = input.seq
                existing.timestampMs = input.timestampMs
                if input.isThinking {
                    existing.thinkingDelta.append(input.delta)
                } else {
                    existing.textDelta.append(input.delta)
                }
                buffers[input.key] = existing
                return
            }
            // 非连续序号、切换 turnId 或 thinking/text 交替：先刷出已有缓冲保序，再开启新缓冲
            flush(for: input.key)
        }

        buffers[input.key] = PendingBuffer(
            firstSeq: input.seq,
            lastSeq: input.seq,
            turnId: input.turnId,
            isThinking: input.isThinking,
            textDelta: input.isThinking ? "" : input.delta,
            thinkingDelta: input.isThinking ? input.delta : "",
            timestampMs: input.timestampMs
        )
        insertionOrder.append(input.key)
        scheduleFlushIfNeeded()
    }

    private func scheduleFlushIfNeeded() {
        guard flushTask == nil else { return }
        let delay = interval
        flushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.flushAll()
        }
    }

    private func yieldBuffer(_ buffer: PendingBuffer, for key: SessionKey) {
        let batch = CoalescedDeltaBatch(
            key: key,
            firstSeq: buffer.firstSeq,
            lastSeq: buffer.lastSeq,
            turnId: buffer.turnId,
            textDelta: buffer.textDelta,
            thinkingDelta: buffer.thinkingDelta,
            timestampMs: buffer.timestampMs
        )
        continuation.yield(.deltaBatch(batch))
    }
}
