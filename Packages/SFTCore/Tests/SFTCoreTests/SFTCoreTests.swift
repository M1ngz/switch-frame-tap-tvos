import Foundation
import Testing
@testable import SFTCore

struct SFTCoreTests {
    private final class ChunkedSource: SftByteSource {
        private let bytes: [UInt8]
        private var offset = 0
        private var calls = 0
        var closed = false

        init(_ data: Data) {
            self.bytes = Array(data)
        }

        func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
            calls += 1
            if calls % 4 == 0 {
                return 0 // simulate idle socket timeout between partial reads
            }
            if offset >= bytes.count {
                return -1
            }
            let chunk = min(maxLength, (calls % 17) + 1, bytes.count - offset)
            for i in 0..<chunk {
                buffer[i] = bytes[offset + i]
            }
            offset += chunk
            return chunk
        }

        func request(_ message: Data) -> Bool { true }
        func close() { closed = true }
    }

    private func makeWirePacket(
        flags: UInt16,
        width: UInt32,
        height: UInt32,
        sequence: UInt32,
        ageUs: UInt32 = 25_000,
        payload: Data
    ) -> Data {
        var data = Data(count: 32 + payload.count)
        putUInt32LE(&data, offset: 0, value: SftProtocol.magicSFTR)
        putUInt16LE(&data, offset: 4, value: 2)
        putUInt16LE(&data, offset: 6, value: flags)
        putUInt32LE(&data, offset: 8, value: width)
        putUInt32LE(&data, offset: 12, value: height)
        putUInt32LE(&data, offset: 16, value: ageUs)
        putUInt32LE(&data, offset: 20, value: UInt32(payload.count))
        putUInt32LE(&data, offset: 28, value: sequence)
        if !payload.isEmpty {
            data.replaceSubrange(32..<(32 + payload.count), with: payload)
        }
        return data
    }

    private func putUInt16LE(_ data: inout Data, offset: Int, value: UInt16) {
        data[offset] = UInt8(value & 0xff)
        data[offset + 1] = UInt8((value >> 8) & 0xff)
    }

    private func putUInt32LE(_ data: inout Data, offset: Int, value: UInt32) {
        data[offset] = UInt8(value & 0xff)
        data[offset + 1] = UInt8((value >> 8) & 0xff)
        data[offset + 2] = UInt8((value >> 16) & 0xff)
        data[offset + 3] = UInt8((value >> 24) & 0xff)
    }

    private func makeFrame(seq: UInt32, key: Bool, width: Int = 1280, receivedNs: UInt64 = 0) -> SftPacket {
        let flags = SftProtocol.flagVideo | (key ? SftProtocol.flagKey : 0)
        return SftPacket(
            flags: flags,
            width: width,
            height: 720,
            sequence: seq,
            consoleAgeUs: 20_000,
            receivedNs: receivedNs,
            data: Data(repeating: 0xAA, count: 100)
        )
    }

    @Test func interleavedAudioAndVideoWithFragmentedReads() throws {
        let nal = Data([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x1F, 0, 0, 1, 0x68, 0xEE, 0x3C, 0, 0, 1, 0x65, 0x88, 0x84])
        let audio = Data([1, 2, 3, 4, 5, 6, 7, 8])

        var wire = Data()
        wire.append(makeWirePacket(flags: SftProtocol.flagAudio, width: 48_000, height: 2, sequence: 1, payload: audio))
        wire.append(makeWirePacket(flags: SftProtocol.flagVideo | SftProtocol.flagKey, width: 1280, height: 720, sequence: 0xFFFF_FFFF, payload: nal))

        let source = ChunkedSource(wire)
        let pktA = try SftProtocol.readPacket(from: source, isStopped: { false })
        let pktV = try SftProtocol.readPacket(from: source, isStopped: { false })

        #expect(pktA.isAudio)
        #expect(pktA.data == audio)
        #expect(pktV.isVideo)
        #expect(pktV.isKeyFrame)
        #expect(pktV.sequence == 0xFFFF_FFFF)
        #expect(pktV.consoleAgeUs == 25_000)
        #expect(pktV.data == nal)
    }

    @Test func keepAliveHeadersAndStatusAndReportPackets() throws {
        let audio = Data([10, 20, 30, 40])
        var statusPayload = Data(count: 192)
        putUInt32LE(&statusPayload, offset: 0, value: 1)
        putUInt32LE(&statusPayload, offset: 4, value: 1)
        statusPayload.replaceSubrange(8..<(8 + 30), with: Data("Connected - no game is running".utf8))
        statusPayload.replaceSubrange(72..<(72 + 13), with: Data("Start a game.".utf8))

        let reportPiece = Data("===== log =====\nline\n".utf8)

        var wire = Data()
        wire.append(makeWirePacket(flags: 0, width: 0, height: 0, sequence: 0, payload: Data()))
        wire.append(makeWirePacket(flags: 0, width: 0, height: 0, sequence: 0, payload: Data()))
        wire.append(makeWirePacket(flags: SftProtocol.flagAudio | SftProtocol.flagInput, width: 48_000, height: 2, sequence: 2, payload: audio))
        wire.append(makeWirePacket(flags: SftProtocol.flagAudio | SftProtocol.flagStatus | SftProtocol.flagInput, width: 0, height: 0, sequence: 3, payload: statusPayload))
        wire.append(makeWirePacket(flags: SftProtocol.flagAudio | SftProtocol.flagReport, width: 0, height: 1, sequence: 4, payload: reportPiece))

        var inputFlags: [Bool] = []
        let source = ChunkedSource(wire)

        let pkt1 = try SftProtocol.readPacket(from: source, isStopped: { false }, onInputFlag: { inputFlags.append($0) })
        #expect(pkt1.isAudio)
        #expect(pkt1.sequence == 2)

        let pkt2 = try SftProtocol.readPacket(from: source, isStopped: { false }, onInputFlag: { inputFlags.append($0) })
        #expect(pkt2.isStatus)
        #expect(!pkt2.isAudio)
        #expect(pkt2.statusReason == 1)
        #expect(pkt2.statusHead == "Connected - no game is running")
        #expect(pkt2.statusDetail == "Start a game.")
        #expect(inputFlags == [false, false, true])

        let pkt3 = try SftProtocol.readPacket(from: source, isStopped: { false }, onInputFlag: { inputFlags.append($0) })
        #expect(pkt3.isReport)
        #expect(!pkt3.isAudio)
        #expect(pkt3.height == 1)
        #expect(pkt3.data == reportPiece)
    }

    @Test func invalidPacketsRejected() {
        let badMagic = Data(repeating: 0, count: 32)
        #expect(throws: SftProtocolError.invalidHeaderMagic) {
            try SftProtocol.readPacket(from: ChunkedSource(badMagic), isStopped: { false })
        }

        let badAudio = makeWirePacket(flags: SftProtocol.flagAudio, width: 44_100, height: 2, sequence: 1, payload: Data([1, 2, 3, 4]))
        #expect(throws: SftProtocolError.invalidAudioPacket) {
            try SftProtocol.readPacket(from: ChunkedSource(badAudio), isStopped: { false })
        }

        let oddWidthVideo = makeWirePacket(flags: SftProtocol.flagVideo, width: 1281, height: 720, sequence: 1, payload: Data([0, 0, 1, 0x65]))
        #expect(throws: SftProtocolError.invalidVideoPacket) {
            try SftProtocol.readPacket(from: ChunkedSource(oddWidthVideo), isStopped: { false })
        }

        #expect(throws: SftProtocolError.stopped) {
            try SftProtocol.readPacket(from: ChunkedSource(Data()), isStopped: { true })
        }

        // Idle timeout when peer goes silent between packets
        final class SilentSource: SftByteSource {
            func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int { 0 }
            func request(_ message: Data) -> Bool { true }
            func close() {}
        }
        var fakeClockNs: UInt64 = 1_000_000_000
        #expect(throws: SftProtocolError.readTimedOut) {
            try SftProtocol.readPacket(
                from: SilentSource(),
                isStopped: { false },
                nowNs: {
                    let current = fakeClockNs
                    fakeClockNs += 3_000_000_000
                    return current
                }
            )
        }
    }

    @Test func h264ParameterSetsAndAVCCConversion() throws {
        // AUD (0x09), 4-byte SPS (0x67), 3-byte PPS (0x68), SEI (0x06), 3-byte IDR (0x65), 4-byte non-IDR (0x41)
        let annexB = Data([
            0, 0, 0, 1, 0x09, 0x10,
            0, 0, 0, 1, 0x67, 0x64, 0x00, 0x28,
            0, 0, 1, 0x68, 0xEE, 0x3C, 0x80,
            0, 0, 1, 0x06, 0x05, 0x05,
            0, 0, 1, 0x65, 0x88, 0x84, 0x21,
            0, 0, 0, 1, 0x41, 0x9A, 0x01,
        ])

        let params = try H264Parser.extractParameterSets(from: annexB)
        #expect(params.sps == Data([0x67, 0x64, 0x00, 0x28]))
        #expect(params.pps == Data([0x68, 0xEE, 0x3C, 0x80]))

        let avcc = H264Parser.annexBToAVCCPictureData(annexB)
        #expect(
            avcc == Data([
                0, 0, 0, 4, 0x65, 0x88, 0x84, 0x21,
                0, 0, 0, 3, 0x41, 0x9A, 0x01,
            ])
        )

        #expect(H264Parser.annexBToAVCCPictureData(Data([0, 0, 1, 0x67, 0x64])) == nil)
        #expect(throws: H264ParserError.missingParameterSets) {
            try H264Parser.extractParameterSets(from: Data([0, 0, 1, 0x65, 1]))
        }
    }

    @Test func ipv4AndBeaconValidation() {
        #expect(SftProtocol.isValidIPv4("192.168.1.50"))
        #expect(!SftProtocol.isValidIPv4("256.1.1.1"))
        #expect(!SftProtocol.isValidIPv4("1.2.3.4x"))
        #expect(!SftProtocol.isValidIPv4("1..3.4"))

        let parsed = SftProtocol.parseBeacon("SFTAP1 192.168.1.3 9950 Switch Frame Tap\n")
        #expect(
            parsed == SftProtocol.BeaconInfo(advertisedIP: "192.168.1.3", port: 9950, label: "Switch Frame Tap")
        )
        #expect(SftProtocol.parseBeacon("SFTAP1 1.2.3.4 65536") == nil)
        #expect(SftProtocol.parseBeacon("OTHER 1.2.3.4 9950") == nil)
    }

    @Test func videoQueueRecoveryAndWrap() {
        let q = VideoQueue()
        #expect(q.takeKeyRequest())
        #expect(!q.takeKeyRequest())

        q.offer(makeFrame(seq: 0, key: false))
        #expect(q.poll(timeoutMs: 0) == nil)

        q.offer(makeFrame(seq: 1, key: true))
        #expect(q.poll(timeoutMs: 0)?.discontinuity == true)

        // Gap drops P-frames and demands IDR
        q.offer(makeFrame(seq: 3, key: false))
        #expect(q.poll(timeoutMs: 0) == nil)
        #expect(q.takeKeyRequest())

        q.offer(makeFrame(seq: 4, key: true))
        #expect(q.poll(timeoutMs: 0)?.discontinuity == true)

        // Resolution change waits for IDR
        q.offer(makeFrame(seq: 5, key: false, width: 1920))
        #expect(q.poll(timeoutMs: 0) == nil)
        q.offer(makeFrame(seq: 6, key: true, width: 1920))
        #expect(q.poll(timeoutMs: 0)?.discontinuity == true)

        // Overflow (>= 10) discards dependency chain
        for seq in UInt32(7)...UInt32(17) {
            q.offer(makeFrame(seq: seq, key: false, width: 1920))
        }
        #expect(q.poll(timeoutMs: 0) == nil)
        q.offer(makeFrame(seq: 18, key: false, width: 1920))
        #expect(q.poll(timeoutMs: 0) == nil)
        q.offer(makeFrame(seq: 19, key: true, width: 1920))
        #expect(q.poll(timeoutMs: 0)?.discontinuity == true)

        // Aged queue (> 200ms) invalidates references
        q.offer(makeFrame(seq: 20, key: false, width: 1920, receivedNs: 0))
        q.offer(makeFrame(seq: 21, key: false, width: 1920, receivedNs: 210_000_000))
        #expect(q.poll(timeoutMs: 0) == nil)

        // Sequence wrap from 0xFFFFFFFF -> 0 preserves continuity
        let wrapQueue = VideoQueue()
        wrapQueue.offer(makeFrame(seq: 0xFFFF_FFFF, key: true))
        _ = wrapQueue.poll(timeoutMs: 0)
        wrapQueue.offer(makeFrame(seq: 0, key: false))
        let next = wrapQueue.poll(timeoutMs: 0)
        #expect(next != nil)
        #expect(next?.discontinuity == false)

        q.close()
        q.offer(makeFrame(seq: 1, key: true))
        #expect(q.poll(timeoutMs: 0) == nil)
    }
}
