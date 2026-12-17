// The /api/playback/ws wire format as the native client reads it (docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md):
// JSON text notes, and binary frames [key flag u8][recorded time float64 big-endian][Annex-B access unit].
import Foundation

public struct SegmentInfo: Equatable {
    public var codec: String            // "hevc" | "h264"
    public var timeSource: String       // "calibration" | "anchor"
    public var approx: Bool
    public var displayFrom: Double      // the requested instant: frames before it are keyframe pre-roll
    public var firstUTC: Double
    public var boundS: Double
    public var scale: String?           // only in "playing"
}

public struct FeedAck: Equatable {
    public var scale: String?
    public var hold: Bool
    public var refused: String?
}

public enum ServerNote: Equatable {
    case playing(SegmentInfo)
    case segment(SegmentInfo)
    case feed(FeedAck)
    case queued(busy: Int, limit: Int)
    case error(String)
}

public func parseNote(_ text: String) -> ServerNote? {
    guard let d = text.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let type = o["type"] as? String else { return nil }
    func num(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
    func seg() -> SegmentInfo {
        SegmentInfo(codec: o["codec"] as? String ?? "hevc", timeSource: o["time_source"] as? String ?? "anchor",
                    approx: o["approx"] as? Bool ?? true, displayFrom: num("display_from") ?? 0,
                    firstUTC: num("first_utc") ?? 0, boundS: num("bound_s") ?? 0, scale: o["scale"] as? String)
    }
    switch type {
    case "playing": return .playing(seg())
    case "segment": return .segment(seg())
    case "feed": return .feed(FeedAck(scale: o["scale"] as? String, hold: o["hold"] as? Bool ?? false, refused: o["refused"] as? String))
    case "queued": return .queued(busy: Int(num("busy") ?? 0), limit: Int(num("limit") ?? 0))
    case "error": return .error(o["message"] as? String ?? "Playback failed")
    default: return nil
    }
}

public struct FrameHeader { public var key: Bool; public var t: Double }

/// Splits a binary message into its header and the access unit; nil when it is shorter than the 9-byte header.
public func parseFrame(_ msg: Data) -> (FrameHeader, Data)? {
    guard msg.count > 9 else { return nil }
    let b = [UInt8](msg.prefix(9))
    var bits: UInt64 = 0
    for i in 1...8 { bits = (bits << 8) | UInt64(b[i]) }
    return (FrameHeader(key: b[0] == 1, t: Double(bitPattern: bits)), msg.suffix(from: msg.startIndex + 9))
}

public func controlJSON(_ pairs: [(String, Any)]) -> String {
    var o: [String: Any] = [:]
    for (k, v) in pairs { o[k] = v }
    let d = try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
    return String(data: d, encoding: .utf8)!
}

/// Speeds the recorder serves for `n` open sessions (playback.js maxSpeedFor: the sum may not pass 16).
public func maxSpeedFor(_ n: Int) -> String {
    niceSpeeds.filter { max(1, Double($0)!) * Double(max(1, n)) <= 16 }.last ?? "1"
}

// MARK: Annex-B

public enum Codec: String { case h264, hevc }

public struct ParamSets: Equatable {
    public var vps: Data?     // hevc only
    public var sps: Data?
    public var pps: Data?
    public var complete: Bool { sps != nil && pps != nil }
}

public struct AccessUnit {
    public var sample: Data         // length-prefixed (4-byte) NALs, parameter sets and AUDs stripped
    public var params: ParamSets
    public var key: Bool
}

/// NAL unit ranges (without start codes) of an Annex-B byte stream.
public func annexBNals(_ d: Data) -> [Range<Int>] {
    var out: [Range<Int>] = []
    let n = d.count
    var i = d.startIndex, start = -1
    d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
        var k = 0
        while k + 2 < n {
            if p[k] == 0 && p[k + 1] == 0 && p[k + 2] == 1 {
                if start >= 0 {
                    var end = k
                    while end > start && p[end - 1] == 0 { end -= 1 }   // the 4-byte start code's leading zero
                    out.append(start..<end)
                }
                start = k + 3
                k += 3
            } else { k += 1 }
        }
        if start >= 0 && start < n { out.append(start..<n) }
    }
    _ = i; i = d.startIndex
    return out
}

public func nalType(_ codec: Codec, _ first: UInt8) -> Int { codec == .h264 ? Int(first & 0x1F) : Int((first >> 1) & 0x3F) }

/// Annex-B access unit -> length-prefixed sample + parameter sets, as CMSampleBuffers want it.
public func convertAccessUnit(_ au: Data, codec: Codec) -> AccessUnit {
    var sample = Data(), ps = ParamSets(), key = false
    let base = au.startIndex
    for r in annexBNals(au) {
        let nal = au.subdata(in: (base + r.lowerBound)..<(base + r.upperBound))
        guard let h = nal.first else { continue }
        let t = nalType(codec, h)
        switch codec {
        case .h264:
            if t == 7 { ps.sps = nal; continue }
            if t == 8 { ps.pps = nal; continue }
            if t == 9 { continue }
            if t == 5 { key = true }
        case .hevc:
            if t == 32 { ps.vps = nal; continue }
            if t == 33 { ps.sps = nal; continue }
            if t == 34 { ps.pps = nal; continue }
            if t == 35 { continue }
            if t == 19 || t == 20 { key = true }
        }
        var len = UInt32(nal.count).bigEndian
        sample.append(Data(bytes: &len, count: 4))
        sample.append(nal)
    }
    return AccessUnit(sample: sample, params: ps, key: key)
}
