import Foundation

/// Byte-stream transport abstraction matching SFTR v2 blocking/timeout semantics.
public protocol SftByteSource: AnyObject {
    /// Reads up to `maxLength` bytes into `buffer`.
    /// Returns `0` on an idle timeout, `-1` on EOF, or positive byte count.
    func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int

    /// Sends a control message (e.g. `"SFTK"`) to the Switch console.
    @discardableResult
    func request(_ message: Data) -> Bool

    /// Closes the underlying transport.
    func close()
}

public enum SftProtocolError: Error, Equatable, CustomStringConvertible {
    case invalidHeaderMagic
    case unsupportedVersion(UInt16)
    case unsupportedFormat(UInt16)
    case invalidReportPacket
    case invalidStatusPacket
    case invalidAudioPacket
    case invalidVideoPacket
    case eof
    case readTimedOut
    case stopped
    case invalidReadCount

    public var description: String {
        switch self {
        case .invalidHeaderMagic:
            return "Invalid SFTR header"
        case .unsupportedVersion(let v):
            return "SFTR protocol v2 is required (got v\(v))"
        case .unsupportedFormat(let flags):
            return "Unsupported stream format (flags: \(flags))"
        case .invalidReportPacket:
            return "Invalid report packet"
        case .invalidStatusPacket:
            return "Invalid status packet"
        case .invalidAudioPacket:
            return "Invalid PCM packet: 48 kHz stereo 16-bit audio is required"
        case .invalidVideoPacket:
            return "Invalid or oversized H.264 packet"
        case .eof:
            return "The Switch closed the connection"
        case .readTimedOut:
            return "Incomplete packet: read timed out"
        case .stopped:
            return "Connection stopped"
        case .invalidReadCount:
            return "Read exceeds buffer bounds"
        }
    }
}

public struct SftPacket: Sendable {
    public let flags: UInt16
    public let width: Int
    public let height: Int
    public let sequence: UInt32
    public let consoleAgeUs: UInt32
    public let receivedNs: UInt64
    public let data: Data
    public var discontinuity: Bool

    public init(
        flags: UInt16,
        width: Int,
        height: Int,
        sequence: UInt32,
        consoleAgeUs: UInt32,
        receivedNs: UInt64,
        data: Data,
        discontinuity: Bool = false
    ) {
        self.flags = flags
        self.width = width
        self.height = height
        self.sequence = sequence
        self.consoleAgeUs = consoleAgeUs
        self.receivedNs = receivedNs
        self.data = data
        self.discontinuity = discontinuity
    }

    public var isKeyFrame: Bool {
        (flags & SftProtocol.flagKey) != 0
    }

    public var isAudio: Bool {
        (flags & SftProtocol.flagAudio) != 0 && (flags & (SftProtocol.flagStatus | SftProtocol.flagReport)) == 0
    }

    public var isReport: Bool {
        (flags & SftProtocol.flagReport) != 0
    }

    public var isStatus: Bool {
        (flags & SftProtocol.flagStatus) != 0
    }

    public var isVideo: Bool {
        (flags & SftProtocol.flagVideo) != 0 && !isAudio && !isStatus && !isReport
    }

    public var statusReason: Int {
        guard data.count >= 8 else { return 0 }
        return Int(SftProtocol.readUInt32LE(data, offset: 4))
    }

    public var statusHead: String {
        SftProtocol.readCString(data, offset: 8, maxLength: 64)
    }

    public var statusDetail: String {
        SftProtocol.readCString(data, offset: 72, maxLength: 120)
    }
}

/// SFTR v2 protocol parser and helpers matching upstream `TomasUribe/switch-frame-tap`.
public enum SftProtocol {
    public static let magicSFTR: UInt32 = 0x5254_4653
    public static let version: UInt16 = 2

    public static let defaultTcpPort: UInt16 = 9950
    public static let defaultBeaconPort: UInt16 = 9951

    public static let flagVideo: UInt16 = 2
    public static let flagKey: UInt16 = 4
    public static let flagAudio: UInt16 = 8
    public static let flagStatus: UInt16 = 16
    public static let flagCrop: UInt16 = 32
    public static let flagCropMid: UInt16 = 64
    public static let flagInput: UInt16 = 128
    public static let flagReport: UInt16 = 256

