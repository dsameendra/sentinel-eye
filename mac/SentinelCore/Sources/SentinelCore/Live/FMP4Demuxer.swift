import CoreMedia
import Foundation

/// Supported video codecs inside fragmented MP4 live streams.
public enum VideoCodec: String, Equatable, Sendable {
    case h264
    case h265
}

/// Video decoder configuration extracted from an fMP4 `moov` initialization segment.
public struct FMP4Config: Equatable, Sendable {
    public let codec: VideoCodec
    public let sampleEntryType: String
    public let configRecord: Data
    public let nalLengthSize: Int
    public let timescale: UInt32
    public let width: UInt16
    public let height: UInt16
    public let preferSoftwareDecode: Bool
    public let defaultSampleDuration: UInt32
    public let defaultSampleSize: UInt32
    public let defaultSampleFlags: UInt32

    public init(
        codec: VideoCodec,
        sampleEntryType: String,
        configRecord: Data,
        nalLengthSize: Int,
        timescale: UInt32,
        width: UInt16,
        height: UInt16,
        preferSoftwareDecode: Bool,
        defaultSampleDuration: UInt32,
        defaultSampleSize: UInt32,
        defaultSampleFlags: UInt32
    ) {
        self.codec = codec
        self.sampleEntryType = sampleEntryType
        self.configRecord = configRecord
        self.nalLengthSize = nalLengthSize
        self.timescale = timescale
        self.width = width
        self.height = height
        self.preferSoftwareDecode = preferSoftwareDecode
        self.defaultSampleDuration = defaultSampleDuration
        self.defaultSampleSize = defaultSampleSize
        self.defaultSampleFlags = defaultSampleFlags
    }

    /// Creates a `CMVideoFormatDescription` carrying the verbatim `avcC` or `hvcC`
    /// configuration record in `kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms`.
    public func makeFormatDescription() throws -> CMVideoFormatDescription {
        let codecType: CMVideoCodecType
        let atomKey: String
        switch codec {
        case .h264:
            codecType = kCMVideoCodecType_H264
            atomKey = "avcC"
        case .h265:
            codecType = kCMVideoCodecType_HEVC
            atomKey = "hvcC"
        }

        let atoms: [String: Any] = [atomKey: configRecord as CFData]
        let extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: atoms,
        ]

        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: Int32(width),
            height: Int32(height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            throw FMP4DemuxError.malformedBox("CMVideoFormatDescriptionCreate failed (\(status))")
        }
        return desc
    }
}

/// A single demuxed video sample extracted from an fMP4 `moof`/`mdat` fragment pair.
public struct FMP4Sample: Equatable, Sendable {
    public let data: Data
    public let pts: Int64
    public let dts: Int64
    public let duration: UInt32
    public let flags: UInt32
    public let isKeyframe: Bool
    public let timescale: UInt32

    public init(
        data: Data,
        pts: Int64,
        dts: Int64,
        duration: UInt32,
        flags: UInt32,
        isKeyframe: Bool,
        timescale: UInt32
    ) {
        self.data = data
        self.pts = pts
        self.dts = dts
        self.duration = duration
        self.flags = flags
        self.isKeyframe = isKeyframe
        self.timescale = timescale
    }
}

/// Events emitted by ``FMP4Demuxer``.
public enum FMP4Event: Equatable, Sendable {
    case config(FMP4Config)
    case sample(FMP4Sample)
}

/// Streaming fragmented MP4 (fMP4) demuxer backed by ``BoxBuffer``.
public struct FMP4Demuxer: Sendable {
    private static let nonSyncSampleFlag: UInt32 = 0x0001_0000
    /// go2rtc sends one sample per message; the cap stops a message of small samples from sizing a huge array.
    private static let maxSamplesPerPush = 1024

    private var boxBuffer: BoxBuffer
    private var pendingMoof: RawBox?
    public private(set) var currentConfig: FMP4Config?
    public private(set) var hasSeenKeyframe = false

