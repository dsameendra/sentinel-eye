// Per-pane decoder protocol and VideoToolbox-backed concrete decoder (U-39, D-02).
// Hardware HEVC decode is disabled by default (VideoToolbox HEVC decode stalls on this DVR).
import CoreMedia
import Foundation
import SentinelCore
import VideoToolbox

public enum PaneCodec: Sendable {
    case h264
    case hevc

    var requiredParameterSetTypes: [UInt8] {
        switch self {
        case .hevc: [32, 33, 34] // VPS, SPS, PPS
        case .h264: [7, 8]       // SPS, PPS
        }
    }
}

public enum PaneDecoderError: Error, Sendable {
    case invalidInput
    case formatDescriptionCreationFailed(OSStatus)
    case sessionCreationFailed(OSStatus)
    case sampleBufferCreationFailed(OSStatus)
    case decodeFailed(OSStatus)
}

public protocol PaneDecoderProtocol: Sendable {
    var parameterSetGeneration: Int { get }
    func decode(_ frame: PlaybackFrame, into store: PaneStore) throws
    func reset()
}

/// VideoToolbox-backed decoder for a single playback pane.
/// Parses Annex-B access units, merges partial parameter-set updates by NALU type,
/// recreates the decompression session only on a complete changed set, invalidates
/// sessions outside the lock, and enforces software decoding for HEVC by default per D-02.
public final class VideoToolboxPaneDecoder: PaneDecoderProtocol, @unchecked Sendable {
    public let codec: PaneCodec
    public let allowHardwareHEVC: Bool

    private final class DecodeOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var _called = false
        private var _status: OSStatus = noErr
        private var _hasImage = false

        func record(status: OSStatus, hasImage: Bool) {
            lock.lock()
            _called = true
            _status = status
            _hasImage = hasImage
            lock.unlock()
        }

