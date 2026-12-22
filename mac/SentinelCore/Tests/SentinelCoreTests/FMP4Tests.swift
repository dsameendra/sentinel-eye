// U-31 / AC-302 / W-006 (M100 on BoxBuffer & FMP4Demuxer byte-offset logic):
// Fail-first unit tests using synthetic byte-constructed ISO BMFF vectors only (never real footage).
//
// Exact public Swift API contract expected in SentinelCore:
//
//   // mac/SentinelCore/Sources/SentinelCore/Live/BoxBuffer.swift
//   public struct RawBox: Equatable, Sendable {
//       public let type: String
//       public let headerSize: Int
//       public let totalSize: Int
//       public let data: Data
//       public var payload: Data { Data(data.dropFirst(headerSize)) }
//       public init(type: String, headerSize: Int, totalSize: Int, data: Data)
//   }
//
//   public enum FMP4DemuxError: Error, Equatable, Sendable {
//       case zeroSizeBox
//       case invalidBoxSize(UInt64)
//       case boxTooLarge(UInt64)
//       case bufferOverflow(Int)
//       case missingMdat
//       case malformedBox(String)
//       case unsupportedCodec(String)
//   }
//
//   public struct BoxBuffer: Sendable {
//       public static let defaultMaxBoxSize: Int = 64 * 1024 * 1024
//       public static let defaultMaxBufferedBytes: Int = 64 * 1024 * 1024
//       public var bufferedCount: Int { get }
//       public init(
//           maxBoxSize: Int = BoxBuffer.defaultMaxBoxSize,
//           maxBufferedBytes: Int = BoxBuffer.defaultMaxBufferedBytes
//       )
//       public mutating func push(_ chunk: Data) throws -> [RawBox]
//       public mutating func reset()
//   }
//
//   // mac/SentinelCore/Sources/SentinelCore/Live/FMP4Demuxer.swift
//   public enum VideoCodec: String, Equatable, Sendable {
//       case h264
//       case h265
//   }
//
//   public struct FMP4Config: Equatable, Sendable {
//       public let codec: VideoCodec
//       public let sampleEntryType: String
//       public let configRecord: Data
//       public let nalLengthSize: Int
//       public let timescale: UInt32
//       public let width: UInt16
//       public let height: UInt16
//       public let preferSoftwareDecode: Bool
//       public let defaultSampleDuration: UInt32
//       public let defaultSampleSize: UInt32
//       public let defaultSampleFlags: UInt32
//       public func makeFormatDescription() throws -> CMVideoFormatDescription
//   }
//
//   public struct FMP4Sample: Equatable, Sendable {
//       public let data: Data
//       public let pts: Int64
//       public let dts: Int64
//       public let duration: UInt32
//       public let flags: UInt32
//       public let isKeyframe: Bool
//       public let timescale: UInt32
//   }
//
//   public enum FMP4Event: Equatable, Sendable {
//       case config(FMP4Config)
//       case sample(FMP4Sample)
//   }
//
//   public struct FMP4Demuxer: Sendable {
//       public var currentConfig: FMP4Config? { get }
//       public var hasSeenKeyframe: Bool { get }
//       public init(
//           maxBoxSize: Int = BoxBuffer.defaultMaxBoxSize,
//           maxBufferedBytes: Int = BoxBuffer.defaultMaxBufferedBytes
//       )
//       public mutating func push(_ chunk: Data) throws -> [FMP4Event]
//       public mutating func reset()
//   }

import CoreMedia
import Foundation
import Testing
@testable import SentinelCore

// MARK: - Synthetic ISO BMFF builders (no real footage)