    public init(
        maxBoxSize: Int = BoxBuffer.defaultMaxBoxSize,
        maxBufferedBytes: Int = BoxBuffer.defaultMaxBufferedBytes
    ) {
        self.boxBuffer = BoxBuffer(maxBoxSize: maxBoxSize, maxBufferedBytes: maxBufferedBytes)
    }

    public mutating func push(_ chunk: Data) throws -> [FMP4Event] {
        let boxes = try boxBuffer.push(chunk)
        var events: [FMP4Event] = []
        // Shared by all fragments of this push.
        var sampleBudget = Self.maxSamplesPerPush

        for box in boxes {
            switch box.type {
            case "moov":
                let cfg = try Self.parseMoov(box.payload)
                // A changed format rebuilds the decoder, which must start on a keyframe again.
                if cfg != currentConfig { hasSeenKeyframe = false }
                currentConfig = cfg
                events.append(.config(cfg))
            case "moof":
                pendingMoof = box
            case "mdat":
                guard let moof = pendingMoof else {
                    throw FMP4DemuxError.malformedBox("mdat without preceding moof")
                }
                pendingMoof = nil
                guard let config = currentConfig else {
                    throw FMP4DemuxError.malformedBox("fragment received before moov")
                }
                let samples = try Self.parseFragment(moof: moof, mdat: box, config: config, maxSamples: sampleBudget)
                sampleBudget -= samples.count
                for sample in samples {
                    if !hasSeenKeyframe {
                        guard sample.isKeyframe else { continue }
                        hasSeenKeyframe = true
                    }
                    events.append(.sample(sample))
                }
            default:
                // Unknown top-level boxes (`ftyp`, `free`, `skip`, `uuid`, etc.) are safely skipped.
                continue
            }
        }

        return events
    }

    public mutating func reset() {
        boxBuffer.reset()
        currentConfig = nil
        hasSeenKeyframe = false
    }

    // MARK: - Child box iteration

    private struct ChildBox {
        let type: String
        let payload: Data
    }

    private static func childBoxes(of data: Data) throws -> [ChildBox] {
        let base = data.startIndex
        let total = data.count
        var cursor = 0
        var result: [ChildBox] = []

        while cursor < total {
            guard result.count < BoxBuffer.maxBoxes else {
                throw FMP4DemuxError.malformedBox("too many child boxes")
            }
            let remaining = total - cursor
            guard remaining >= 8 else {
                throw FMP4DemuxError.malformedBox("truncated child box header")
            }

            let size32 = BoxBuffer.readUInt32BE(data, at: base + cursor)
            let type = String(decoding: data[(base + cursor + 4)..<(base + cursor + 8)], as: UTF8.self)

            if size32 == 0 {
                throw FMP4DemuxError.zeroSizeBox
            }

            let headerSize: Int
            let totalSize64: UInt64

            if size32 == 1 {
                guard remaining >= 16 else {
                    throw FMP4DemuxError.malformedBox("truncated extended child box header")
                }
                let largeSize = BoxBuffer.readUInt64BE(data, at: base + cursor + 8)
                guard largeSize >= 16 else {
                    throw FMP4DemuxError.invalidBoxSize(largeSize)
                }
                headerSize = 16
                totalSize64 = largeSize
            } else if size32 < 8 {
                throw FMP4DemuxError.invalidBoxSize(UInt64(size32))
            } else {
                headerSize = 8
                totalSize64 = UInt64(size32)
            }

            guard totalSize64 <= UInt64(remaining) else {
                throw FMP4DemuxError.malformedBox("child box \(type) exceeds parent bounds")
            }

            let totalSize = Int(totalSize64)
            let payloadStart = base + cursor + headerSize
            let payloadEnd = base + cursor + totalSize
            result.append(ChildBox(type: type, payload: Data(data[payloadStart..<payloadEnd])))
            cursor += totalSize
        }

        return result
    }

    // MARK: - moov parsing

