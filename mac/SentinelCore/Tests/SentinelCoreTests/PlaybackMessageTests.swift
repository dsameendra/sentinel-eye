// U-03 / AC-402 (JSON half) / W-002, W-003: server notes and client commands of /api/playback/ws
// (docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md sections 2 and 3.1).
//
// Interface assumed (SentinelCore, Playback/PlaybackMessage.swift):
//   public struct PlaybackSegment: Equatable, Sendable {
//       codec: String; timeSource: String; approx: Bool; displayFrom: Double; firstUTC: Double; boundS: Double
//       scale: String?                                  // only `playing` carries it
//       func isPreRoll(_ frameTime: Double) -> Bool }   // there is no wire flag: frameTime < displayFrom
//   public enum PlaybackNote: Equatable, Sendable {
//       case playing(PlaybackSegment), segment(PlaybackSegment)
//       case feed(scale: String?, hold: Bool, refused: String?)
//       case queued(busy: Int, limit: Int)
//       case error(String)
//       static func parse(_ text: String) -> PlaybackNote? }   // nil: not JSON, not an object, no/unknown type
//   public enum PlaybackCommand: Equatable, Sendable {
//       case seek(t: String, scale: String), speed(String), hold, resume
//       var jsonData: Data; var jsonString: String }
// Outgoing JSON is compared SEMANTICALLY (decoded and compared as dictionaries), not byte for byte: wcplayer.js builds
// {type, scale}/{type, t, scale} with JSON.stringify and the server parses JSON, so key order does not matter.
// "speed is not sent for viewers" is a controller rule (U-40), not a codec rule: not tested here (reported as a gap).
import Foundation
import Testing

@testable import SentinelCore

@Suite("Playback messages")
struct PlaybackMessageTests {
    static let playingJSON = """
        {"type":"playing","codec":"hevc","time_source":"calibration","approx":false,"display_from":1792000000.25,\
        "first_utc":1791999970.5,"bound_s":0.75,"scale":"4"}
        """

    @Test("playing carries the segment fields and the granted scale")
    func playing() throws {
        let n = try #require(PlaybackNote.parse(Self.playingJSON))
        guard case .playing(let s) = n else { Issue.record("expected .playing, got \(n)"); return }
        #expect(s.codec == "hevc")
        #expect(s.timeSource == "calibration")
        #expect(s.approx == false)
        #expect(s.displayFrom == 1_792_000_000.25)
        #expect(s.firstUTC == 1_791_999_970.5)
        #expect(s.boundS == 0.75)
        #expect(s.scale == "4")
    }

    @Test("segment has the same fields and no scale")
    func segment() throws {
        let t = #"{"type":"segment","codec":"h264","time_source":"anchor","approx":true,"display_from":100.5,"first_utc":101.0,"bound_s":2}"#
        let n = try #require(PlaybackNote.parse(t))
        guard case .segment(let s) = n else { Issue.record("expected .segment, got \(n)"); return }
        #expect(s.codec == "h264")
        #expect(s.timeSource == "anchor")
        #expect(s.approx)
        #expect(s.displayFrom == 100.5)
        #expect(s.firstUTC == 101.0)
        #expect(s.boundS == 2)
        #expect(s.scale == nil)
    }

    @Test("pre-roll is derived as t < display_from")
    func preRoll() throws {
        guard case .playing(let s) = try #require(PlaybackNote.parse(Self.playingJSON)) else { Issue.record("not playing"); return }
        #expect(s.isPreRoll(1_791_999_970.5))
        #expect(s.isPreRoll(1_792_000_000.2499))
        #expect(!s.isPreRoll(1_792_000_000.25))
        #expect(!s.isPreRoll(1_792_000_030))
    }

    @Test("feed acknowledgements, with and without refused")
    func feed() throws {
        #expect(PlaybackNote.parse(#"{"type":"feed","scale":"2","hold":false}"#) == .feed(scale: "2", hold: false, refused: nil))
        #expect(PlaybackNote.parse(#"{"type":"feed","scale":"1","hold":false,"refused":"8"}"#) == .feed(scale: "1", hold: false, refused: "8"))
        #expect(PlaybackNote.parse(#"{"type":"feed","scale":"1","hold":true,"refused":"hold"}"#) == .feed(scale: "1", hold: true, refused: "hold"))
        #expect(PlaybackNote.parse(#"{"type":"feed","hold":true}"#) == .feed(scale: nil, hold: true, refused: nil))
    }

    @Test("queued and error")
    func queuedAndError() {
        #expect(PlaybackNote.parse(#"{"type":"queued","busy":4,"limit":4}"#) == .queued(busy: 4, limit: 4))
        #expect(PlaybackNote.parse(#"{"type":"error","message":"all playback sessions in use"}"#) == .error("all playback sessions in use"))
    }

    @Test("unknown types and non-notes are ignored (nil), never a crash")
    func ignored() {
        for t in [
            #"{"type":"telemetry","x":1}"#, #"{"type":""}"#, #"{"type":5}"#, #"{"scale":"1"}"#, "{}", "[]", #"[{"type":"playing"}]"#,
            "null", "7", "\"playing\"", "not json", "", "{", #"{"type":"playing""#,
        ] {
            #expect(PlaybackNote.parse(t) == nil, "\(t)")
        }
    }

    // MARK: outgoing

    static func decoded(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("seek, speed, hold and resume serialise as wcplayer.js sends them")
    func outgoing() throws {
        let seek = try Self.decoded(PlaybackCommand.seek(t: "2026-10-21T09:15:00.250Z", scale: "2").jsonData)
        #expect(seek as NSDictionary == ["type": "seek", "t": "2026-10-21T09:15:00.250Z", "scale": "2"] as NSDictionary)
        let speed = try Self.decoded(PlaybackCommand.speed("0.125").jsonData)
        #expect(speed as NSDictionary == ["type": "speed", "scale": "0.125"] as NSDictionary)
        let hold = try Self.decoded(PlaybackCommand.hold.jsonData)
        #expect(hold as NSDictionary == ["type": "hold"] as NSDictionary)
        let resume = try Self.decoded(PlaybackCommand.resume.jsonData)
        #expect(resume as NSDictionary == ["type": "resume"] as NSDictionary)
    }

    @Test("jsonString is the same JSON as jsonData, and scales stay strings")
    func stringForm() throws {
        let c = PlaybackCommand.speed("16")
        #expect(Data(c.jsonString.utf8) == c.jsonData)
        let o = try Self.decoded(c.jsonData)
        #expect(o["scale"] is String)
    }
}