private enum SyntheticFMP4 {
    static func be16(_ v: UInt16) -> Data {
        Data([UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func be32(_ v: UInt32) -> Data {
        Data([
            UInt8((v >> 24) & 0xFF),
            UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF),
            UInt8(v & 0xFF),
        ])
    }

    static func be64(_ v: UInt64) -> Data {
        be32(UInt32((v >> 32) & 0xFFFF_FFFF)) + be32(UInt32(v & 0xFFFF_FFFF))
    }

    static func box(_ type: String, _ payload: Data) -> Data {
        precondition(type.utf8.count == 4)
        let size = UInt32(8 + payload.count)
        return be32(size) + Data(type.utf8) + payload
    }

    static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ payload: Data) -> Data {
        let vf = (UInt32(version) << 24) | (flags & 0x00FF_FFFF)
        return box(type, be32(vf) + payload)
    }

    static func largeBox(_ type: String, _ payload: Data) -> Data {
        precondition(type.utf8.count == 4)
        let size = UInt64(16 + payload.count)
        return be32(1) + Data(type.utf8) + be64(size) + payload
    }

    static func ftyp() -> Data {
        box("ftyp", Data("isom".utf8) + be32(0) + Data("isomiso6mp41".utf8))
    }

    /// Minimal valid H.264 avcC record (Baseline/Main 1280x720 synthetic SPS/PPS).
    static func syntheticAVCC(nalLengthMinusOne: UInt8 = 3) -> Data {
        let sps = Data([0x67, 0x64, 0x00, 0x29, 0xAC, 0xD9, 0x40, 0x50, 0x05, 0xBB, 0x01, 0x10])
        let pps = Data([0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0])
        var d = Data()
        d.append(1) // configurationVersion
        d.append(0x64) // AVCProfileIndication
        d.append(0x00) // profile_compatibility
        d.append(0x29) // AVCLevelIndication
        d.append(0xFC | (nalLengthMinusOne & 0x03)) // byte 4: lengthSizeMinusOne
        d.append(0xE1) // numOfSequenceParameterSets = 1
        d.append(be16(UInt16(sps.count)))
        d.append(sps)
        d.append(1) // numOfPictureParameterSets = 1
        d.append(be16(UInt16(pps.count)))
        d.append(pps)
        return d
    }

    /// Minimal valid H.265 hvcC record with configurable lengthSizeMinusOne at byte 21.
    static func syntheticHVCC(nalLengthMinusOne: UInt8 = 3) -> Data {
        var d = Data()
        d.append(1) // configurationVersion
        d.append(0x01) // general_profile_space/tier/profile_idc (Main)
        d.append(be32(0x6000_0000)) // general_profile_compatibility_flags
        d.append(Data([0xB0, 0x00, 0x00, 0x00, 0x00, 0x00])) // general_constraint_indicator_flags
        d.append(153) // general_level_idc (L5.1)
        d.append(be16(0xF000)) // min_spatial_segmentation_idc
        d.append(0xFC) // parallelismType
        d.append(0xFD) // chromaFormat (4:2:0)
        d.append(0xF8) // bitDepthLumaMinus8
        d.append(0xF8) // bitDepthChromaMinus8
        d.append(be16(0)) // avgFrameRate
        d.append(0x00 | (nalLengthMinusOne & 0x03)) // byte 21: lengthSizeMinusOne
        // minimal arrays (VPS, SPS, PPS)
        let vps = Data([0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xB0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x99, 0xAC, 0x09])
        let sps = Data([0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xB0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x99, 0xA0, 0x02, 0x80, 0x80, 0x2E, 0x1F, 0x13, 0x96, 0xBB, 0x93, 0x24])
        let pps = Data([0x44, 0x01, 0xC0, 0xF2, 0xF0, 0x3C, 0x90])
        d.append(3) // numOfArrays
        // VPS array
        d.append(0xA0) // type 32
        d.append(be16(1))
        d.append(be16(UInt16(vps.count)))
        d.append(vps)
        // SPS array
        d.append(0xA1) // type 33
        d.append(be16(1))
        d.append(be16(UInt16(sps.count)))
        d.append(sps)
        // PPS array
        d.append(0xA2) // type 34
        d.append(be16(1))
        d.append(be16(UInt16(pps.count)))
        d.append(pps)
        return d
    }

    static func sampleEntry(
        type: String,
        width: UInt16,
        height: UInt16,
        configBoxType: String,
        configPayload: Data
    ) -> Data {
        var entry = Data()
        entry.append(Data(repeating: 0, count: 6)) // reserved
        entry.append(be16(1)) // data_reference_index
        entry.append(Data(repeating: 0, count: 16)) // pre_defined + reserved
        entry.append(be16(width))
        entry.append(be16(height))
        entry.append(be32(0x0048_0000)) // horizresolution 72 dpi
        entry.append(be32(0x0048_0000)) // vertresolution 72 dpi
        entry.append(be32(0)) // reserved
        entry.append(be16(1)) // frame_count
        entry.append(Data(repeating: 0, count: 32)) // compressorname
        entry.append(be16(0x0018)) // depth
        entry.append(be16(0xFFFF)) // pre_defined = -1
        precondition(entry.count == 78, "VisualSampleEntry header must be 78 bytes")
        entry.append(box(configBoxType, configPayload))
        return box(type, entry)
    }

    static func moov(
        sampleEntryType: String = "avc1",
        configBoxType: String = "avcC",
        configPayload: Data,
        width: UInt16 = 1280,
        height: UInt16 = 720,
        timescale: UInt32 = 90_000,
        trexDuration: UInt32 = 3_600,
        trexSize: UInt32 = 0,
        trexFlags: UInt32 = 0x0001_0000
    ) -> Data {
        var mvhdBody = Data()
        mvhdBody.append(be32(0)) // creation_time
        mvhdBody.append(be32(0)) // modification_time
        mvhdBody.append(be32(timescale))
        mvhdBody.append(be32(0)) // duration
        mvhdBody.append(be32(0x0001_0000)) // rate 1.0
        mvhdBody.append(be16(0x0100)) // volume 1.0
        mvhdBody.append(Data(repeating: 0, count: 10)) // reserved
        mvhdBody.append(Data(repeating: 0, count: 36)) // matrix
        mvhdBody.append(Data(repeating: 0, count: 24)) // pre_defined
        mvhdBody.append(be32(2)) // next_track_id
        let mvhd = fullBox("mvhd", version: 0, flags: 0, mvhdBody)

        var mdhdBody = Data()
        mdhdBody.append(be32(0)) // creation_time
        mdhdBody.append(be32(0)) // modification_time
        mdhdBody.append(be32(timescale))
        mdhdBody.append(be32(0)) // duration
        mdhdBody.append(be16(0x55C4)) // language
        mdhdBody.append(be16(0)) // pre_defined
        let mdhd = fullBox("mdhd", version: 0, flags: 0, mdhdBody)

        let entry = sampleEntry(
            type: sampleEntryType,
            width: width,
            height: height,
            configBoxType: configBoxType,
            configPayload: configPayload
        )
        let stsd = fullBox("stsd", version: 0, flags: 0, be32(1) + entry)
        let stbl = box("stbl", stsd)
        let minf = box("minf", stbl)
        let mdia = box("mdia", mdhd + minf)
        let trak = box("trak", mdia)

        var trexBody = Data()
        trexBody.append(be32(1)) // track_id
        trexBody.append(be32(1)) // default_sample_description_index
        trexBody.append(be32(trexDuration))
        trexBody.append(be32(trexSize))
        trexBody.append(be32(trexFlags))
        let trex = fullBox("trex", version: 0, flags: 0, trexBody)
        let mvex = box("mvex", trex)

        return box("moov", mvhd + trak + mvex)
    }

    struct TrunSample {
        let duration: UInt32?
        let size: UInt32?
        let flags: UInt32?
        let ctsOffset: Int32?
    }

    static func fragment(
        seq: UInt32 = 1,
        tfdtVersion: UInt8 = 0,
        baseDecodeTime: UInt64,
        tfhdFlags: UInt32 = 0x020038,
        defaultDuration: UInt32? = 3_600,
        defaultSize: UInt32? = nil,
        defaultFlags: UInt32? = 0,
        trunFlags: UInt32 = 0x000001,
        trunSamples: [TrunSample] = [],
        sampleCount: UInt32 = 1,
        payload: Data
    ) -> (moof: Data, mdat: Data) {
        let mfhd = fullBox("mfhd", version: 0, flags: 0, be32(seq))

        var tfhdBody = be32(1) // track_id
        if (tfhdFlags & 0x08) != 0, let d = defaultDuration { tfhdBody.append(be32(d)) }
        if (tfhdFlags & 0x10) != 0, let s = defaultSize { tfhdBody.append(be32(s)) }
        if (tfhdFlags & 0x20) != 0, let f = defaultFlags { tfhdBody.append(be32(f)) }
        let tfhd = fullBox("tfhd", version: 0, flags: tfhdFlags, tfhdBody)

        let tfdtBody = tfdtVersion == 1 ? be64(baseDecodeTime) : be32(UInt32(truncatingIfNeeded: baseDecodeTime))
        let tfdt = fullBox("tfdt", version: tfdtVersion, flags: 0, tfdtBody)

        // Compute trun size to place data_offset pointing right at mdat payload.
        let count = trunSamples.isEmpty ? sampleCount : UInt32(trunSamples.count)
        var trunEntries = Data()
        for s in trunSamples {
            if (trunFlags & 0x100) != 0 { trunEntries.append(be32(s.duration ?? 0)) }
            if (trunFlags & 0x200) != 0 { trunEntries.append(be32(s.size ?? 0)) }
            if (trunFlags & 0x400) != 0 { trunEntries.append(be32(s.flags ?? 0)) }
            if (trunFlags & 0x800) != 0 { trunEntries.append(be32(UInt32(bitPattern: s.ctsOffset ?? 0))) }
        }
        let hasDataOffset = (trunFlags & 0x001) != 0
        let trunBodySize = 4 + (hasDataOffset ? 4 : 0) + trunEntries.count
        let trunBoxSize = 12 + trunBodySize
        let trafSize = 8 + tfhd.count + tfdt.count + trunBoxSize
        let moofSize = 8 + mfhd.count + trafSize
        let dataOffset = UInt32(moofSize + 8) // start of mdat payload

        var trunBody = be32(count)
        if hasDataOffset { trunBody.append(be32(dataOffset)) }
        trunBody.append(trunEntries)
        let trun = fullBox("trun", version: 1, flags: trunFlags, trunBody)

        let traf = box("traf", tfhd + tfdt + trun)
        let moof = box("moof", mfhd + traf)
        let mdat = box("mdat", payload)
        return (moof, mdat)
    }
}

// MARK: - BoxBuffer tests (M100)

@Suite("FMP4: BoxBuffer (AC-302a, AC-302f)")
struct BoxBufferTests {
    @Test("single complete non-moof box emits immediately")
    func singleCompleteBox() throws {
        var buf = BoxBuffer()
        let ftyp = SyntheticFMP4.ftyp()
        let boxes = try buf.push(ftyp)
        #expect(boxes.count == 1)
        #expect(boxes[0].type == "ftyp")
        #expect(boxes[0].headerSize == 8)
        #expect(boxes[0].totalSize == ftyp.count)
        #expect(boxes[0].data == ftyp)
        #expect(buf.bufferedCount == 0)
    }