    private static func parseMoov(_ payload: Data) throws -> FMP4Config {
        let children = try childBoxes(of: payload)

        var mvhdTimescale: UInt32 = 0
        var mdhdTimescale: UInt32 = 0
        var defaultDuration: UInt32 = 0
        var defaultSize: UInt32 = 0
        var defaultFlags: UInt32 = 0

        var foundCodec: VideoCodec?
        var foundEntryType: String?
        var foundConfigRecord: Data?
        var foundNalLengthSize = 4
        var foundWidth: UInt16 = 0
        var foundHeight: UInt16 = 0

        for child in children {
            switch child.type {
            case "mvhd":
                mvhdTimescale = try parseTimescale(from: child.payload, boxName: "mvhd")
            case "mvex":
                for mvexChild in try childBoxes(of: child.payload) where mvexChild.type == "trex" {
                    let trex = try parseTrex(mvexChild.payload)
                    defaultDuration = trex.duration
                    defaultSize = trex.size
                    defaultFlags = trex.flags
                }
            case "trak":
                if let info = try parseVideoTrack(child.payload) {
                    foundCodec = info.codec
                    foundEntryType = info.entryType
                    foundConfigRecord = info.configRecord
                    foundNalLengthSize = info.nalLengthSize
                    foundWidth = info.width
                    foundHeight = info.height
                    mdhdTimescale = info.timescale
                }
            default:
                continue
            }
        }

        guard let codec = foundCodec,
              let entryType = foundEntryType,
              let configRecord = foundConfigRecord
        else {
            throw FMP4DemuxError.unsupportedCodec("no supported video sample entry found in moov")
        }

        let timescale = mdhdTimescale != 0 ? mdhdTimescale : mvhdTimescale
        // CMTime's timescale is a positive Int32.
        guard timescale > 0, timescale <= UInt32(Int32.max) else {
            throw FMP4DemuxError.malformedBox("invalid timescale")
        }
        return FMP4Config(
            codec: codec,
            sampleEntryType: entryType,
            configRecord: configRecord,
            nalLengthSize: foundNalLengthSize,
            timescale: timescale,
            width: foundWidth,
            height: foundHeight,
            preferSoftwareDecode: codec == .h265,
            defaultSampleDuration: defaultDuration,
            defaultSampleSize: defaultSize,
            defaultSampleFlags: defaultFlags
        )
    }

    private struct VideoTrackInfo {
        let codec: VideoCodec
        let entryType: String
        let configRecord: Data
        let nalLengthSize: Int
        let width: UInt16
        let height: UInt16
        let timescale: UInt32
    }

    private static func parseVideoTrack(_ payload: Data) throws -> VideoTrackInfo? {
        for child in try childBoxes(of: payload) where child.type == "mdia" {
            var timescale: UInt32 = 0
            var sampleInfo: (VideoCodec, String, Data, Int, UInt16, UInt16)?

            for mdiaChild in try childBoxes(of: child.payload) {
                if mdiaChild.type == "mdhd" {
                    timescale = try parseTimescale(from: mdiaChild.payload, boxName: "mdhd")
                } else if mdiaChild.type == "minf" {
                    for minfChild in try childBoxes(of: mdiaChild.payload) where minfChild.type == "stbl" {
                        for stblChild in try childBoxes(of: minfChild.payload) where stblChild.type == "stsd" {
                            if let parsed = try parseStsd(stblChild.payload) {
                                sampleInfo = parsed
                            }
                        }
                    }
                }
            }

            if let info = sampleInfo {
                return VideoTrackInfo(
                    codec: info.0,
                    entryType: info.1,
                    configRecord: info.2,
                    nalLengthSize: info.3,
                    width: info.4,
                    height: info.5,
                    timescale: timescale
                )
            }
        }
        return nil
    }