    public static let knownFlagsMask: UInt16 =
        flagVideo | flagKey | flagAudio | flagStatus | flagCrop | flagCropMid | flagReport

    public static let maxVideoBytes = 8 * 1024 * 1024
    public static let maxAudioBytes = 65536
    public static let maxStatusBytes = 4096
    public static let maxReportBytes = 0x4000

    public static let keyframeRequest = Data("SFTK".utf8)
    public static let reportRequest = Data("SFTG".utf8)
    public static let headerSize = 32
    public static let partialReadTimeoutNs: UInt64 = 5_000_000_000
    public static let idleReadTimeoutNs: UInt64 = 5_000_000_000

    public static func readPacket(
        from source: SftByteSource,
        isStopped: () -> Bool,
        nowNs: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        onInputFlag: ((Bool) -> Void)? = nil
    ) throws -> SftPacket {
        var header = [UInt8](repeating: 0, count: headerSize)
        var flags: UInt16 = 0
        var width: UInt32 = 0
        var height: UInt32 = 0
        var length: UInt32 = 0
        var consoleAgeUs: UInt32 = 0
        var sequence: UInt32 = 0
        var receivedNs: UInt64 = 0

        while true {
            try readFully(
                from: source,
                into: &header,
                length: headerSize,
                idleAllowed: true,
                isStopped: isStopped,
                nowNs: nowNs
            )
            receivedNs = nowNs()

            let magic = readUInt32LE(header, offset: 0)
            guard magic == magicSFTR else {
                throw SftProtocolError.invalidHeaderMagic
            }

            let ver = readUInt16LE(header, offset: 4)
            guard ver == version else {
                throw SftProtocolError.unsupportedVersion(ver)
            }

            let rawFlags = readUInt16LE(header, offset: 6)
            flags = rawFlags & ~flagInput
            if let onInputFlag, (rawFlags & flagAudio) == 0 || (rawFlags & flagStatus) != 0 {
                onInputFlag((rawFlags & flagInput) != 0)
            }

            width = readUInt32LE(header, offset: 8)
            height = readUInt32LE(header, offset: 12)
            consoleAgeUs = readUInt32LE(header, offset: 16)
            length = readUInt32LE(header, offset: 20)
            sequence = readUInt32LE(header, offset: 28)

            // Empty header is a keep-alive probe; skip and read next header.
            if flags == 0 && length == 0 {
                continue
            }
            break
        }

        if (flags & ~knownFlagsMask) != 0 {
            throw SftProtocolError.unsupportedFormat(flags)
        }

        if (flags & flagReport) != 0 {
            guard flags == (flagAudio | flagReport), length > 0, Int(length) <= maxReportBytes else {
                throw SftProtocolError.invalidReportPacket
            }
            let payload = try readPayload(
                from: source,
                length: Int(length),
                isStopped: isStopped,
                nowNs: nowNs
            )
            return SftPacket(
                flags: flags,
                width: 0,
                height: Int(height),
                sequence: sequence,
                consoleAgeUs: consoleAgeUs,
                receivedNs: receivedNs,
                data: payload
            )
        }

        if (flags & flagStatus) != 0 {
            guard flags == (flagAudio | flagStatus), length >= 8, Int(length) <= maxStatusBytes else {
                throw SftProtocolError.invalidStatusPacket
            }
            let payload = try readPayload(
                from: source,
                length: Int(length),
                isStopped: isStopped,
                nowNs: nowNs
            )
            return SftPacket(
                flags: flags,
                width: 0,
                height: 0,
                sequence: sequence,
                consoleAgeUs: consoleAgeUs,
                receivedNs: receivedNs,
                data: payload
            )
        }

        if (flags & flagAudio) != 0 {
            guard flags == flagAudio,
                  width == 48_000,
                  height == 2,
                  length > 0,
                  Int(length) <= maxAudioBytes,
                  length % 4 == 0 else {
                throw SftProtocolError.invalidAudioPacket
            }
        } else {
            guard (flags & flagVideo) != 0,
                  width >= 16, width <= 1920, width % 2 == 0,
                  height >= 16, height <= 1088, height % 2 == 0,
                  length > 0, Int(length) <= maxVideoBytes else {
                throw SftProtocolError.invalidVideoPacket
            }
        }

        let payload = try readPayload(
            from: source,
            length: Int(length),
            isStopped: isStopped,
            nowNs: nowNs
        )
        return SftPacket(
            flags: flags,
            width: Int(width),
            height: Int(height),
            sequence: sequence,
            consoleAgeUs: consoleAgeUs,
            receivedNs: receivedNs,
            data: payload
        )
    }