    @Test("never ends on a bare moof without its matching mdat")
    func neverEndsOnBareMoof() throws {
        var buf = BoxBuffer()
        let frag = SyntheticFMP4.fragment(baseDecodeTime: 0, defaultSize: 4, payload: Data([1, 2, 3, 4]))

        // Feed only moof -> must stay buffered
        let first = try buf.push(frag.moof)
        #expect(first.isEmpty)
        #expect(buf.bufferedCount == frag.moof.count)

        // Feed half of mdat -> still buffered
        let split = frag.mdat.count / 2
        let second = try buf.push(Data(frag.mdat.prefix(split)))
        #expect(second.isEmpty)
        #expect(buf.bufferedCount == frag.moof.count + split)

        // Feed remainder of mdat -> both moof and mdat emit together
        let third = try buf.push(Data(frag.mdat.suffix(from: split)))
        #expect(third.map(\.type) == ["moof", "mdat"])
        #expect(third[0].data == frag.moof)
        #expect(third[1].data == frag.mdat)
        #expect(buf.bufferedCount == 0)
    }

    @Test("ftyp + bare moof emits ftyp only and holds moof until mdat arrives")
    func ftypPlusBareMoofHoldsMoof() throws {
        var buf = BoxBuffer()
        let ftyp = SyntheticFMP4.ftyp()
        let frag = SyntheticFMP4.fragment(baseDecodeTime: 0, defaultSize: 4, payload: Data([9, 8, 7, 6]))

        let out1 = try buf.push(ftyp + frag.moof)
        #expect(out1.map(\.type) == ["ftyp"])
        #expect(buf.bufferedCount == frag.moof.count)

        let out2 = try buf.push(frag.mdat)
        #expect(out2.map(\.type) == ["moof", "mdat"])
        #expect(buf.bufferedCount == 0)
    }