    private static func parseStsd(_ payload: Data) throws -> (VideoCodec, String, Data, Int, UInt16, UInt16)? {
        guard payload.count >= 8 else {
            throw FMP4DemuxError.malformedBox("stsd too short")
        }
        let entriesData = Data(payload.dropFirst(8))
        for entry in try childBoxes(of: entriesData) {
            let codec: VideoCodec
            let expectedConfigBox: String
            switch entry.type {
            case "avc1", "avc3":
                codec = .h264
                expectedConfigBox = "avcC"
            case "hvc1", "hev1":
                codec = .h265
                expectedConfigBox = "hvcC"
            default:
                continue
            }

            guard entry.payload.count >= 78 else {
                throw FMP4DemuxError.malformedBox("\(entry.type) visual sample entry too short")
            }
            let base = entry.payload.startIndex
            let width = readUInt16BE(entry.payload, at: base + 24)
            let height = readUInt16BE(entry.payload, at: base + 26)
            let subBoxes = try childBoxes(of: Data(entry.payload.dropFirst(78)))

            guard let configBox = subBoxes.first(where: { $0.type == expectedConfigBox }) else {
                throw FMP4DemuxError.malformedBox("missing \(expectedConfigBox) inside \(entry.type)")
            }

            let record = configBox.payload
            let nalLengthSize: Int
            switch codec {
            case .h264:
                guard record.count >= 5 else {
                    throw FMP4DemuxError.malformedBox("avcC record too short")
                }
                nalLengthSize = Int(record[record.startIndex + 4] & 0x03) + 1
            case .h265:
                guard record.count >= 22 else {
                    throw FMP4DemuxError.malformedBox("hvcC record too short")
                }
                nalLengthSize = Int(record[record.startIndex + 21] & 0x03) + 1
            }

            return (codec, entry.type, record, nalLengthSize, width, height)
        }
        return nil
    }

    private static func parseTimescale(from payload: Data, boxName: String) throws -> UInt32 {
        guard payload.count >= 4 else {
            throw FMP4DemuxError.malformedBox("\(boxName) too short")
        }
        let base = payload.startIndex
        let version = payload[base]
        if version == 1 {
            guard payload.count >= 24 else {
                throw FMP4DemuxError.malformedBox("\(boxName) v1 too short")
            }
            return BoxBuffer.readUInt32BE(payload, at: base + 20)
        } else {
            guard payload.count >= 16 else {
                throw FMP4DemuxError.malformedBox("\(boxName) v0 too short")
            }
            return BoxBuffer.readUInt32BE(payload, at: base + 12)
        }
    }

    private static func parseTrex(_ payload: Data) throws -> (duration: UInt32, size: UInt32, flags: UInt32) {
        guard payload.count >= 24 else {
            throw FMP4DemuxError.malformedBox("trex too short")
        }
        let base = payload.startIndex
        return (
            duration: BoxBuffer.readUInt32BE(payload, at: base + 12),
            size: BoxBuffer.readUInt32BE(payload, at: base + 16),
            flags: BoxBuffer.readUInt32BE(payload, at: base + 20)
        )
    }

    // MARK: - moof/mdat parsing

