/// What a close (or the lack of one) means for a playback socket (docs/mac/spikes/PLAYBACK-WS-PROTOCOL.md section 1,
/// wcplayer.js onclose).
public enum PlaybackCloseDisposition: Equatable, Sendable {
    /// Normal end (1000) or a close after a segment arrived: reopen when T nears the end of what is buffered.
    case feedEnded
    /// 4401.
    case notSignedIn
    /// 4403 ("Can't review recordings").
    case forbidden
    /// 1008 (bad start or speed).
    case invalidRequest
    /// No close code (handshake refused, URLSession), 1006 or 4409, and no segment yet.
    case retry
    /// Anything else.
    case failed
    /// Produced by `PlaybackSocket` after the retries ran out, never by the policy.
    case cannotOpen
}

public enum CloseCodePolicy {
    public static func disposition(closeCode: Int?, receivedSegment: Bool) -> PlaybackCloseDisposition {
        switch closeCode {
        case 4401: return .notSignedIn
        case 4403: return .forbidden
        case 1008: return .invalidRequest
        case 1000: return .feedEnded
        case nil, 1001, 1006, 1011, 1012, 4409:
            // A close before accept is a bare HTTP 403 for URLSession (no code): before any footage it means "not
            // ready, retry"; after a segment it is just the feed ending.
            return receivedSegment ? .feedEnded : .retry
        default: return .failed
        }
    }
}