    @Test("split box across 1-byte chunks yields identical result to whole push")
    func byteByByteChunks() throws {
        let ftyp = SyntheticFMP4.ftyp()
        let frag = SyntheticFMP4.fragment(baseDecodeTime: 100, defaultSize: 5, payload: Data([1, 2, 3, 4, 5]))
        let stream = ftyp + frag.moof + frag.mdat

        var whole = BoxBuffer()
        let wholeBoxes = try whole.push(stream)

        var trickle = BoxBuffer()
        var trickleBoxes: [RawBox] = []
        for byte in stream {
            trickleBoxes.append(contentsOf: try trickle.push(Data([byte])))
        }

        #expect(trickleBoxes == wholeBoxes)
        #expect(trickle.bufferedCount == 0)
    }

    @Test("one message holding multiple boxes and one box split over 3 messages")
    func multiBoxAndThreeWaySplit() throws {
        let b1 = SyntheticFMP4.box("free", Data([1, 2, 3, 4]))
        let b2 = SyntheticFMP4.box("skip", Data([5, 6, 7, 8, 9, 10]))
        let combined = b1 + b2

        var buf1 = BoxBuffer()
        let out1 = try buf1.push(combined)
        #expect(out1.map(\.type) == ["free", "skip"])

        let part1 = Data(b2.prefix(3))
        let part2 = Data(b2.dropFirst(3).prefix(4))
        let part3 = Data(b2.dropFirst(7))
        var buf2 = BoxBuffer()
        #expect(try buf2.push(part1).isEmpty)
        #expect(try buf2.push(part2).isEmpty)
        let out2 = try buf2.push(part3)
        #expect(out2 == [out1[1]])
    }

