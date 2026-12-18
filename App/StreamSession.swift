import Foundation
import SFTCore
import UIKit

@MainActor
final class StreamSession: ObservableObject {
    @Published private(set) var isStreaming = false
    @Published private(set) var activeHost: String = ""
    @Published private(set) var stats = StreamStatsSnapshot()

    nonisolated(unsafe) let videoRenderer = VideoRenderer()

    private nonisolated(unsafe) let statsTracker = StreamStatsTracker()
    private nonisolated(unsafe) let audioRenderer = AudioRenderer()

    private var receiverThread: Thread?
    private var decodeThread: Thread?
    private var statsTimer: Timer?

    private nonisolated(unsafe) let sourceLock = NSLock()
    private nonisolated(unsafe) var activeSource: SftTcpSource?
    private nonisolated(unsafe) var activeQueue: VideoQueue?
    private nonisolated(unsafe) var stopRequested = false

    private static let lastIPKey = "sft_last_switch_ip"

    var lastConnectedIP: String {
        get { UserDefaults.standard.string(forKey: Self.lastIPKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastIPKey) }
    }

    func connect(to host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SftProtocol.isValidIPv4(trimmed) else {
            statsTracker.setStatus("IPv4 地址格式无效：\(trimmed)")
            stats = statsTracker.current()
            return
        }

        disconnect()

        sourceLock.lock()
        stopRequested = false
        sourceLock.unlock()
        activeHost = trimmed
        lastConnectedIP = trimmed
        isStreaming = true
        UIApplication.shared.isIdleTimerDisabled = true

        statsTracker.reset(transport: "LAN · \(trimmed)")
        statsTracker.setStatus("正在连接 \(trimmed):9950…")
        stats = statsTracker.current()

        audioRenderer.start()
        audioRenderer.setMuted(stats.isMuted)

        let thread = Thread { [weak self] in
            self?.runSessionLoop(host: trimmed)
        }
        thread.name = "sft-receiver"
        thread.qualityOfService = .userInteractive
        receiverThread = thread
        thread.start()

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stats = self.statsTracker.current()
            }
        }
    }

    func disconnect() {
        statsTimer?.invalidate()
        statsTimer = nil

        sourceLock.lock()
        stopRequested = true
        let source = activeSource
        let queue = activeQueue
        activeSource = nil
        activeQueue = nil
        sourceLock.unlock()

        queue?.close()
        source?.close()

        receiverThread?.cancel()
        decodeThread?.cancel()
        receiverThread = nil
        decodeThread = nil

        audioRenderer.stop()
        videoRenderer.reset()

        isStreaming = false
        UIApplication.shared.isIdleTimerDisabled = false
        statsTracker.setStatus("已断开连接")
        stats = statsTracker.current()
    }

    func toggleMute() {
        let next = !statsTracker.current().isMuted
        statsTracker.setMuted(next)
        audioRenderer.setMuted(next)
        stats = statsTracker.current()
    }

    func requestKeyframe() {
        sourceLock.lock()
        let source = activeSource
        sourceLock.unlock()
        _ = source?.request(SftProtocol.keyframeRequest)
    }

    private nonisolated func runSessionLoop(host: String) {
        while !isStopped() {
            let tcp = SftTcpSource()
            let queue = VideoQueue()

            sourceLock.lock()
            activeSource = tcp
            activeQueue = queue
            sourceLock.unlock()

            let decoderThread = Thread { [weak self] in
                self?.runVideoDecodeLoop(queue: queue)
            }
            decoderThread.name = "sft-video-decode"
            decoderThread.qualityOfService = .userInteractive
            Task { @MainActor [weak self] in
                self?.decodeThread = decoderThread
            }
            decoderThread.start()

            do {
                statsTracker.setConsoleBanner(reason: 0, head: "", detail: "")
                statsTracker.setStatus("正在连接 \(host):9950…")
                try tcp.connect(host: host, port: SftProtocol.defaultTcpPort)
                if isStopped() { break }

                statsTracker.setStatus("已连接，等待游戏画面…")
                _ = tcp.request(SftProtocol.keyframeRequest)

                var lastKeyAskedNs = DispatchTime.now().uptimeNanoseconds

                while !isStopped() {
                    let packet = try SftProtocol.readPacket(
                        from: tcp,
                        isStopped: { [weak self] in self?.isStopped() ?? true }
                    )
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    statsTracker.recordBytes(packet.data.count + SftProtocol.headerSize, nowNs: nowNs)

                    if packet.isReport {
                        continue
                    } else if packet.isStatus {
                        statsTracker.setConsoleBanner(
                            reason: packet.statusReason,
                            head: packet.statusHead,
                            detail: packet.statusDetail
                        )
                    } else if packet.isAudio {
                        let queued = audioRenderer.offer(pcmData: packet.data, receivedNs: packet.receivedNs, nowNs: nowNs)
                        statsTracker.setAudioQueuedBuffers(queued)
                    } else if packet.isVideo {
                        queue.offer(packet)
                        if queue.takeKeyRequest(), packet.receivedNs &- lastKeyAskedNs > 300_000_000 {
                            _ = tcp.request(SftProtocol.keyframeRequest)
                            lastKeyAskedNs = packet.receivedNs
                        }
                        let qStats = queue.stats()
                        statsTracker.updateQueueStats(dropped: qStats.dropped, resets: qStats.resets)
                    }
                }
            } catch {
                if !isStopped() {
                    statsTracker.setStatus("\(error) · 正在重连…")
                }
            }

            queue.close()
            tcp.close()

            sourceLock.lock()
            activeSource = nil
            activeQueue = nil
            sourceLock.unlock()

            if !isStopped() {
                Thread.sleep(forTimeInterval: 0.8)
            }
        }
    }

    private nonisolated func runVideoDecodeLoop(queue: VideoQueue) {
        while !isStopped() {
            guard let packet = queue.poll(timeoutMs: 4) else {
                continue
            }
            switch videoRenderer.enqueue(packet: packet) {
            case .enqueued:
                let nowNs = DispatchTime.now().uptimeNanoseconds
                statsTracker.recordDecodedFrame(
                    width: packet.width,
                    height: packet.height,
                    consoleAgeUs: packet.consoleAgeUs,
                    nowNs: nowNs
                )
                statsTracker.setRenderError("")
                statsTracker.setStatus("串流中")
            case .rendererFailed(let err):
                statsTracker.setRenderError(err)
                queue.recover()
                sourceLock.lock()
                let source = activeSource
                sourceLock.unlock()
                _ = source?.request(SftProtocol.keyframeRequest)
            case .skipped:
                break
            }
        }
    }

    private nonisolated func isStopped() -> Bool {
        sourceLock.lock()
        let stopped = stopRequested
        sourceLock.unlock()
        return stopped || Thread.current.isCancelled
    }
}
