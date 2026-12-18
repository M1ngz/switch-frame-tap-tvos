import Foundation

/// Thread-safe video packet queue that never decodes a P-frame after a lost/expired reference.
/// Mirrors upstream `VideoQueue.java` behavior: recovers only at an IDR keyframe and requests `"SFTK"`.
public final class VideoQueue: @unchecked Sendable {
    public struct StatsSnapshot: Equatable, Sendable {
        public let resets: UInt64
        public let dropped: UInt64
    }

    private let condition = NSCondition()
    private var queue: [SftPacket] = []
    private var waitingKey = true
    private var closed = false
    private var queuedBytes = 0
    private var lastSequence: Int64 = -1
    private var width = 0
    private var height = 0
    private var resetsCount: UInt64 = 0
    private var droppedCount: UInt64 = 0
    private var wantKey = true

    public static let maxQueuedFrames = 10
    public static let maxQueuedBytes = 16 * 1024 * 1024
    public static let maxHeadAgeNs: UInt64 = 200_000_000

    public init() {}

    public func offer(_ packet: SftPacket) {
        var packet = packet
        condition.lock()
        defer { condition.unlock() }

        guard !closed else { return }

        let changed = width != packet.width || height != packet.height
        let expectedSeq = (lastSequence + 1) & 0xffff_ffff
        let gap = lastSequence >= 0 && Int64(packet.sequence) != expectedSeq
        lastSequence = Int64(packet.sequence)
        width = packet.width
        height = packet.height

        let late: Bool
        if let head = queue.first, packet.receivedNs >= head.receivedNs {
            late = (packet.receivedNs - head.receivedNs) > Self.maxHeadAgeNs
        } else {
            late = false
        }

        if gap || changed || late || queue.count >= Self.maxQueuedFrames || queuedBytes + packet.data.count > Self.maxQueuedBytes {
            droppedCount += UInt64(queue.count)
            queue.removeAll(keepingCapacity: true)
            queuedBytes = 0
            waitingKey = true
            resetsCount += 1
            wantKey = true
        }

        if waitingKey {
            guard packet.isKeyFrame else {
                droppedCount += 1
                return
            }
            packet.discontinuity = true
            waitingKey = false
        }

        queue.append(packet)
        queuedBytes += packet.data.count
        condition.signal()
    }

    public func poll(timeoutMs: Int) -> SftPacket? {
        condition.lock()
        defer { condition.unlock() }

        if queue.isEmpty && !closed && timeoutMs > 0 {
            let deadline = Date(timeIntervalSinceNow: Double(timeoutMs) / 1000.0)
            _ = condition.wait(until: deadline)
        }

        guard !queue.isEmpty else { return nil }
        let packet = queue.removeFirst()
        queuedBytes -= packet.data.count
        return packet
    }

    public func recover() {
        condition.lock()
        defer { condition.unlock() }
        droppedCount += UInt64(queue.count)
        queue.removeAll(keepingCapacity: true)
        queuedBytes = 0
        waitingKey = true
        resetsCount += 1
        wantKey = true
    }

    public func takeKeyRequest() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let wanted = wantKey
        wantKey = false
        return wanted
    }

    public func close() {
        condition.lock()
        closed = true
        queue.removeAll(keepingCapacity: false)
        queuedBytes = 0
        condition.broadcast()
        condition.unlock()
    }

    public func stats() -> StatsSnapshot {
        condition.lock()
        defer { condition.unlock() }
        return StatsSnapshot(resets: resetsCount, dropped: droppedCount)
    }
}