    @Test("extended 64-bit box size (size == 1) parses headerSize == 16")
    func extendedBoxSize() throws {
        let large = SyntheticFMP4.largeBox("free", Data([0xAA, 0xBB, 0xCC, 0xDD]))
        var buf = BoxBuffer()
        let boxes = try buf.push(large)
        #expect(boxes.count == 1)
        #expect(boxes[0].type == "free")
        #expect(boxes[0].headerSize == 16)
        #expect(boxes[0].totalSize == 20)
        #expect(boxes[0].payload == Data([0xAA, 0xBB, 0xCC, 0xDD]))
    }

    @Test("zero-size box throws zeroSizeBox")
    func zeroSizeBoxThrows() {
        var buf = BoxBuffer()
        let bad = SyntheticFMP4.be32(0) + Data("moov".utf8)
        #expect(throws: FMP4DemuxError.zeroSizeBox) {
            _ = try buf.push(bad)
        }
    }

    @Test("invalid small box size (< 8 or large < 16) throws invalidBoxSize")
    func invalidSmallBoxSizeThrows() {
        var buf1 = BoxBuffer()
        let small = SyntheticFMP4.be32(4) + Data("free".utf8)
        #expect(throws: FMP4DemuxError.invalidBoxSize(4)) {
            _ = try buf1.push(small)
        }

