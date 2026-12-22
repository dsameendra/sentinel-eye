// U-31: implementer's tests for the BoxBuffer and demuxer branches the frozen vectors do not reach (100 %
// mutation target). Synthetic byte-built ISO BMFF only.

import Foundation
import Testing
@testable import SentinelCore

private func be32(_ v: UInt32) -> Data {
    Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
}

private func be64(_ v: UInt64) -> Data {
    be32(UInt32(v >> 32)) + be32(UInt32(v & 0xFFFF_FFFF))
}

private func box(_ type: String, _ payload: Data = Data()) -> Data {
    be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
}

private func largeBox(_ type: String, _ payload: Data = Data()) -> Data {
    be32(1) + Data(type.utf8) + be64(UInt64(16 + payload.count)) + payload
}

/// `avcC` with NAL length size 4; `level` varies the record.
private func avcC(level: UInt8 = 0x29) -> Data { Data([1, 0x64, 0, level, 0xFF, 0xE0, 0]) }

private func sampleEntry(_ children: Data, type: String = "avc1") -> Data {
    var entry = Data(count: 78)
    entry[25] = 64
    entry[27] = 48
    return box(type, entry + children)
}

private func stsd(_ entry: Data) -> Data { box("stsd", be32(0) + be32(1) + entry) }

private func mdhd(version: UInt8 = 0, timescale: UInt32 = 90_000) -> Data {
    let times = version == 1 ? be64(0) + be64(0) : be32(0) + be32(0)
    let duration = version == 1 ? be64(0) : be32(0)
    return box("mdhd", be32(UInt32(version) << 24) + times + be32(timescale) + duration + be32(0))
}

private func trak(_ header: Data, _ table: Data) -> Data {
    box("trak", box("mdia", header + box("minf", box("stbl", table))))
}

private func moov(
    header: Data = mdhd(),
    table: Data = stsd(sampleEntry(box("avcC", avcC()))),
    extra: Data = Data()
) -> Data {
    box("moov", extra + trak(header, table))
}

private func trex(duration: UInt32, size: UInt32, flags: UInt32) -> Data {
    box("mvex", box("trex", be32(0) + be32(1) + be32(1) + be32(duration) + be32(size) + be32(flags)))
}

/// `tfhd` with the optional fields that are given, flags set to match.
private func tfhd(
    descriptionIndex: UInt32? = nil,
    duration: UInt32? = nil,
    size: UInt32? = nil,
    flags: UInt32? = nil
) -> Data {
    var bits: UInt32 = 0x02_0000
    var body = be32(1)
    for (bit, value) in [(0x2, descriptionIndex), (0x8, duration), (0x10, size), (0x20, flags)] {
        if let value {
            bits |= UInt32(bit)
            body += be32(value)
        }
    }
    return box("tfhd", be32(bits) + body)
}

/// One `moof`+`mdat`. `offset` is relative to the first byte of the `mdat` payload; nil omits data_offset.
private func fragment(
    header: Data = tfhd(size: 2, flags: 0),
    offset: Int? = 0,
    largeMdat: Bool = false,
    trunVersion: UInt8 = 0,
    trunFlags: UInt32 = 0,
    count: UInt32 = 1,
    trunFields: Data = Data(),
    payload: Data
) -> Data {
    func moof(dataOffset: UInt32) -> Data {
        var trun = be32(UInt32(trunVersion) << 24 | trunFlags | (offset == nil ? 0 : 1)) + be32(count)
        if offset != nil { trun += be32(dataOffset) }
        return box("moof", box("traf", header + box("trun", trun + trunFields)))
    }
    let headerSize = largeMdat ? 16 : 8
    let start = moof(dataOffset: 0).count + headerSize + (offset ?? 0)
    let mdat = largeMdat ? largeBox("mdat", payload) : box("mdat", payload)
    return moof(dataOffset: UInt32(bitPattern: Int32(start))) + mdat
}

private func samples(_ events: [FMP4Event]) -> [FMP4Sample] {
    events.compactMap { if case let .sample(s) = $0 { s } else { nil } }
}