    private static func readPayload(
        from source: SftByteSource,
        length: Int,
        isStopped: () -> Bool,
        nowNs: () -> UInt64
    ) throws -> Data {
        var payload = Data(count: length)
        try payload.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            try readFullyBuffer(
                from: source,
                pointer: base,
                length: length,
                idleAllowed: false,
                isStopped: isStopped,
                nowNs: nowNs
            )
        }
        return payload
    }

    private static func readFully(
        from source: SftByteSource,
        into buffer: inout [UInt8],
        length: Int,
        idleAllowed: Bool,
        isStopped: () -> Bool,
        nowNs: () -> UInt64
    ) throws {
        try buffer.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            try readFullyBuffer(
                from: source,
                pointer: base,
                length: length,
                idleAllowed: idleAllowed,
                isStopped: isStopped,
                nowNs: nowNs
            )
        }
    }

    private static func readFullyBuffer(
        from source: SftByteSource,
        pointer: UnsafeMutablePointer<UInt8>,
        length: Int,
        idleAllowed: Bool,
        isStopped: () -> Bool,
        nowNs: () -> UInt64
    ) throws {
        var done = 0
        var deadline: UInt64 = idleAllowed
            ? nowNs() &+ idleReadTimeoutNs
            : nowNs() &+ partialReadTimeoutNs

        while done < length {
            if isStopped() {
                throw SftProtocolError.stopped
            }
            if nowNs() > deadline {
                throw SftProtocolError.readTimedOut
            }
            let remaining = length - done
            let n = try source.read(into: pointer.advanced(by: done), maxLength: remaining)
            if n < 0 {
                throw SftProtocolError.eof
            }
            if n > remaining {
                throw SftProtocolError.invalidReadCount
            }
            if n > 0 {
                if done == 0 && idleAllowed {
                    deadline = nowNs() &+ partialReadTimeoutNs
                }
                done += n
            }
        }
    }

    public static func readUInt16LE(_ data: [UInt8], offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    public static func readUInt32LE(_ data: [UInt8], offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    public static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let idx = data.startIndex + offset
        return UInt32(data[idx])
            | (UInt32(data[idx + 1]) << 8)
            | (UInt32(data[idx + 2]) << 16)
            | (UInt32(data[idx + 3]) << 24)
    }

    public static func readCString(_ data: Data, offset: Int, maxLength: Int) -> String {
        guard offset < data.count else { return "" }
        let start = data.startIndex + offset
        let limit = min(data.endIndex, start + maxLength)
        var end = start
        while end < limit && data[end] != 0 {
            end += 1
        }
        return String(decoding: data[start..<end], as: UTF8.self)
    }

    public static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return false }
            guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return false }
            guard let num = Int(part), num <= 255 else { return false }
        }
        return true
    }

    public struct BeaconInfo: Equatable, Sendable {
        public let advertisedIP: String
        public let port: UInt16
        public let label: String
    }

    /// Parses `"SFTAP1 <ipv4> <port> [label...]"` UDP beacon packets.
    /// Returns `-1` equivalent (`nil`) when malformed.
    public static func parseBeacon(_ message: String) -> BeaconInfo? {
        let tokens = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        guard tokens.count >= 3,
              tokens[0] == "SFTAP1",
              isValidIPv4(String(tokens[1])),
              let portInt = Int(tokens[2]),
              portInt > 0, portInt <= 65535 else {
            return nil
        }
        let label = tokens.count > 3 ? tokens[3...].joined(separator: " ") : "Nintendo Switch"
        return BeaconInfo(
            advertisedIP: String(tokens[1]),
            port: UInt16(portInt),
            label: label
        )
    }
}