        var buf2 = BoxBuffer()
        let smallLarge = SyntheticFMP4.be32(1) + Data("free".utf8) + SyntheticFMP4.be64(12)
        #expect(throws: FMP4DemuxError.invalidBoxSize(12)) {
            _ = try buf2.push(smallLarge)
        }
    }

    @Test("oversized box exceeding maxBoxSize throws boxTooLarge")
    func oversizedBoxThrows() {
        var buf = BoxBuffer(maxBoxSize: 1024, maxBufferedBytes: 2048)
        let huge = SyntheticFMP4.be32(2048) + Data("mdat".utf8)
        #expect(throws: FMP4DemuxError.boxTooLarge(2048)) {
            _ = try buf.push(huge)
        }
    }

    @Test("buffered bytes exceeding maxBufferedBytes throws bufferOverflow")
    func bufferOverflowThrows() {
        var buf = BoxBuffer(maxBoxSize: 4096, maxBufferedBytes: 64)
        let partial = SyntheticFMP4.be32(200) + Data("mdat".utf8) + Data(repeating: 0, count: 60)
        #expect(throws: FMP4DemuxError.bufferOverflow(68)) {
            _ = try buf.push(partial)
        }
    }

    @Test("reset clears buffered bytes cleanly")
    func resetClearsBuffer() throws {
        var buf = BoxBuffer()
        let partial = SyntheticFMP4.ftyp().prefix(6)
        #expect(try buf.push(Data(partial)).isEmpty)
        #expect(buf.bufferedCount == 6)
        buf.reset()
        #expect(buf.bufferedCount == 0)
        let out = try buf.push(SyntheticFMP4.ftyp())
        #expect(out.count == 1)
        #expect(out[0].type == "ftyp")
    }
}

// MARK: - FMP4Demuxer tests

@Suite("FMP4: FMP4Demuxer (AC-302b..g, D-02)")
struct FMP4DemuxerTests {
    @Test("H.264 init segment extracts verbatim avcC, nalLengthSize, dimensions, timescale, format description")
    func h264InitSegment() throws {
        let avcc = SyntheticFMP4.syntheticAVCC(nalLengthMinusOne: 3)
        let initSeg = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(
            sampleEntryType: "avc1",
            configBoxType: "avcC",
            configPayload: avcc,
            width: 1280,
            height: 720,
            timescale: 90_000,
            trexDuration: 3_600,
            trexSize: 0,
            trexFlags: 0x0001_0000
        )

        var demux = FMP4Demuxer()
        let events = try demux.push(initSeg)
        #expect(events.count == 1)
        guard case let .config(cfg) = events[0] else {
            Issue.record("expected .config event")
            return
        }
        #expect(cfg.codec == .h264)
        #expect(cfg.sampleEntryType == "avc1")
        #expect(cfg.configRecord == avcc)
        #expect(cfg.nalLengthSize == 4)
        #expect(cfg.timescale == 90_000)
        #expect(cfg.width == 1280)
        #expect(cfg.height == 720)
        #expect(cfg.preferSoftwareDecode == false)
        #expect(cfg.defaultSampleDuration == 3_600)
        #expect(cfg.defaultSampleFlags == 0x0001_0000)

        let fmtDesc = try cfg.makeFormatDescription()
        let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
        #expect(dims.width == 1280)
        #expect(dims.height == 720)
        #expect(CMFormatDescriptionGetMediaSubType(fmtDesc) == kCMVideoCodecType_H264)
    }

    @Test("H.265 init segment extracts verbatim hvcC, defaults to software decode per D-02")
    func h265InitSegmentSoftwareDefault() throws {
        let hvcc = SyntheticFMP4.syntheticHVCC(nalLengthMinusOne: 1) // 2-byte NAL lengths
        let initSeg = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(
            sampleEntryType: "hvc1",
            configBoxType: "hvcC",
            configPayload: hvcc,
            width: 1920,
            height: 1080,
            timescale: 90_000
        )

        var demux = FMP4Demuxer()
        let events = try demux.push(initSeg)
        #expect(events.count == 1)
        guard case let .config(cfg) = events[0] else {
            Issue.record("expected .config event")
            return
        }
        #expect(cfg.codec == .h265)
        #expect(cfg.sampleEntryType == "hvc1")
        #expect(cfg.configRecord == hvcc)
        #expect(cfg.nalLengthSize == 2)
        #expect(cfg.width == 1920)
        #expect(cfg.height == 1080)
        #expect(cfg.preferSoftwareDecode == true)

        let fmtDesc = try cfg.makeFormatDescription()
        let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
        #expect(dims.width == 1920)
        #expect(dims.height == 1080)
        #expect(CMFormatDescriptionGetMediaSubType(fmtDesc) == kCMVideoCodecType_HEVC)
    }

