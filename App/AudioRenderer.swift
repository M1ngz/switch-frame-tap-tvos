import AVFoundation
import Foundation

/// Low-latency 48 kHz stereo 16-bit LE PCM player using `AVAudioEngine` + `AVAudioPlayerNode`.
final class AudioRenderer {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat
    private var isStarted = false
    private var isMuted = false
    private var queuedBuffers = 0
    private var generation: UInt64 = 0

    // Keep software queue shallow (~100 ms max) to minimize lip-sync drift without stalling TCP.
    private static let maxQueuedBuffers = 5
    private static let maxPacketAgeNs: UInt64 = 150_000_000

    init() {
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
    }

    func start() {
        lock.lock()
        if isStarted {
            lock.unlock()
            return
        }
        lock.unlock()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.010)
            try session.setActive(true)

            try engine.start()
            playerNode.play()

            lock.lock()
            isStarted = true
            queuedBuffers = 0
            generation &+= 1
            lock.unlock()
        } catch {
            // Audio failure should not crash video playback.
            lock.lock()
            isStarted = false
            lock.unlock()
        }
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        let started = isStarted
        if muted {
            generation &+= 1
            queuedBuffers = 0
        }
        lock.unlock()

        playerNode.volume = muted ? 0 : 1
        if muted && started {
            playerNode.stop()
            playerNode.play()
        }
    }

    func offer(pcmData: Data, receivedNs: UInt64, nowNs: UInt64) -> Int {
        lock.lock()
        let muted = isMuted
        let started = isStarted
        let currentQueued = queuedBuffers
        let activeGeneration = generation
        lock.unlock()

        guard started, !muted else { return 0 }
        if nowNs > receivedNs && (nowNs - receivedNs) > Self.maxPacketAgeNs {
            return currentQueued
        }

        // Drop overflow packets smoothly instead of calling playerNode.stop() under lock.
        if currentQueued >= Self.maxQueuedBuffers {
            return currentQueued
        }

        let frameCount = pcmData.count / 4
        guard frameCount > 0 else { return currentQueued }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let leftChannel = buffer.floatChannelData?[0],
              let rightChannel = buffer.floatChannelData?[1] else {
            return currentQueued
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        pcmData.withUnsafeBytes { rawBytes in
            let samples = rawBytes.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                let l = Int16(littleEndian: samples[i * 2])
                let r = Int16(littleEndian: samples[i * 2 + 1])
                leftChannel[i] = Float(l) * scale
                rightChannel[i] = Float(r) * scale
            }
        }

        lock.lock()
        guard isStarted, !isMuted, generation == activeGeneration else {
            lock.unlock()
            return 0
        }
        queuedBuffers += 1
        let updatedCount = queuedBuffers
        lock.unlock()

        playerNode.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.generation == activeGeneration && self.queuedBuffers > 0 {
                self.queuedBuffers -= 1
            }
            self.lock.unlock()
        }

        return updatedCount
    }

    func stop() {
        lock.lock()
        let started = isStarted
        isStarted = false
        generation &+= 1
        queuedBuffers = 0
        lock.unlock()

        if started {
            playerNode.stop()
            engine.stop()
        }
    }

    deinit {
        stop()
    }
}