    private static func parseFragment(
        moof: RawBox, mdat: RawBox, config: FMP4Config, maxSamples: Int
    ) throws -> [FMP4Sample] {
        var samples: [FMP4Sample] = []
        let moofChildren = try childBoxes(of: moof.payload)
        let mdatPayload = mdat.payload
        let mdatBase = mdatPayload.startIndex
        // Outside the loops: a run without data_offset continues where the previous run ended.
        var mdatOffset = 0
        // All runs together may not copy more than the mdat holds, so runs cannot overlap.
        var sampleBytes = 0

        for child in moofChildren where child.type == "traf" {
            let trafChildren = try childBoxes(of: child.payload)

            var defaultDuration = config.defaultSampleDuration
            var defaultSize = config.defaultSampleSize
            var defaultFlags = config.defaultSampleFlags
            var baseDecodeTime: UInt64 = 0

            for box in trafChildren {
                if box.type == "tfhd" {
                    let tfhd = try parseTfhd(box.payload)
                    if let d = tfhd.defaultDuration { defaultDuration = d }
                    if let s = tfhd.defaultSize { defaultSize = s }
                    if let f = tfhd.defaultFlags { defaultFlags = f }
                } else if box.type == "tfdt" {
                    baseDecodeTime = try parseTfdt(box.payload)
                }
            }

            var currentDTS = Int64(bitPattern: min(baseDecodeTime, UInt64(Int64.max)))

            for box in trafChildren where box.type == "trun" {
                let p = box.payload
                guard p.count >= 8 else {
                    throw FMP4DemuxError.malformedBox("trun too short")
                }
                let base = p.startIndex
                let version = p[base]
                let flags = readUInt24BE(p, at: base + 1)
                let sampleCount = BoxBuffer.readUInt32BE(p, at: base + 4)
                var cursor = 8

                if (flags & 0x000001) != 0 {
                    guard p.count - cursor >= 4 else {
                        throw FMP4DemuxError.malformedBox("trun missing data_offset")
                    }
                    let rawOffset = Int64(Int32(bitPattern: BoxBuffer.readUInt32BE(p, at: base + cursor)))
                    cursor += 4
                    let relOffset = rawOffset - Int64(moof.totalSize) - Int64(mdat.headerSize)
                    guard relOffset >= 0, relOffset <= Int64(mdatPayload.count) else {
                        throw FMP4DemuxError.malformedBox("trun data_offset out of bounds")
                    }
                    mdatOffset = Int(relOffset)
                }

                var firstSampleFlags: UInt32?
                if (flags & 0x000004) != 0 {
                    guard p.count - cursor >= 4 else {
                        throw FMP4DemuxError.malformedBox("trun missing first_sample_flags")
                    }
                    firstSampleFlags = BoxBuffer.readUInt32BE(p, at: base + cursor)
                    cursor += 4
                }

                let hasDuration = (flags & 0x000100) != 0
                let hasSize = (flags & 0x000200) != 0
                let hasFlags = (flags & 0x000400) != 0
                let hasCTSOffset = (flags & 0x000800) != 0

                let perEntryBytes = (hasDuration ? 4 : 0) + (hasSize ? 4 : 0) + (hasFlags ? 4 : 0) + (hasCTSOffset ? 4 : 0)
                guard Int(sampleCount) <= maxSamples - samples.count else {
                    throw FMP4DemuxError.malformedBox("too many samples in one push")
                }
                guard Int(sampleCount) * perEntryBytes <= p.count - cursor else {
                    throw FMP4DemuxError.malformedBox("trun sample entries exceed box size")
                }

                for idx in 0..<sampleCount {
                    let duration: UInt32
                    if hasDuration {
                        duration = BoxBuffer.readUInt32BE(p, at: base + cursor)
                        cursor += 4
                    } else {
                        duration = defaultDuration
                    }

                    let size: UInt32
                    if hasSize {
                        size = BoxBuffer.readUInt32BE(p, at: base + cursor)
                        cursor += 4
                    } else {
                        size = defaultSize
                    }

                    let sampleFlags: UInt32
                    if hasFlags {
                        sampleFlags = BoxBuffer.readUInt32BE(p, at: base + cursor)
                        cursor += 4
                    } else if idx == 0, let firstSampleFlags {
                        sampleFlags = firstSampleFlags
                    } else {
                        sampleFlags = defaultFlags
                    }

                    let ctsOffset: Int64
                    if hasCTSOffset {
                        let raw = BoxBuffer.readUInt32BE(p, at: base + cursor)
                        cursor += 4
                        ctsOffset = version == 0 ? Int64(raw) : Int64(Int32(bitPattern: raw))
                    } else {
                        ctsOffset = 0
                    }

                    // An empty sample is never real, and would let sample_count alone size the output.
                    guard size > 0 else {
                        throw FMP4DemuxError.malformedBox("empty sample")
                    }
                    let remainingBytes = mdatPayload.count - mdatOffset
                    guard UInt64(size) <= UInt64(remainingBytes) else {
                        throw FMP4DemuxError.malformedBox("sample payload exceeds mdat bounds")
                    }
                    sampleBytes += Int(size)
                    guard sampleBytes <= mdatPayload.count else {
                        throw FMP4DemuxError.malformedBox("samples exceed mdat payload")
                    }
                    let sampleEnd = mdatOffset + Int(size)
                    let sampleData = Data(mdatPayload[(mdatBase + mdatOffset)..<(mdatBase + sampleEnd)])
                    mdatOffset = sampleEnd

                    let (pts, ptsOverflow) = currentDTS.addingReportingOverflow(ctsOffset)
                    guard !ptsOverflow else {
                        throw FMP4DemuxError.malformedBox("sample pts overflow")
                    }

                    let isKeyframe = (sampleFlags & Self.nonSyncSampleFlag) == 0
                    samples.append(FMP4Sample(
                        data: sampleData,
                        pts: pts,
                        dts: currentDTS,
                        duration: duration,
                        flags: sampleFlags,
                        isKeyframe: isKeyframe,
                        timescale: config.timescale
                    ))

                    let (nextDTS, dtsOverflow) = currentDTS.addingReportingOverflow(Int64(duration))
                    guard !dtsOverflow else {
                        throw FMP4DemuxError.malformedBox("sample dts overflow")
                    }
                    currentDTS = nextDTS
                }
            }
        }

        return samples
    }