        var snapshot: (called: Bool, status: OSStatus, hasImage: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (_called, _status, _hasImage)
        }
    }

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var cachedParameterSets: [UInt8: Data] = [:]
    private var lastCompleteParameterSets: [UInt8: Data] = [:]
    private var _parameterSetGeneration: Int = 0
    private var nextSequence: UInt64 = 0

    public init(codec: PaneCodec = .hevc, allowHardwareHEVC: Bool = false) {
        self.codec = codec
        self.allowHardwareHEVC = allowHardwareHEVC
    }

    deinit {
        reset()
    }

    public var parameterSetGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return _parameterSetGeneration
    }

    public func reset() {
        lock.lock()
        let oldSession = session
        session = nil
        formatDescription = nil
        cachedParameterSets.removeAll()
        lastCompleteParameterSets.removeAll()
        _parameterSetGeneration += 1
        lock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }
    }

    public func decode(_ frame: PlaybackFrame, into store: PaneStore) throws {
        let nalUnits = Self.splitAnnexBNALUs(frame.accessUnit)
        let incomingParamSets = Self.extractParameterSetsByType(from: nalUnits, codec: codec)
        let vclUnits = Self.extractVCLUnits(from: nalUnits, codec: codec)

        var oldSessionToInvalidate: VTDecompressionSession?
        defer {
            if let oldSessionToInvalidate {
                VTDecompressionSessionInvalidate(oldSessionToInvalidate)
            }
        }

        var activeSession: VTDecompressionSession?
        var activeFormatDescription: CMVideoFormatDescription?
        var generationForFrame: Int = 0
        var sessionToRebuildFrom: CMVideoFormatDescription?

        lock.lock()
        if !incomingParamSets.isEmpty {
            for (naluType, data) in incomingParamSets {
                cachedParameterSets[naluType] = data
            }
            let required = codec.requiredParameterSetTypes
            let isComplete = required.allSatisfy { cachedParameterSets[$0] != nil }
            if isComplete && cachedParameterSets != lastCompleteParameterSets {
                let orderedSets = required.compactMap { cachedParameterSets[$0] }
                let newFormat: CMVideoFormatDescription
                do {
                    newFormat = try Self.makeFormatDescription(parameterSets: orderedSets, codec: codec)
                } catch {
                    lock.unlock()
                    throw error
                }
                oldSessionToInvalidate = session
                session = nil
                formatDescription = newFormat
                lastCompleteParameterSets = cachedParameterSets
                _parameterSetGeneration += 1
                sessionToRebuildFrom = newFormat
            }
        }

        activeFormatDescription = formatDescription
        activeSession = session
        generationForFrame = _parameterSetGeneration
        if activeSession == nil, let fmt = activeFormatDescription {
            sessionToRebuildFrom = fmt
        }
        lock.unlock()

        // Invalidate any displaced session strictly outside self.lock.
        if let old = oldSessionToInvalidate {
            oldSessionToInvalidate = nil
            VTDecompressionSessionInvalidate(old)
        }

        guard let fmt = activeFormatDescription else {
            return
        }

        if activeSession == nil, let rebuildFmt = sessionToRebuildFrom {
            let newSession = try Self.makeSession(
                formatDescription: rebuildFmt,
                codec: codec,
                allowHardwareHEVC: allowHardwareHEVC
            )
            lock.lock()
            if session == nil && formatDescription === rebuildFmt {
                session = newSession
                activeSession = newSession
            } else {
                // Another thread rebuilt or reset while we created the session.
                activeSession = session
                oldSessionToInvalidate = newSession
            }
            lock.unlock()
        }

        guard let decodeSession = activeSession, !vclUnits.isEmpty else {
            return
        }

        let avccData = try Self.makeLengthPrefixedData(from: vclUnits)
        let sampleBuffer = try Self.makeSampleBuffer(
            data: avccData,
            formatDescription: fmt,
            presentationTime: frame.time
        )

        let outcome = DecodeOutcome()
        var infoFlags = VTDecodeInfoFlags()
        let submitStatus = VTDecompressionSessionDecodeFrame(
            decodeSession,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            outcome.record(status: status, hasImage: imageBuffer != nil)
        }

        guard submitStatus == noErr else {
            throw PaneDecoderError.decodeFailed(submitStatus)
        }

        VTDecompressionSessionWaitForAsynchronousFrames(decodeSession)
        let result = outcome.snapshot
        guard result.called else {
            throw PaneDecoderError.decodeFailed(-1)
        }
        guard result.status == noErr else {
            throw PaneDecoderError.decodeFailed(result.status)
        }
        guard result.hasImage else {
            return
        }

        let seq: UInt64
        lock.lock()
        nextSequence &+= 1
        seq = nextSequence
        lock.unlock()

        store.recordDecoded(
            DecodedFrameRecord(
                sequence: seq,
                time: frame.time,
                isKeyframe: frame.isKeyframe,
                parameterSetGeneration: generationForFrame
            )
        )
        store.trimDecoded(at: frame.time)
    }

    // MARK: - VideoToolbox helpers

    private static func makeSession(
        formatDescription: CMVideoFormatDescription,
        codec: PaneCodec,
        allowHardwareHEVC: Bool
    ) throws -> VTDecompressionSession {
        var decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: false
        ]
        if codec == .hevc && !allowHardwareHEVC {
            decoderSpec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = false
        }

        let imageAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]

        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: imageAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let sessionOut else {
            throw PaneDecoderError.sessionCreationFailed(status)
        }
        return sessionOut
    }

    private static func makeFormatDescription(
        parameterSets: [Data],
        codec: PaneCodec
    ) throws -> CMVideoFormatDescription {
        guard !parameterSets.isEmpty else {
            throw PaneDecoderError.invalidInput
        }
        var descriptionOut: CMVideoFormatDescription?
        let status: OSStatus = try withPointerArray(parameterSets) { pointers, sizes in
            switch codec {
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &descriptionOut
                )
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &descriptionOut
                )
            }
        }
        guard status == noErr, let descriptionOut else {
            throw PaneDecoderError.formatDescriptionCreationFailed(status)
        }
        return descriptionOut
    }

    private static func withPointerArray<R>(
        _ items: [Data],
        body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) throws -> R {
        func recurse(
            index: Int,
            pointers: inout [UnsafePointer<UInt8>],
            sizes: inout [Int]
        ) throws -> R {
            if index == items.count {
                return body(pointers, sizes)
            }
            guard !items[index].isEmpty else {
                throw PaneDecoderError.invalidInput
            }
            return try items[index].withUnsafeBytes { rawBuffer in
                guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    throw PaneDecoderError.invalidInput
                }
                pointers.append(ptr)
                sizes.append(rawBuffer.count)
                return try recurse(index: index + 1, pointers: &pointers, sizes: &sizes)
            }
        }
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(items.count)
        sizes.reserveCapacity(items.count)
        return try recurse(index: 0, pointers: &pointers, sizes: &sizes)
    }

    private static func makeSampleBuffer(
        data: Data,
        formatDescription: CMVideoFormatDescription,
        presentationTime: Double
    ) throws -> CMSampleBuffer {
        guard !data.isEmpty else {
            throw PaneDecoderError.invalidInput
        }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == noErr, let blockBuffer else {
            throw PaneDecoderError.sampleBufferCreationFailed(createStatus)
        }

        let copyStatus: OSStatus = try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                throw PaneDecoderError.invalidInput
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == noErr else {
            throw PaneDecoderError.sampleBufferCreationFailed(copyStatus)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: presentationTime, preferredTimescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            throw PaneDecoderError.sampleBufferCreationFailed(sbStatus)
        }
        return sampleBuffer
    }

    // MARK: - Annex-B helpers

    private static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var starts: [(offset: Int, length: Int)] = []
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 3 < count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var result: [Data] = []
        result.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let naluStart = starts[idx].offset + starts[idx].length
            let naluEnd = idx + 1 < starts.count ? starts[idx + 1].offset : count
            if naluEnd > naluStart {
                result.append(Data(bytes[naluStart..<naluEnd]))
            }
        }
        return result
    }

    private static func extractParameterSetsByType(from nalus: [Data], codec: PaneCodec) -> [UInt8: Data] {
        var result: [UInt8: Data] = [:]
        for nalu in nalus {
            guard let first = nalu.first else { continue }
            switch codec {
            case .hevc:
                let type = (first >> 1) & 0x3F
                if type == 32 || type == 33 || type == 34 {
                    result[type] = nalu
                }
            case .h264:
                let type = first & 0x1F
                if type == 7 || type == 8 {
                    result[type] = nalu
                }
            }
        }
        return result
    }

    private static func extractVCLUnits(from nalus: [Data], codec: PaneCodec) -> [Data] {
        nalus.filter { nalu in
            guard let first = nalu.first else { return false }
            switch codec {
            case .hevc:
                let type = (first >> 1) & 0x3F
                return type <= 31
            case .h264:
                let type = first & 0x1F
                return type >= 1 && type <= 5
            }
        }
    }

    private static func makeLengthPrefixedData(from nalus: [Data]) throws -> Data {
        var out = Data()
        for nalu in nalus {
            guard let naluLength = UInt32(exactly: nalu.count) else {
                throw PaneDecoderError.invalidInput
            }
            var length = naluLength.bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(nalu)
        }
        return out
    }
}
