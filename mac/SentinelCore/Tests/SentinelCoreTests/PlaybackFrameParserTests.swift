// U-03 / AC-402 (frame half) / W-004: the binary frame of /api/playback/ws,
//   byte 0       1 = keyframe, 0 = delta
//   bytes 1..8   recorded time, UTC epoch seconds, IEEE-754 float64, BIG-endian
//   bytes 9..    one access unit, Annex-B
// (docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md section 3.2). Target: 100 % of the byte-offset logic.
//
// Interface assumed (SentinelCore, Playback/PlaybackFrameParser.swift):
//   public struct PlaybackFrame: Equatable, Sendable { isKeyframe: Bool; time: Double; accessUnit: Data }
//   public enum PlaybackFrameParser { public static func parse(_ message: Data) -> PlaybackFrame? }
// Decisions the spec leaves open (reported as gaps, pinned here): a message of exactly 9 bytes (empty access unit)
// is rejected, like the spike; a flag byte other than 0 or 1 is rejected; +Inf and -Inf are rejected like NaN.
import Foundation
import Testing

@testable import SentinelCore

@Suite("Playback frame parser")
struct PlaybackFrameParserTests {
    /// 9-byte header + access unit, built byte by byte (independent of the code under test).
    static func message(flag: UInt8, bigEndianTime: [UInt8], au: [UInt8]) -> Data {
        Data([flag] + bigEndianTime + au)
    }

    static func be(_ t: Double) -> [UInt8] {
        var bits = t.bitPattern.bigEndian
        return withUnsafeBytes(of: &bits) { Array($0) }
    }

    static let annexB: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0xFF]

    @Test("known big-endian vectors")
    func knownVectors() throws {
        // 1.0, -1.5 and 1792000000.25 written out by hand (struct.pack('>d', x).hex() in Python).
        let one = try #require(PlaybackFrameParser.parse(
            Self.message(flag: 1, bigEndianTime: [0x3F, 0xF0, 0, 0, 0, 0, 0, 0], au: Self.annexB)))
        #expect(one.time == 1.0)
        let neg = try #require(PlaybackFrameParser.parse(
            Self.message(flag: 0, bigEndianTime: [0xBF, 0xF8, 0, 0, 0, 0, 0, 0], au: Self.annexB)))
        #expect(neg.time == -1.5)
        let real = try #require(PlaybackFrameParser.parse(
            Self.message(flag: 1, bigEndianTime: [0x41, 0xDA, 0xB3, 0xF0, 0x00, 0x10, 0x00, 0x00], au: Self.annexB)))
        #expect(real.time == 1_792_000_000.25)
        // A little-endian reading would give a different (huge or tiny) number: the order is pinned by the first vector.
        let le = try #require(PlaybackFrameParser.parse(
            Self.message(flag: 0, bigEndianTime: [0, 0, 0, 0, 0, 0, 0xF0, 0x3F], au: Self.annexB)))
        #expect(le.time != 1.0)
    }

    @Test("key flag 1 is a keyframe, 0 is a delta frame")
    func flags() throws {
        let k = try #require(PlaybackFrameParser.parse(Self.message(flag: 1, bigEndianTime: Self.be(5), au: Self.annexB)))
        let d = try #require(PlaybackFrameParser.parse(Self.message(flag: 0, bigEndianTime: Self.be(5), au: Self.annexB)))
        #expect(k.isKeyframe)
        #expect(!d.isKeyframe)
    }

    @Test("the access unit is everything after byte 9, start codes included, untouched")
    func accessUnitIntact() throws {
        let f = try #require(PlaybackFrameParser.parse(Self.message(flag: 1, bigEndianTime: Self.be(1_792_000_123.5), au: Self.annexB)))
        #expect(f.accessUnit == Data(Self.annexB))
        #expect(f.time == 1_792_000_123.5)
    }

    @Test("a one-byte access unit (the shortest accepted message, 10 bytes) is accepted")
    func shortestAccepted() throws {
        let f = try #require(PlaybackFrameParser.parse(Self.message(flag: 0, bigEndianTime: Self.be(2), au: [0xAB])))
        #expect(f.accessUnit == Data([0xAB]))
    }

    @Test("every message of 0 to 9 bytes is rejected (short header, or an empty access unit)")
    func shortSweep() {
        let full = Self.message(flag: 1, bigEndianTime: Self.be(3), au: [0x01])
        for n in 0...9 {
            #expect(PlaybackFrameParser.parse(full.prefix(n)) == nil, "length \(n)")
        }
    }

    @Test("a payload whose bytes 1-8 are NaN, +Inf or -Inf is rejected")
    func nonFiniteTimes() {
        for t in [Double.nan, .infinity, -.infinity] {
            #expect(PlaybackFrameParser.parse(Self.message(flag: 1, bigEndianTime: Self.be(t), au: Self.annexB)) == nil, "\(t)")
        }
        // a NaN with a payload (not the canonical quiet NaN) is still NaN
        let odd: [UInt8] = [0x7F, 0xF8, 0, 0, 0, 0, 0, 0x01]
        #expect(PlaybackFrameParser.parse(Self.message(flag: 1, bigEndianTime: odd, au: Self.annexB)) == nil)
    }

    @Test("a flag byte other than 0 or 1 is rejected")
    func badFlag() {
        for flag: UInt8 in [2, 0x7F, 0x80, 0xFF] {
            #expect(PlaybackFrameParser.parse(Self.message(flag: flag, bigEndianTime: Self.be(1), au: Self.annexB)) == nil, "flag \(flag)")
        }
    }

    @Test("offsets are relative to the message, not to the backing buffer (Data slice with a non-zero startIndex)")
    func slice() throws {
        let m = Self.message(flag: 1, bigEndianTime: Self.be(1_792_000_000.125), au: Self.annexB)
        let padded = Data([0xDE, 0xAD, 0xBE]) + m + Data([0xEF])
        let slice = padded[3..<(3 + m.count)]
        #expect(slice.startIndex == 3)
        let f = try #require(PlaybackFrameParser.parse(slice))
        #expect(f.isKeyframe)
        #expect(f.time == 1_792_000_000.125)
        #expect(f.accessUnit == Data(Self.annexB))
        // and a slice too short for the header is rejected, not read past its end into the padding
        #expect(PlaybackFrameParser.parse(padded[3..<(3 + 9)]) == nil)
    }

    @Test("a 250 KB access unit passes through intact")
    func large() throws {
        let au = Data((0..<250_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let f = try #require(PlaybackFrameParser.parse(Data([1] + Self.be(9)) + au))
        #expect(f.accessUnit == au)
    }
}