    private struct TfhdDefaults {
        let defaultDuration: UInt32?
        let defaultSize: UInt32?
        let defaultFlags: UInt32?
    }

    private static func parseTfhd(_ payload: Data) throws -> TfhdDefaults {
        guard payload.count >= 8 else {
            throw FMP4DemuxError.malformedBox("tfhd too short")
        }
        let base = payload.startIndex
        let flags = readUInt24BE(payload, at: base + 1)
        var cursor = 8

        // An absolute base offset cannot be mapped into a socket stream; go2rtc uses default-base-is-moof.
        if (flags & 0x000001) != 0 {
            throw FMP4DemuxError.malformedBox("tfhd base_data_offset is not supported")
        }
        if (flags & 0x000002) != 0 {
            guard payload.count - cursor >= 4 else {
                throw FMP4DemuxError.malformedBox("tfhd missing sample_description_index")
            }
            cursor += 4
        }

        var defaultDuration: UInt32?
        if (flags & 0x000008) != 0 {
            guard payload.count - cursor >= 4 else {
                throw FMP4DemuxError.malformedBox("tfhd missing default_sample_duration")
            }
            defaultDuration = BoxBuffer.readUInt32BE(payload, at: base + cursor)
            cursor += 4
        }

        var defaultSize: UInt32?
        if (flags & 0x000010) != 0 {
            guard payload.count - cursor >= 4 else {
                throw FMP4DemuxError.malformedBox("tfhd missing default_sample_size")
            }
            defaultSize = BoxBuffer.readUInt32BE(payload, at: base + cursor)
            cursor += 4
        }

        var defaultFlags: UInt32?
        if (flags & 0x000020) != 0 {
            guard payload.count - cursor >= 4 else {
                throw FMP4DemuxError.malformedBox("tfhd missing default_sample_flags")
            }
            defaultFlags = BoxBuffer.readUInt32BE(payload, at: base + cursor)
            cursor += 4
        }

        return TfhdDefaults(
            defaultDuration: defaultDuration,
            defaultSize: defaultSize,
            defaultFlags: defaultFlags
        )
    }

    private static func parseTfdt(_ payload: Data) throws -> UInt64 {
        guard payload.count >= 4 else {
            throw FMP4DemuxError.malformedBox("tfdt too short")
        }
        let base = payload.startIndex
        let version = payload[base]
        if version == 1 {
            guard payload.count >= 12 else {
                throw FMP4DemuxError.malformedBox("tfdt v1 too short")
            }
            return BoxBuffer.readUInt64BE(payload, at: base + 4)
        } else {
            guard payload.count >= 8 else {
                throw FMP4DemuxError.malformedBox("tfdt v0 too short")
            }
            return UInt64(BoxBuffer.readUInt32BE(payload, at: base + 4))
        }
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readUInt24BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 16)
            | (UInt32(data[offset + 1]) << 8)
            | UInt32(data[offset + 2])
    }
}
