// U-03 / W-008 / AC-401: what a close (or the lack of one) means for a playback socket
// (docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md section 1 and wcplayer.js onclose).
//
// Interface assumed (SentinelCore, Playback/CloseCodePolicy.swift):
//   public enum PlaybackCloseDisposition: Equatable, Sendable {
//       case feedEnded       // normal end (1000) or a close after a segment arrived: reopen when T nears the end
//       case notSignedIn     // 4401
//       case forbidden       // 4403 ("Can't review recordings")
//       case invalidRequest  // 1008 (bad start or speed)
//       case retry           // no close code (handshake refused, URLSession) or 1006 or 4409, and no segment yet
//       case failed          // anything else
//       case cannotOpen      // produced by PlaybackSocket after the retries ran out, never by the policy
//   }
//   public enum CloseCodePolicy {
//       public static func disposition(closeCode: Int?, receivedSegment: Bool) -> PlaybackCloseDisposition }
import Testing

@testable import SentinelCore

@Suite("Close code policy")
struct PlaybackCloseCodePolicyTests {
    typealias P = CloseCodePolicy

    @Test("4401, 4403 and 1008 are what they say, whether or not footage arrived")
    func explicitCodes() {
        for received in [false, true] {
            #expect(P.disposition(closeCode: 4401, receivedSegment: received) == .notSignedIn)
            #expect(P.disposition(closeCode: 4403, receivedSegment: received) == .forbidden)
            #expect(P.disposition(closeCode: 1008, receivedSegment: received) == .invalidRequest)
        }
    }

    @Test("normal close 1000 is a feed end")
    func normal() {
        #expect(P.disposition(closeCode: 1000, receivedSegment: true) == .feedEnded)
        #expect(P.disposition(closeCode: 1000, receivedSegment: false) == .feedEnded)
    }

    @Test("no close code or 1006 before any segment is a refused handshake: retry")
    func retry() {
        #expect(P.disposition(closeCode: nil, receivedSegment: false) == .retry)
        #expect(P.disposition(closeCode: 1006, receivedSegment: false) == .retry)
        #expect(P.disposition(closeCode: 4409, receivedSegment: false) == .retry)
    }

    @Test("no close code or 1006 after a segment is the feed ending, not a retry")
    func afterSegment() {
        #expect(P.disposition(closeCode: nil, receivedSegment: true) == .feedEnded)
        #expect(P.disposition(closeCode: 1006, receivedSegment: true) == .feedEnded)
    }

    @Test("a server restart or internal close behaves like 1006, as the web player reopens")
    func restart() {
        for c in [1001, 1011, 1012] {
            #expect(P.disposition(closeCode: c, receivedSegment: false) == .retry, "\(c)")
            #expect(P.disposition(closeCode: c, receivedSegment: true) == .feedEnded, "\(c) after segment")
        }
    }

    @Test("any other code is a failure")
    func other() {
        for c in [1002, 4000, 4402, 4500] {
            #expect(P.disposition(closeCode: c, receivedSegment: false) == .failed, "\(c)")
            #expect(P.disposition(closeCode: c, receivedSegment: true) == .failed, "\(c) after segment")
        }
    }
}