    @Test("second moov mid-stream emits a new config event")
    func secondMoovMidStream() throws {
        let avcc = SyntheticFMP4.syntheticAVCC()
        let init1 = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(
            sampleEntryType: "avc3",
            configBoxType: "avcC",
            configPayload: avcc,
            width: 640,
            height: 360,
            timescale: 90_000
        )
        let init2 = SyntheticFMP4.moov(
            sampleEntryType: "hev1",
            configBoxType: "hvcC",
            configPayload: SyntheticFMP4.syntheticHVCC(),
            width: 2560,
            height: 1440,
            timescale: 90_000
        )

        var demux = FMP4Demuxer()
        let ev1 = try demux.push(init1)
        let ev2 = try demux.push(init2)
        guard case let .config(c1) = ev1.first, case let .config(c2) = ev2.first else {
            Issue.record("expected two .config events")
            return
        }
        #expect(c1.sampleEntryType == "avc3")
        #expect(c1.width == 640)
        #expect(c2.sampleEntryType == "hev1")
        #expect(c2.codec == .h265)
        #expect(c2.width == 2560)
        #expect(c2.preferSoftwareDecode == true)
        #expect(demux.currentConfig == c2)
    }

    @Test("drops non-keyframes before first keyframe, then emits keyframe and delta samples")
    func keyframeGateAndRigShape() throws {
        let initSeg = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(
            configPayload: SyntheticFMP4.syntheticAVCC(),
            trexDuration: 3_600,
            trexSize: 0,
            trexFlags: 0x0001_0000
        )
        var demux = FMP4Demuxer()
        _ = try demux.push(initSeg)

        // Non-keyframe first (non-sync bit 0x00010000 set) -> must be dropped
        let pData = Data([0x00, 0x00, 0x00, 0x02, 0x41, 0x9A])
        let pFrag = SyntheticFMP4.fragment(
            seq: 1,
            tfdtVersion: 0,
            baseDecodeTime: 90_000,
            tfhdFlags: 0x020038,
            defaultDuration: 3_600,
            defaultSize: UInt32(pData.count),
            defaultFlags: 0x0001_0000,
            trunFlags: 0x000001,
            sampleCount: 1,
            payload: pData
        )
        let dropped = try demux.push(pFrag.moof + pFrag.mdat)
        #expect(dropped.isEmpty)
        #expect(demux.hasSeenKeyframe == false)

        // Keyframe (non-sync bit 0x00010000 clear) -> emitted
        let iData = Data([0x00, 0x00, 0x00, 0x02, 0x65, 0x88])
        let iFrag = SyntheticFMP4.fragment(
            seq: 2,
            tfdtVersion: 0,
            baseDecodeTime: 93_600,
            tfhdFlags: 0x020038,
            defaultDuration: 3_600,
            defaultSize: UInt32(iData.count),
            defaultFlags: 0x0000_0000,
            trunFlags: 0x000001,
            sampleCount: 1,
            payload: iData
        )
        let emittedI = try demux.push(iFrag.moof + iFrag.mdat)
        #expect(emittedI.count == 1)
        #expect(demux.hasSeenKeyframe == true)
        guard case let .sample(sI) = emittedI[0] else {
            Issue.record("expected keyframe sample")
            return
        }
        #expect(sI.isKeyframe == true)
        #expect(sI.pts == 93_600)
        #expect(sI.dts == 93_600)
        #expect(sI.duration == 3_600)
        #expect(sI.data == iData)

        // Subsequent non-keyframe -> emitted now that keyframe was seen
        let pFrag2 = SyntheticFMP4.fragment(
            seq: 3,
            tfdtVersion: 0,
            baseDecodeTime: 97_200,
            tfhdFlags: 0x020038,
            defaultDuration: 3_600,
            defaultSize: UInt32(pData.count),
            defaultFlags: 0x0001_0000,
            trunFlags: 0x000001,
            sampleCount: 1,
            payload: pData
        )
        let emittedP = try demux.push(pFrag2.moof + pFrag2.mdat)
        #expect(emittedP.count == 1)
        guard case let .sample(sP) = emittedP[0] else {
            Issue.record("expected P-frame sample")
            return
        }
        #expect(sP.isKeyframe == false)
        #expect(sP.pts == 97_200)
        #expect(sP.data == pData)
    }

