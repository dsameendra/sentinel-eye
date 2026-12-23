// U-40 / AC-406, F-083: time labels come from the server's frame time and time_source, never from a calibration the
// app looks up itself (X-001).
//
// Interface required (SentinelCore, Playback/TimeLabel.swift):
//   public struct TimeLabel: Equatable, Sendable {
//       static let approximateExplanation: String
//       let text: String           // "HH:mm:ss" recorder time, "≈ HH:mm:ss" when approximate
//       let isApproximate: Bool
//       var explanation: String?   // tooltip and VoiceOver value; nil when exact
//       init?(frameTime: Double, segment: PlaybackSegment?, utcOffsetMinutes: Int?) }
//   nil (a waiting state, never a guess) when the offset is unknown or out of range, when there is no segment note,
//   or when the frame time is not finite.
import Foundation
import Testing

@testable import SentinelCore

@Suite("Seek time labels")
struct SeekTimeLabelTests {
    let base = 1_767_323_045.0   // 2026-01-02T03:04:05Z
    let why = "Approximate time — no clock calibration covers when this was recorded. The clock in the picture is the reference."

    func segment(source: String = "calibration", approx: Bool = false, displayFrom: Double = 1_767_323_045) -> PlaybackSegment {
        PlaybackSegment(codec: "h264", timeSource: source, approx: approx, displayFrom: displayFrom,
                        firstUTC: displayFrom - 30, boundS: nil)
    }

    @Test("calibrated footage: the server's frame time in recorder time, no marker, no explanation")
    func exact() throws {
        let l = try #require(TimeLabel(frameTime: base, segment: segment(), utcOffsetMinutes: 330))
        #expect(l.text == "08:34:05")
        #expect(!l.isApproximate)
        #expect(l.explanation == nil)
        #expect(try #require(TimeLabel(frameTime: base, segment: segment(), utcOffsetMinutes: -480)).text == "19:04:05")
        #expect(try #require(TimeLabel(frameTime: base + 0.999, segment: segment(), utcOffsetMinutes: 0)).text == "03:04:05",
                "seconds are truncated, never rounded up")
    }

    @Test("anchor or approx: the ≈ marker and the exact explanation")
    func approximate() throws {
        #expect(TimeLabel.approximateExplanation == why)
        for (source, approx) in [("anchor", true), ("anchor", false), ("calibration", true)] {
            let l = try #require(TimeLabel(frameTime: base, segment: segment(source: source, approx: approx),
                                           utcOffsetMinutes: 0))
            #expect(l.text == "≈ 03:04:05", "\(source) approx=\(approx)")
            #expect(l.isApproximate)
            #expect(l.explanation == why)
        }
    }

    @Test("pre-roll frames are labelled with their own recorded time, not the requested one")
    func preRoll() throws {
        let seg = segment(displayFrom: base)
        #expect(seg.isPreRoll(base - 40))
        let l = try #require(TimeLabel(frameTime: base - 40, segment: seg, utcOffsetMinutes: 0))
        #expect(l.text == "03:03:25")
    }

    @Test("unknown recorder offset, no segment or a bad time: no label at all")
    func waiting() {
        #expect(TimeLabel(frameTime: base, segment: segment(), utcOffsetMinutes: nil) == nil)
        #expect(TimeLabel(frameTime: base, segment: segment(), utcOffsetMinutes: 900) == nil)
        #expect(TimeLabel(frameTime: base, segment: nil, utcOffsetMinutes: 0) == nil)
        #expect(TimeLabel(frameTime: .nan, segment: segment(), utcOffsetMinutes: 0) == nil)
    }

    @Test("no Mac source asks for calibration data")
    func noCalibrationFetch() throws {
        let mac = FixtureProcess.repoRoot.appendingPathComponent("mac")
        for dir in ["SentinelCore/Sources", "SentinelEye"] {
            let files = try #require(FileManager.default.enumerator(at: mac.appendingPathComponent(dir),
                                                                    includingPropertiesForKeys: nil))
            // APIEndpoint.swift mirrors the server's whole route manifest, including routes the app never calls (AC-224).
            for case let u as URL in files where u.pathExtension == "swift" && u.lastPathComponent != "APIEndpoint.swift" {
                let s = try String(contentsOf: u, encoding: .utf8)
                #expect(!s.contains("api/timeline/calibration"), "\(u.lastPathComponent) fetches calibration data")
            }
        }
    }
}
