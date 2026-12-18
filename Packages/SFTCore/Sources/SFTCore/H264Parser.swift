import Foundation

public enum H264ParserError: Error, Equatable {
    case missingParameterSets
    case noPictureNALUnits
}

public struct H264ParameterSets: Equatable, Sendable {
    /// Raw SPS NAL unit bytes without Annex-B start code (for CMVideoFormatDescriptionCreateFromH264ParameterSets).
    public let sps: Data
    /// Raw PPS NAL unit bytes without Annex-B start code.
    public let pps: Data

    public init(sps: Data, pps: Data) {
        self.sps = sps
        self.pps = pps
    }
}

/// Parses H.264 Annex-B byte streams emitted by Switch NVENC into raw parameter sets
/// and 4-byte length-prefixed AVCC sample buffers for VideoToolbox / AVSampleBufferDisplayLayer.
public enum H264Parser {
    /// Iterates Annex-B NAL unit payloads (without start codes).
    public static func forEachNALUnit(in data: Data, body: (Range<Int>, UInt8) -> Void) {
        let count = data.count
        guard count >= 4 else { return }

        data.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            while i <= count - 3 {
                let prefixLen = startCodeLength(bytes, index: i, count: count)
                if prefixLen == 0 {
                    i += 1
                    continue
                }
                let nalStart = i + prefixLen
                if nalStart >= count {
                    break
                }
                var nalEnd = nalStart + 1
                while nalEnd <= count - 3 {
                    if startCodeLength(bytes, index: nalEnd, count: count) != 0 {
                        break
                    }
                    nalEnd += 1
                }
                if nalEnd > count - 3 {
                    nalEnd = count
                }
                let nalType = bytes[nalStart] & 0x1F
                body(nalStart..<nalEnd, nalType)
                i = nalEnd
            }
        }
    }

    /// Extracts raw SPS (type 7) and PPS (type 8) NALUs without Annex-B start codes.
    public static func extractParameterSets(from annexB: Data) throws -> H264ParameterSets {
        var sps: Data?
        var pps: Data?

        forEachNALUnit(in: annexB) { range, nalType in
            if nalType == 7 {
                sps = Data(annexB[annexB.startIndex + range.lowerBound ..< annexB.startIndex + range.upperBound])
            } else if nalType == 8 {
                pps = Data(annexB[annexB.startIndex + range.lowerBound ..< annexB.startIndex + range.upperBound])
            }
        }

        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty else {
            throw H264ParserError.missingParameterSets
        }
        return H264ParameterSets(sps: sps, pps: pps)
    }

    /// Converts Annex-B access unit into AVCC (4-byte big-endian length prefix per NAL unit),
    /// keeping only picture VCL NAL units (types 1..5).
    /// Returns `nil` if the frame contains no picture NAL units.
    public static func annexBToAVCCPictureData(_ annexB: Data) -> Data? {
        var out = Data()
        out.reserveCapacity(annexB.count)
        let base = annexB.startIndex

        forEachNALUnit(in: annexB) { range, nalType in
            guard nalType >= 1 && nalType <= 5 else { return }
            let nalLength = UInt32(range.count)
            var bigEndianLen = nalLength.bigEndian
            withUnsafeBytes(of: &bigEndianLen) { lenBytes in
                out.append(contentsOf: lenBytes)
            }
            out.append(annexB[(base + range.lowerBound)..<(base + range.upperBound)])
        }

        return out.isEmpty ? nil : out
    }

    @inline(__always)
    private static func startCodeLength(_ bytes: UnsafePointer<UInt8>, index i: Int, count: Int) -> Int {
        guard i + 2 < count, bytes[i] == 0, bytes[i + 1] == 0 else { return 0 }
        if bytes[i + 2] == 1 { return 3 }
        if i + 3 < count, bytes[i + 2] == 0, bytes[i + 3] == 1 { return 4 }
        return 0
    }
}
