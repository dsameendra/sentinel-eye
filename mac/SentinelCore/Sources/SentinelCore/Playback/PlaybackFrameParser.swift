import Foundation

/// One access unit of a playback socket (PLAYBACK-WS-PROTOCOL.md section 3.2).
public struct PlaybackFrame: Equatable, Sendable {
    public var isKeyframe: Bool
    /// Recorded time, UTC epoch seconds.
    public var time: Double
    /// Annex-B, start codes included.
    public var accessUnit: Data

    public init(isKeyframe: Bool, time: Double, accessUnit: Data) {
        self.isKeyframe = isKeyframe
        self.time = time
        self.accessUnit = accessUnit
    }
}

public enum PlaybackFrameParser {
    static let headerSize = 9

    /// byte 0: 1 key / 0 delta; bytes 1...8: big-endian float64; the rest: the access unit. Rejects a message
    /// shorter than 10 bytes (an empty access unit), another flag value, and a non-finite time.
    public static func parse(_ message: Data) -> PlaybackFrame? {
        guard message.count > headerSize else { return nil }
        let base = message.startIndex   // a Data slice does not start at 0
        let flag = message[base]
        guard flag == 0 || flag == 1 else { return nil }
        var bits: UInt64 = 0
        for i in 1...8 { bits = (bits << 8) | UInt64(message[base + i]) }
        let time = Double(bitPattern: bits)
        guard time.isFinite else { return nil }
        return PlaybackFrame(isKeyframe: flag == 1, time: time, accessUnit: Data(message[(base + headerSize)...]))
    }
}