    @Test("tfdt version 1 (64-bit) and trun per-sample duration/size/flags/ctsOffset")
    func tfdtV1AndTrunOverrides() throws {
        let initSeg = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(configPayload: SyntheticFMP4.syntheticAVCC())
        var demux = FMP4Demuxer()
        _ = try demux.push(initSeg)

        let base: UInt64 = 0x0000_0002_0000_0000 // > 32-bit!
        let s1Bytes = Data([1, 2, 3, 4])
        let s2Bytes = Data([5, 6, 7, 8, 9, 10])
        let frag = SyntheticFMP4.fragment(
            seq: 10,
            tfdtVersion: 1,
            baseDecodeTime: base,
            tfhdFlags: 0x020000, // default-base-is-moof only
            trunFlags: 0x000F01, // data_offset | duration | size | flags | ctsOffset
            trunSamples: [
                .init(duration: 3_000, size: UInt32(s1Bytes.count), flags: 0x0000_0000, ctsOffset: 600),
                .init(duration: 3_000, size: UInt32(s2Bytes.count), flags: 0x0001_0000, ctsOffset: -300),
            ],
            payload: s1Bytes + s2Bytes
        )

        let events = try demux.push(frag.moof + frag.mdat)
        #expect(events.count == 2)
        guard case let .sample(s1) = events[0], case let .sample(s2) = events[1] else {
            Issue.record("expected two samples")
            return
        }
        #expect(s1.isKeyframe == true)
        #expect(s1.dts == Int64(base))
        #expect(s1.pts == Int64(base) + 600)
        #expect(s1.duration == 3_000)
        #expect(s1.data == s1Bytes)

        #expect(s2.isKeyframe == false)
        #expect(s2.dts == Int64(base) + 3_000)
        #expect(s2.pts == Int64(base) + 3_000 - 300)
        #expect(s2.duration == 3_000)
        #expect(s2.data == s2Bytes)
    }

    @Test("moof split from mdat across separate push calls emits identical samples")
    func splitMoofAndMdatDemux() throws {
        let initSeg = SyntheticFMP4.ftyp() + SyntheticFMP4.moov(configPayload: SyntheticFMP4.syntheticAVCC())
        let payload = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let frag = SyntheticFMP4.fragment(
            tfdtVersion: 0,
            baseDecodeTime: 0,
            defaultDuration: 1_800,
            defaultSize: UInt32(payload.count),
            defaultFlags: 0,
            payload: payload
        )

        var demux = FMP4Demuxer()
        _ = try demux.push(initSeg)
        #expect(try demux.push(frag.moof).isEmpty)
        let events = try demux.push(frag.mdat)
        #expect(events.count == 1)
        guard case let .sample(s) = events[0] else {
            Issue.record("expected sample")
            return
        }
        #expect(s.data == payload)
        #expect(s.pts == 0)
    }

    @Test("unknown top-level boxes are safely skipped")
    func unknownBoxesSkipped() throws {
        let unknown = SyntheticFMP4.box("uuid", Data(repeating: 0x5A, count: 16))
        let initSeg = SyntheticFMP4.ftyp() + unknown + SyntheticFMP4.moov(configPayload: SyntheticFMP4.syntheticAVCC())
        var demux = FMP4Demuxer()
        let events = try demux.push(initSeg)
        #expect(events.count == 1)
        if case .config = events[0] {
            // ok
        } else {
            Issue.record("expected .config")
        }
    }
}
