import AVFoundation
import CoreMedia
import SFTCore
import SwiftUI
import UIKit

enum VideoAspectMode: String, CaseIterable {
    case fit = "适应屏幕"
    case fill = "铺满裁切"

    var layerGravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        }
    }
}

final class VideoLayerView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable:next force_cast
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect

        var timebase: CMTimebase?
        let hostClock = CMClockGetHostTimeClock()
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: hostClock,
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct VideoSurfaceView: UIViewRepresentable {
    let renderer: VideoRenderer
    let aspectMode: VideoAspectMode

    func makeUIView(context: Context) -> VideoLayerView {
        let view = VideoLayerView()
        view.displayLayer.videoGravity = aspectMode.layerGravity
        renderer.attach(displayLayer: view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: VideoLayerView, context: Context) {
        if uiView.displayLayer.videoGravity != aspectMode.layerGravity {
            uiView.displayLayer.videoGravity = aspectMode.layerGravity
        }
        renderer.attach(displayLayer: uiView.displayLayer)
    }
}

/// Hardware H.264 decoder/renderer backed by `AVSampleBufferDisplayLayer`.
final class VideoRenderer {
    enum EnqueueOutcome {
        case enqueued
        case skipped
        case rendererFailed(String)
    }

    private let lock = NSLock()
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var formatDescription: CMVideoFormatDescription?
    private var currentParams: H264ParameterSets?
    private var currentWidth = 0
    private var currentHeight = 0
    private var lastPtsUs: Int64 = -1
    private var notReadyStreak = 0
    private(set) var lastErrorDescription: String = ""

    func attach(displayLayer: AVSampleBufferDisplayLayer) {
        lock.lock()
        if self.displayLayer !== displayLayer {
            self.displayLayer = displayLayer
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        let layer = displayLayer
        formatDescription = nil
        currentParams = nil
        currentWidth = 0
        currentHeight = 0
        lastPtsUs = -1
        notReadyStreak = 0
        lastErrorDescription = ""
        lock.unlock()

        if let layer {
            DispatchQueue.main.async {
                Self.flushLayer(layer, removeImage: true)
            }
        }
    }

    /// Submits an SFTR video packet directly to VideoToolbox via `AVSampleBufferDisplayLayer`.
    func enqueue(packet: SftPacket) -> EnqueueOutcome {
        lock.lock()
        let layer = displayLayer
        if packet.isKeyFrame {
            if let parsed = try? H264Parser.extractParameterSets(from: packet.data) {
                let needsRebuild = currentParams != parsed || currentWidth != packet.width || currentHeight != packet.height || formatDescription == nil
                if needsRebuild {
                    if let newDesc = Self.createFormatDescription(from: parsed) {
                        formatDescription = newDesc
                        currentParams = parsed
                        currentWidth = packet.width
                        currentHeight = packet.height
                    }
                }
            }
        }
        let activeDesc = formatDescription
        let pts = nextPresentationTimestampLocked()
        lock.unlock()

        guard let layer else { return .skipped }

        if let errMsg = Self.checkRendererError(layer) {
            Self.flushLayer(layer, removeImage: false)
            lock.lock()
            self.formatDescription = nil
            self.currentParams = nil
            self.notReadyStreak = 0
            self.lastErrorDescription = errMsg
            lock.unlock()
            return .rendererFailed(errMsg)
        }

        if packet.discontinuity {
            Self.flushLayer(layer, removeImage: false)
        }

        if !Self.isReadyForMoreMediaData(layer) {
            lock.lock()
            notReadyStreak += 1
            let stalled = notReadyStreak >= 30
            if stalled {
                notReadyStreak = 0
                self.formatDescription = nil
                self.currentParams = nil
                self.lastErrorDescription = "解码器队列拥塞，正在恢复"
            }
            lock.unlock()
            if stalled {
                Self.flushLayer(layer, removeImage: false)
                return .rendererFailed("解码器队列拥塞，正在恢复")
            }
        } else {
            lock.lock()
            notReadyStreak = 0
            lock.unlock()
        }

        guard let formatDescription = activeDesc else {
            return .skipped
        }

        guard let avccData = H264Parser.annexBToAVCCPictureData(packet.data) else {
            return .skipped
        }

        guard let sampleBuffer = Self.makeSampleBuffer(
            avccData: avccData,
            formatDescription: formatDescription,
            pts: pts,
            isKeyFrame: packet.isKeyFrame
        ) else {
            return .skipped
        }

        if #available(tvOS 17.0, *) {
            layer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
            layer.enqueue(sampleBuffer)
        }

        if let errMsg = Self.checkRendererError(layer) {
            Self.flushLayer(layer, removeImage: false)
            lock.lock()
            self.formatDescription = nil
            self.currentParams = nil
            self.notReadyStreak = 0
            self.lastErrorDescription = errMsg
            lock.unlock()
            return .rendererFailed(errMsg)
        }

        lock.lock()
        if !lastErrorDescription.isEmpty {
            lastErrorDescription = ""
        }
        lock.unlock()
        return .enqueued
    }

    private func nextPresentationTimestampLocked() -> CMTime {
        let hostNow = CMTimeConvertScale(
            CMClockGetTime(CMClockGetHostTimeClock()),
            timescale: 1_000_000,
            method: .default
        )
        let ptsUs = max(hostNow.value, lastPtsUs + 1)
        lastPtsUs = ptsUs
        return CMTime(value: ptsUs, timescale: 1_000_000)
    }

    private static func isReadyForMoreMediaData(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        if #available(tvOS 17.0, *) {
            return layer.sampleBufferRenderer.isReadyForMoreMediaData
        } else {
            return layer.isReadyForMoreMediaData
        }
    }

    private static func checkRendererError(_ layer: AVSampleBufferDisplayLayer) -> String? {
        if #available(tvOS 17.0, *) {
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed {
                return renderer.error?.localizedDescription ?? "SampleBufferRenderer failed"
            }
            if renderer.requiresFlushToResumeDecoding {
                return "Decoder requires flush to resume"
            }
            return nil
        } else {
            if layer.status == .failed {
                return layer.error?.localizedDescription ?? "DisplayLayer failed"
            }
            if layer.requiresFlushToResumeDecoding {
                return "Decoder requires flush to resume"
            }
            return nil
        }
    }

    private static func flushLayer(_ layer: AVSampleBufferDisplayLayer, removeImage: Bool) {
        if #available(tvOS 17.0, *) {
            if removeImage {
                layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                layer.sampleBufferRenderer.flush()
            }
        } else {
            if removeImage {
                layer.flushAndRemoveImage()
            } else {
                layer.flush()
            }
        }
    }

    private static func createFormatDescription(from params: H264ParameterSets) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = params.sps.withUnsafeBytes { spsRaw in
            params.pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [params.sps.count, params.pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
        }
        return status == noErr ? formatDesc : nil
    }

    private static func makeSampleBuffer(
        avccData: Data,
        formatDescription: CMVideoFormatDescription,
        pts: CMTime,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        let length = avccData.count
        guard length > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        let copyStatus = avccData.withUnsafeBytes { rawBytes -> OSStatus in
            guard let src = rawBytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: src,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var timingInfo = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }

        return sampleBuffer
    }
}
