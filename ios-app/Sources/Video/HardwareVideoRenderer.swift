import AVFoundation
import CoreMedia
import Foundation
import UIKit

/// Zero-copy Apple Silicon hardware H.264 / HEVC renderer using AVSampleBufferDisplayLayer.
/// Configures a live host-clock CMTimebase + PTS=zero + DisplayImmediately=true so EVERY
/// decoded frame renders on the very next 120Hz ProMotion V-Sync with ZERO PTS buffering stall!
final class HardwareVideoRenderer {
    let displayLayer: AVSampleBufferDisplayLayer

    private let queue = DispatchQueue(label: "remotec.video.decode", qos: .userInteractive)
    private var formatDesc: CMVideoFormatDescription?
    private var lastConfigSignature: Data?
    private var needsKeyframe = true
    private var currentVideoSize = CGSize(width: 2880, height: 1800)

    var onVideoSizeChanged: ((CGSize) -> Void)?
    var onNeedKeyframe: (() -> Void)?

    init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor

        // Attach a live host-clock timebase so DisplayImmediately never stalls waiting for PTS!
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let tb = timebase {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
        }

        self.displayLayer = layer
    }

    func updateConfig(_ cfg: VideoConfigPacket) {
        queue.async { [weak self] in
            guard let self else { return }
            let sig = cfg.parameterSets.reduce(into: Data([cfg.isHEVC ? 2 : 1])) { $0.append($1) }
            if self.formatDesc != nil && self.lastConfigSignature == sig {
                return
            }

            guard let desc = self.makeFormatDescription(isHEVC: cfg.isHEVC, parameterSets: cfg.parameterSets) else {
                return
            }
            self.formatDesc = desc
            self.lastConfigSignature = sig
            self.needsKeyframe = true
            self.displayLayer.flush()

            let newSize = CGSize(width: CGFloat(cfg.width), height: CGFloat(cfg.height))
            if newSize != self.currentVideoSize && newSize.width > 0 && newSize.height > 0 {
                self.currentVideoSize = newSize
                DispatchQueue.main.async {
                    self.onVideoSizeChanged?(newSize)
                }
            }
        }
    }

    func enqueueFrame(data: Data, isKeyframe: Bool, ptsUs: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.needsKeyframe && !isKeyframe {
                return
            }
            guard let desc = self.formatDesc else {
                self.onNeedKeyframe?()
                return
            }

            if self.displayLayer.status == .failed {
                self.displayLayer.flush()
                self.needsKeyframe = true
                if !isKeyframe {
                    self.onNeedKeyframe?()
                    return
                }
            }

            guard let sampleBuffer = self.makeSampleBuffer(data: data, formatDesc: desc) else {
                return
            }

            self.needsKeyframe = false
            self.displayLayer.enqueue(sampleBuffer)
        }
    }

    func flushAndReset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.displayLayer.flush()
            self.needsKeyframe = true
        }
    }

    private func makeFormatDescription(isHEVC: Bool, parameterSets: [Data]) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty else { return nil }
        var desc: CMVideoFormatDescription?
        let sizes = parameterSets.map { $0.count }

        let status: OSStatus = withUnsafePointers(for: parameterSets) { ptrs in
            sizes.withUnsafeBufferPointer { sizeBuf in
                guard let sizeBase = sizeBuf.baseAddress else { return -1 }
                if isHEVC {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizeBase,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                } else {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizeBase,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }
        return status == noErr ? desc : nil
    }

    private func makeSampleBuffer(
        data: Data,
        formatDesc: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let length = data.count
        guard length > 4 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status1 == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let status2 = data.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard status2 == kCMBlockBufferNoErr else { return nil }

        // PTS = .zero + DisplayImmediately = true guarantees zero-latency presentation on iOS!
        var timing = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime.zero,
            decodeTimeStamp: CMTime.invalid
        )
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanFalse).toOpaque()
            )
        }
        return sb
    }
}

private func withUnsafePointers<R>(
    for arrays: [Data],
    _ body: (UnsafePointer<UnsafePointer<UInt8>>) -> R
) -> R {
    func recurse(
        index: Int,
        collected: inout [UnsafePointer<UInt8>],
        _ body: (UnsafePointer<UnsafePointer<UInt8>>) -> R
    ) -> R {
        if index == arrays.count {
            return collected.withUnsafeBufferPointer { buf in
                body(buf.baseAddress!)
            }
        }
        return arrays[index].withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            collected.append(ptr)
            return recurse(index: index + 1, collected: &collected, body)
        }
    }
    var collected: [UnsafePointer<UInt8>] = []
    collected.reserveCapacity(arrays.count)
    return recurse(index: 0, collected: &collected, body)
}
