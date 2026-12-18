/// Minimal fragmented-MP4 reader for go2rtc's MSE output: init segment (ftyp+moov) -> format description,
/// then moof+mdat fragments -> samples. No third-party code. Only what go2rtc emits is guaranteed; the generic
/// ISO BMFF fields (tfhd/trex defaults, per-sample trun fields, CTS offsets) are handled anyway.
import Foundation
import CoreMedia

struct Box {
    let type: String
    let start: Int      // offset of the box header in the buffer
    let body: Range<Int>
    var end: Int { body.upperBound }
}

/// Walks a byte buffer as a sequence of boxes. Messages from the WebSocket are not box-aligned in general, so
/// the caller keeps a rolling buffer and only consumes complete boxes.
func boxes(in d: Data, _ r: Range<Int>) -> [Box] {
    var out: [Box] = []; var i = r.lowerBound
    while i + 8 <= r.upperBound {
        var size = Int(d.be32(i)); let type = d.fourcc(i + 4); var hdr = 8
        if size == 1 { guard i + 16 <= r.upperBound else { break }; size = Int(d.be64(i + 8)); hdr = 16 }
        else if size == 0 { size = r.upperBound - i }
        guard size >= hdr, i + size <= r.upperBound else { break }
        out.append(Box(type: type, start: i, body: (i + hdr)..<(i + size))); i += size
    }
    return out
}

extension Data {
    // Data slices keep their parent's indices; all helpers take absolute indices.
    func u8(_ i: Int) -> UInt8 { self[startIndex + i] }
    func be16(_ i: Int) -> UInt16 { UInt16(u8(i)) << 8 | UInt16(u8(i + 1)) }
    func be32(_ i: Int) -> UInt32 { UInt32(be16(i)) << 16 | UInt32(be16(i + 2)) }
    func be64(_ i: Int) -> UInt64 { UInt64(be32(i)) << 32 | UInt64(be32(i + 4)) }
    func fourcc(_ i: Int) -> String { String(decoding: self[(startIndex + i)..<(startIndex + i + 4)], as: UTF8.self) }
    func bytes(_ r: Range<Int>) -> Data { Data(self[(startIndex + r.lowerBound)..<(startIndex + r.upperBound)]) }
}

struct VideoTrack {
    var trackID: UInt32 = 1
    var timescale: UInt32 = 90000
    var hevc = false
    var width = 0, height = 0
    var nalLengthSize = 4
    var format: CMVideoFormatDescription
    var defaultDuration: UInt32 = 0, defaultSize: UInt32 = 0, defaultFlags: UInt32 = 0
}

enum MP4Error: Error { case noVideoTrack, badFormat(OSStatus), truncated }

enum InitSegment {
    /// d = ftyp+moov (possibly more). Returns the first video track.
    static func parse(_ d: Data) throws -> VideoTrack {
        let top = boxes(in: d, 0..<d.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw MP4Error.truncated }
        var track: VideoTrack?
        var trex: [UInt32: (UInt32, UInt32, UInt32)] = [:]
        for b in boxes(in: d, moov.body) {
            if b.type == "mvex" {
                for t in boxes(in: d, b.body) where t.type == "trex" {
                    let p = t.body.lowerBound   // ver/flags(4) trackID(4) sdi(4) dur(4) size(4) flags(4)
                    trex[d.be32(p + 4)] = (d.be32(p + 12), d.be32(p + 16), d.be32(p + 20))
                }
            }
            guard b.type == "trak" else { continue }
            var tid: UInt32 = 0, ts: UInt32 = 90000
            var entry: Box?
            for c in boxes(in: d, b.body) {
                if c.type == "tkhd" { let v = d.u8(c.body.lowerBound); tid = d.be32(c.body.lowerBound + (v == 1 ? 20 : 12)) }
                if c.type == "mdia" {
                    var handler = ""
                    for m in boxes(in: d, c.body) {
                        if m.type == "mdhd" { let v = d.u8(m.body.lowerBound); ts = d.be32(m.body.lowerBound + (v == 1 ? 20 : 12)) }
                        if m.type == "hdlr" { handler = d.fourcc(m.body.lowerBound + 8) }
                        if m.type == "minf", handler == "vide" {
                            for s in boxes(in: d, m.body) where s.type == "stbl" {
                                for q in boxes(in: d, s.body) where q.type == "stsd" {
                                    // ver/flags(4) entry_count(4) then sample entries
                                    entry = boxes(in: d, (q.body.lowerBound + 8)..<q.body.upperBound).first
                                }
                            }
                        }
                    }
                }
            }
            guard let e = entry, track == nil, ["avc1", "avc3", "hvc1", "hev1"].contains(e.type) else { continue }
            let hevc = e.type.hasPrefix("h")
            // VisualSampleEntry: 6 reserved, 2 dref idx, 16 predefined/reserved, w(2) h(2) ... 78 bytes, then child boxes
            let p = e.body.lowerBound
            let w = Int(d.be16(p + 24)), h = Int(d.be16(p + 26))
            guard let cfg = boxes(in: d, (p + 78)..<e.body.upperBound).first(where: { $0.type == (hevc ? "hvcC" : "avcC") }) else { throw MP4Error.noVideoTrack }
            let record = d.bytes(cfg.body)
            // avcC byte 4 low 2 bits; hvcC byte 21 low 2 bits: lengthSizeMinusOne
            let nls = Int(record[record.startIndex + (hevc ? 21 : 4)] & 3) + 1
            let ext: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [hevc ? "hvcC" : "avcC": record]]
            var fd: CMVideoFormatDescription?
            let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                   width: Int32(w), height: Int32(h), extensions: ext as CFDictionary, formatDescriptionOut: &fd)
            guard st == noErr, let fd else { throw MP4Error.badFormat(st) }
            var t = VideoTrack(trackID: tid, timescale: ts, hevc: hevc, width: w, height: h, nalLengthSize: nls, format: fd)
            if let x = trex[tid] { t.defaultDuration = x.0; t.defaultSize = x.1; t.defaultFlags = x.2 }
            track = t
        }
        guard let track else { throw MP4Error.noVideoTrack }
        return track
    }
}