private func ready(_ initSegment: Data = moov()) throws -> FMP4Demuxer {
    var demux = FMP4Demuxer()
    _ = try demux.push(initSegment)
    return demux
}

private func config(_ initSegment: Data) throws -> FMP4Config? {
    try ready(initSegment).currentConfig
}

@Suite("FMP4: BoxBuffer edges (AC-302a, AC-302f)")
struct BoxBufferEdgeTests {
    @Test("a moof followed by anything but mdat is missingMdat")
    func moofWithoutMdat() {
        var buffer = BoxBuffer()
        #expect(throws: FMP4DemuxError.missingMdat) {
            _ = try buffer.push(box("moof") + box("free"))
        }
    }

    @Test("the size and buffer caps are inclusive")
    func caps() throws {
        var exact = BoxBuffer(maxBoxSize: 32, maxBufferedBytes: 64)
        #expect(try exact.push(box("free", Data(count: 24))).count == 1)
        #expect(throws: FMP4DemuxError.boxTooLarge(33)) { _ = try exact.push(box("free", Data(count: 25))) }

        var held = BoxBuffer(maxBoxSize: 4096, maxBufferedBytes: 64)
        #expect(try held.push(be32(200) + Data("mdat".utf8) + Data(count: 56)).isEmpty)
        #expect(held.bufferedCount == 64)
        #expect(throws: FMP4DemuxError.bufferOverflow(65)) { _ = try held.push(Data(count: 1)) }

        var smallest = BoxBuffer(maxBoxSize: 16, maxBufferedBytes: 0)
        #expect(try smallest.push(largeBox("free")).count == 1)
    }

    @Test("empty boxes with 32-bit and 64-bit headers")
    func emptyBoxes() throws {
        var buffer = BoxBuffer()
        let boxes = try buffer.push(box("free") + largeBox("skip"))
        #expect(boxes.map(\.type) == ["free", "skip"])
        #expect(boxes.map(\.totalSize) == [8, 16])
        #expect(boxes.allSatisfy { $0.payload.isEmpty })
    }

    @Test("a moof and mdat with 64-bit sizes, one byte at a time")
    func largePairByteByByte() throws {
        var buffer = BoxBuffer()
        let stream = largeBox("moof", Data([1, 2])) + largeBox("mdat", Data([3, 4, 5]))
        var out: [RawBox] = []
        for (index, byte) in stream.enumerated() {
            out += try buffer.push(Data([byte]))
            if index < stream.count - 1 { #expect(out.isEmpty) }
        }
        #expect(out.map(\.type) == ["moof", "mdat"])
        #expect(out.map(\.data).reduce(Data(), +) == stream)
    }
}

private let malformedFragmentCases: [(Data, String)] = {
    var cases: [(Data, String)] = []
    cases.append((box("trun", be32(0)), "trun too short"))
    cases.append((box("trun", be32(1) + be32(1)), "trun missing data_offset"))
    cases.append((box("trun", be32(4) + be32(1)), "trun missing first_sample_flags"))
    cases.append((box("trun", be32(0x200) + be32(2) + be32(1)), "trun sample entries exceed box size"))
    cases.append((box("tfhd", be32(0)), "tfhd too short"))
    cases.append((box("tfhd", be32(0x1) + be32(1) + be64(0)), "tfhd base_data_offset is not supported"))
    cases.append((box("tfhd", be32(0x2) + be32(1)), "tfhd missing sample_description_index"))
    cases.append((box("tfhd", be32(0x8) + be32(1)), "tfhd missing default_sample_duration"))
    cases.append((box("tfhd", be32(0x10) + be32(1)), "tfhd missing default_sample_size"))
    cases.append((box("tfhd", be32(0x20) + be32(1)), "tfhd missing default_sample_flags"))
    cases.append((box("tfdt"), "tfdt too short"))
    cases.append((box("tfdt", be32(0)), "tfdt v0 too short"))
    cases.append((box("tfdt", be32(0x0100_0000) + be32(0)), "tfdt v1 too short"))
    cases.append((tfhd(size: 0) + box("trun", be32(0) + be32(.max)), "empty sample"))
    return cases
}()

