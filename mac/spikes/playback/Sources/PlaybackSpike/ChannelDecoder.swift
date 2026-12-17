// One VTDecompressionSession per channel, built from the in-band parameter sets of the first keyframe (the web
// player does the same with WebCodecs: decoderConfig from the first keyframe). `mode` chooses hardware, software
// or "whatever VideoToolbox picks"; after creation the session's real choice is read back, so a table of
// "HW vs SW" reports what VideoToolbox actually did and not what was asked for.
import CoreMedia
import CoreVideo
import Foundation
import PlaybackCore
import VideoToolbox

enum DecoderMode: String { case auto, hw, sw }

enum DecoderError: Error, CustomStringConvertible {
    case format(OSStatus), session(OSStatus), sample(OSStatus)
    var description: String {
        switch self {
        case .format(let s): return "format description failed (\(s))"
        case .session(let s): return "VTDecompressionSessionCreate failed (\(s))"
        case .sample(let s): return "sample buffer failed (\(s))"
        }
    }
}

final class ChannelDecoder {
    var codec: Codec
    let mode: DecoderMode
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private(set) var params: ParamSets?
    private(set) var usingHardware: Bool?
    private(set) var created = 0
    /// (generation, label time, picture or nil, status) — delivered on the main queue.
    var onOutput: ((UInt64, Double, CVPixelBuffer?, OSStatus) -> Void)?

    init(codec: Codec, mode: DecoderMode) { self.codec = codec; self.mode = mode }

    deinit { invalidate() }

    func invalidate() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil; format = nil
    }

    func configure(_ ps: ParamSets) throws {
        invalidate()
        var sets: [[UInt8]] = []
        if codec == .hevc, let v = ps.vps { sets.append([UInt8](v)) }
        if let s = ps.sps { sets.append([UInt8](s)) }
        if let p = ps.pps { sets.append([UInt8](p)) }
        var fmt: CMVideoFormatDescription?
        let st: OSStatus = withPointers(sets) { ptrs, sizes in
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
        }
        guard st == noErr, let fmt else { throw DecoderError.format(st) }
        var spec: [CFString: Any] = [:]
        switch mode {
        case .sw: spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = false
        case .hw:
            spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = true
            spec[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true
        case .auto: spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = true
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var s: VTDecompressionSession?
        let cs = VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: spec as CFDictionary,
                                              imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
        guard cs == noErr, let s else { throw DecoderError.session(cs) }
        var hw: CFTypeRef?
        if VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &hw) == noErr {
            usingHardware = (hw as? Bool) ?? ((hw as? NSNumber)?.boolValue)
        }
        session = s; format = fmt; params = ps; created += 1
    }

    /// Hands one length-prefixed access unit to the decoder; the picture comes back through `onOutput`.
    func decode(sample: Data, t: Double, gen: UInt64) -> OSStatus {
        guard let session, let format else { return -1 }
        var block: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: sample.count, blockAllocator: nil,
                                                    customBlockSource: nil, offsetToData: 0, dataLength: sample.count,
                                                    flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard st == noErr, let block else { return st }
        st = sample.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: sample.count) }
        guard st == noErr else { return st }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var size = sample.count
        var sb: CMSampleBuffer?
        st = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                       sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard st == noErr, let sb else { return st }
        let out = onOutput
        return VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { status, _, image, _, _ in
            DispatchQueue.main.async { out?(gen, t, image, status) }
        }
    }
}

private func withPointers<R>(_ sets: [[UInt8]], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
    func go(_ i: Int, _ acc: [UnsafePointer<UInt8>]) -> R {
        if i == sets.count { return body(acc, sets.map { $0.count }) }
        return sets[i].withUnsafeBufferPointer { go(i + 1, acc + [$0.baseAddress!]) }
    }
    return go(0, [])
}
