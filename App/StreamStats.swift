import Foundation

struct StreamStatsSnapshot: Equatable, Sendable {
    var transport: String = ""
    var width: Int = 0
    var height: Int = 0
    var fps: Double = 0
    var mbps: Double = 0
    var consoleAgeMs: Double = 0
    var decodedFrames: UInt64 = 0
    var droppedFrames: UInt64 = 0
    var queueResets: UInt64 = 0
    var audioQueuedBuffers: Int = 0
    var isMuted: Bool = false
    var statusText: String = "未连接"
    var renderError: String = ""
    var consoleBannerHead: String = ""
    var consoleBannerDetail: String = ""

    var resolutionText: String {
        guard width > 0, height > 0 else { return "—" }
        return "\(width)×\(height)"
    }
}

final class StreamStatsTracker {
    private let lock = NSLock()
    private var snapshot = StreamStatsSnapshot()

    private var windowStartNs: UInt64 = 0
    private var windowBytes: UInt64 = 0
    private var windowDecoded: UInt64 = 0

    func reset(transport: String = "") {
        lock.lock()
        let muted = snapshot.isMuted
        snapshot = StreamStatsSnapshot()
        snapshot.transport = transport
        snapshot.isMuted = muted
        windowStartNs = 0
        windowBytes = 0
        windowDecoded = 0
        lock.unlock()
    }

    func setStatus(_ text: String) {
        lock.lock()
        snapshot.statusText = text
        lock.unlock()
    }

    func setRenderError(_ text: String) {
        lock.lock()
        snapshot.renderError = text
        lock.unlock()
    }

    func setConsoleBanner(reason: Int, head: String, detail: String) {
        lock.lock()
        if reason == 0 {
            snapshot.consoleBannerHead = ""
            snapshot.consoleBannerDetail = ""
        } else {
            snapshot.consoleBannerHead = head
            snapshot.consoleBannerDetail = detail
        }
        lock.unlock()
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        snapshot.isMuted = muted
        lock.unlock()
    }

    func setAudioQueuedBuffers(_ count: Int) {
        lock.lock()
        snapshot.audioQueuedBuffers = count
        lock.unlock()
    }

    func recordBytes(_ byteCount: Int, nowNs: UInt64) {
        lock.lock()
        if windowStartNs == 0 {
            windowStartNs = nowNs
        }
        windowBytes += UInt64(max(0, byteCount))
        updateRatesLocked(nowNs: nowNs)
        lock.unlock()
    }

    func recordDecodedFrame(width: Int, height: Int, consoleAgeUs: UInt32, nowNs: UInt64) {
        lock.lock()
        snapshot.width = width
        snapshot.height = height
        snapshot.consoleAgeMs = Double(consoleAgeUs) / 1000.0
        snapshot.decodedFrames += 1
        windowDecoded += 1
        if windowStartNs == 0 {
            windowStartNs = nowNs
        }
        updateRatesLocked(nowNs: nowNs)
        lock.unlock()
    }

    func updateQueueStats(dropped: UInt64, resets: UInt64) {
        lock.lock()
        snapshot.droppedFrames = dropped
        snapshot.queueResets = resets
        lock.unlock()
    }

    func current() -> StreamStatsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    private func updateRatesLocked(nowNs: UInt64) {
        guard windowStartNs > 0, nowNs >= windowStartNs else { return }
        let elapsedNs = nowNs - windowStartNs
        guard elapsedNs >= 1_000_000_000 else { return }
        let seconds = Double(elapsedNs) / 1_000_000_000.0
        snapshot.fps = Double(windowDecoded) / seconds
        snapshot.mbps = (Double(windowBytes) * 8.0) / (seconds * 1_000_000.0)
        windowStartNs = nowNs
        windowBytes = 0
        windowDecoded = 0
    }
}