private let malformedInitCases: [(Data, FMP4DemuxError)] = {
    var cases: [(Data, FMP4DemuxError)] = []
    cases.append((Data(count: 7), FMP4DemuxError.malformedBox("truncated child box header")))
    cases.append((be32(0) + Data("free".utf8), .zeroSizeBox))
    cases.append((be32(7) + Data("free".utf8), .invalidBoxSize(7)))
    cases.append((be32(1) + Data("free".utf8), .malformedBox("truncated extended child box header")))
    cases.append((be32(1) + Data("free".utf8) + be64(15), .invalidBoxSize(15)))
    cases.append((be32(9) + Data("free".utf8), .malformedBox("child box free exceeds parent bounds")))
    cases.append((box("mvhd"), .malformedBox("mvhd too short")))
    cases.append((box("mvhd", Data(count: 15)), .malformedBox("mvhd v0 too short")))
    cases.append((box("mvhd", Data([1]) + Data(count: 22)), .malformedBox("mvhd v1 too short")))
    cases.append((box("mvex", box("trex", Data(count: 23))), .malformedBox("trex too short")))
    cases.append((trak(mdhd(), box("stsd", Data(count: 7))), .malformedBox("stsd too short")))
    cases.append((trak(mdhd(), stsd(box("avc1", Data(count: 77)))), .malformedBox("avc1 visual sample entry too short")))
    cases.append((trak(mdhd(), stsd(sampleEntry(Data()))), .malformedBox("missing avcC inside avc1")))
    cases.append((trak(mdhd(), stsd(sampleEntry(box("avcC", Data(count: 4))))), .malformedBox("avcC record too short")))
    cases.append((trak(mdhd(), stsd(sampleEntry(box("hvcC", Data(count: 21)), type: "hvc1"))), .malformedBox("hvcC record too short")))
    cases.append((trak(mdhd(), stsd(sampleEntry(Data(), type: "mp4v"))), .unsupportedCodec("no supported video sample entry found in moov")))
    return cases
}()

@Suite("FMP4: demuxer edges (AC-302b, c, d, f)")
struct FMP4DemuxerEdgeTests {
    @Test("data_offset skips leading mdat bytes, also behind a 16-byte mdat header")
    func dataOffset() throws {
        var demux = try ready()
        for large in [false, true] {
            let events = try demux.push(fragment(offset: 2, largeMdat: large, payload: Data([9, 9, 1, 2])))
            #expect(samples(events).map(\.data) == [Data([1, 2])])
        }
        #expect(try demux.push(fragment(offset: 2, count: 0, payload: Data([9, 9]))).isEmpty)
    }