struct Sample {
    var data: Data           // length-prefixed NAL units exactly as in mdat
    var pts: CMTime
    var dts: CMTime
    var duration: CMTime
    var sync: Bool
}

enum Fragment {
    /// d = one or more complete moof+mdat pairs. Returns samples in decode order.
    static func parse(_ d: Data, track: VideoTrack) throws -> [Sample] {
        var out: [Sample] = []
        let bs = boxes(in: d, 0..<d.count)
        var i = 0
        while i < bs.count {
            guard bs[i].type == "moof" else { i += 1; continue }
            let moof = bs[i]
            guard i + 1 < bs.count, bs[i + 1].type == "mdat" else { throw MP4Error.truncated }
            let mdat = bs[i + 1]; i += 2
            for traf in boxes(in: d, moof.body) where traf.type == "traf" {
                var dur = track.defaultDuration, size = track.defaultSize, flags = track.defaultFlags
                var baseIsMoof = true, baseOff = moof.start
                var tfdt: UInt64 = 0
                for c in boxes(in: d, traf.body) {
                    let p = c.body.lowerBound
                    switch c.type {
                    case "tfhd":
                        let f = d.be32(p) & 0xffffff; var q = p + 8        // after ver/flags + trackID
                        if f & 0x1 != 0 { baseOff = Int(d.be64(q)); baseIsMoof = false; q += 8 }
                        if f & 0x2 != 0 { q += 4 }
                        if f & 0x8 != 0 { dur = d.be32(q); q += 4 }
                        if f & 0x10 != 0 { size = d.be32(q); q += 4 }
                        if f & 0x20 != 0 { flags = d.be32(q); q += 4 }
                        if f & 0x20000 != 0 { baseIsMoof = true; baseOff = moof.start }
                    case "tfdt":
                        tfdt = d.u8(p) == 1 ? d.be64(p + 4) : UInt64(d.be32(p + 4))
                    default: break
                    }
                }
                _ = baseIsMoof
                var decode = Int64(tfdt)
                for c in boxes(in: d, traf.body) where c.type == "trun" {
                    let p = c.body.lowerBound
                    let ver = d.u8(p), f = d.be32(p) & 0xffffff
                    let n = Int(d.be32(p + 4)); var q = p + 8
                    var off = baseOff
                    if f & 0x1 != 0 { off += Int(Int32(bitPattern: d.be32(q))); q += 4 } else { off = mdat.body.lowerBound }
                    var first: UInt32? = nil
                    if f & 0x4 != 0 { first = d.be32(q); q += 4 }
                    for k in 0..<n {
                        var sd = dur, ss = size, sf = flags, cts: Int64 = 0
                        if f & 0x100 != 0 { sd = d.be32(q); q += 4 }
                        if f & 0x200 != 0 { ss = d.be32(q); q += 4 }
                        if f & 0x400 != 0 { sf = d.be32(q); q += 4 }
                        if f & 0x800 != 0 { let v = d.be32(q); cts = ver == 0 ? Int64(v) : Int64(Int32(bitPattern: v)); q += 4 }
                        if k == 0, let fl = first { sf = fl }
                        guard off + Int(ss) <= d.count, Int(ss) > 0 else { throw MP4Error.truncated }
                        let ts = CMTimeScale(track.timescale)
                        out.append(Sample(data: d.bytes(off..<(off + Int(ss))),
                                          pts: CMTime(value: decode + cts, timescale: ts), dts: CMTime(value: decode, timescale: ts),
                                          duration: CMTime(value: Int64(sd), timescale: ts),
                                          sync: sf & 0x00010000 == 0))   // sample_is_non_sync_sample bit clear
                        off += Int(ss); decode += Int64(sd)
                    }
                }
            }
        }
        return out
    }
}

/// Rolling receive buffer: append WebSocket messages, pop whole top-level boxes.
struct BoxBuffer {
    private var buf = Data()
    mutating func append(_ d: Data) { buf.append(d) }
    /// Returns the bytes of the complete boxes at the head of the buffer, but never ends on a moof: a moof is
    /// kept until its mdat has arrived too (they may be split across messages).
    mutating func takeComplete() -> Data {
        var i = 0, safe = 0
        while buf.count - i >= 8 {
            var size = Int(buf.be32(i)); var hdr = 8
            if size == 1 { if buf.count - i < 16 { break }; size = Int(buf.be64(i + 8)); hdr = 16 }
            if size < hdr { buf.removeAll(); return Data() }   // garbage: resync is the caller's reconnect
            if i + size > buf.count { break }
            let moof = buf.fourcc(i + 4) == "moof"
            i += size
            if !moof { safe = i }
        }
        guard safe > 0 else { return Data() }
        let out = Data(buf.prefix(safe)); buf = Data(buf.dropFirst(safe)); return out
    }
}