    @Test("data_offset outside the mdat payload", arguments: [-1, 3])
    func dataOffsetOutOfBounds(offset: Int) throws {
        var demux = try ready()
        #expect(throws: FMP4DemuxError.malformedBox("trun data_offset out of bounds")) {
            _ = try demux.push(fragment(offset: offset, payload: Data([1, 2])))
        }
    }

    @Test("a sample one byte longer than the mdat")
    func sampleTooLong() throws {
        var demux = try ready()
        #expect(throws: FMP4DemuxError.malformedBox("sample payload exceeds mdat bounds")) {
            _ = try demux.push(fragment(payload: Data([1])))
        }
    }

    @Test("a trun without data_offset continues after the previous run")
    func runsAreContiguous() throws {
        var demux = try ready()
        let run = box("trun", be32(0) + be32(1))
        let traf = box("traf", tfhd(size: 2, flags: 0) + run + run)
        let events = try demux.push(box("moof", traf) + box("mdat", Data([1, 2, 3, 4])))
        #expect(samples(events).map(\.data) == [Data([1, 2]), Data([3, 4])])
    }

    @Test("sample_description_index is skipped and first_sample_flags covers only the first sample")
    func descriptionIndexAndFirstSampleFlags() throws {
        var demux = try ready()
        let events = try demux.push(fragment(
            header: tfhd(descriptionIndex: 7, duration: 5, size: 1, flags: 0x0001_0000),
            trunFlags: 0x4,
            count: 2,
            trunFields: be32(0),
            payload: Data([1, 2])
        ))
        #expect(samples(events).map(\.flags) == [0, 0x0001_0000])
        #expect(samples(events).map(\.duration) == [5, 5])
        #expect(samples(events).map(\.dts) == [0, 5])
    }

    @Test("size, duration and flags fall back to trex")
    func trexDefaults() throws {
        var demux = try ready(moov(extra: trex(duration: 100, size: 2, flags: 0)))
        let events = try demux.push(fragment(header: tfhd(), count: 2, payload: Data([1, 2, 3, 4])))
        #expect(samples(events).map(\.data) == [Data([1, 2]), Data([3, 4])])
        #expect(samples(events).map(\.duration) == [100, 100])
        #expect(samples(events).map(\.pts) == [0, 100])
    }

    @Test("a version 0 composition offset is unsigned")
    func unsignedCompositionOffset() throws {
        var demux = try ready()
        let events = try demux.push(fragment(trunFlags: 0x800, trunFields: be32(0x8000_0000), payload: Data([1, 2])))
        #expect(samples(events).map(\.pts) == [0x8000_0000])
    }

    @Test("timescale from mdhd v0 and v1, else from mvhd")
    func timescale() throws {
        let mvhd = box("mvhd", be32(0) + be32(0) + be32(0) + be32(600))
        #expect(try config(moov(header: mdhd(timescale: 1_000), extra: mvhd))?.timescale == 1_000)
        #expect(try config(moov(header: mdhd(version: 1, timescale: 2_000), extra: mvhd))?.timescale == 2_000)
        #expect(try config(moov(header: mdhd(timescale: 0), extra: mvhd))?.timescale == 600)
    }

    @Test("an extended-size child box is stepped over")
    func largeChild() throws {
        #expect(try config(moov(extra: largeBox("free", Data([1, 2, 3]))))?.width == 64)
    }

    @Test("a changed moov needs a new keyframe, a repeated one does not, and reset forgets it")
    func newConfigRegates() throws {
        let key = fragment(header: tfhd(size: 1, flags: 0), payload: Data([1]))
        let delta = fragment(header: tfhd(size: 1, flags: 0x0001_0000), payload: Data([2]))
        let other = moov(table: stsd(sampleEntry(box("avcC", avcC(level: 0x2A)))))

        var demux = try ready()
        #expect(samples(try demux.push(key + delta)).count == 2)
        _ = try demux.push(moov())
        #expect(samples(try demux.push(delta)).count == 1)
        _ = try demux.push(other)
        #expect(samples(try demux.push(delta)).isEmpty)
        #expect(samples(try demux.push(key + delta)).count == 2)

        demux.reset()
        #expect(demux.currentConfig == nil && !demux.hasSeenKeyframe)
        #expect(throws: FMP4DemuxError.malformedBox("fragment received before moov")) {
            _ = try demux.push(key)
        }
    }

    @Test("a lone mdat")
    func loneMdat() throws {
        var demux = try ready()
        #expect(throws: FMP4DemuxError.malformedBox("mdat without preceding moof")) {
            _ = try demux.push(box("mdat"))
        }
    }

    @Test("malformed fragments throw and emit nothing", arguments: malformedFragmentCases)
    func malformedFragments(child: Data, message: String) throws {
        var demux = try ready()
        #expect(throws: FMP4DemuxError.malformedBox(message)) {
            _ = try demux.push(box("moof", box("traf", child)) + box("mdat", Data([1])))
        }
    }

    @Test("malformed init segments", arguments: malformedInitCases)
    func malformedInit(children: Data, error: FMP4DemuxError) {
        var demux = FMP4Demuxer()
        #expect(throws: error) { _ = try demux.push(box("moov", children)) }
    }
}
