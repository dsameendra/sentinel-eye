// U-40 test doubles shared by PlaybackControllerTests and PlaybackIntegrationTests: a manual/real clock, a fake
// pane decoder (the fixtures' H.264 is not decodable), a scripted recorder behind PlaybackConnector, and tick loops.
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

/// Milliseconds, like MasterClock's `now`. `frozen` only moves with `advance`; otherwise real time plus the advances.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var skew = 0.0
    private let frozen: Bool
    init(frozen: Bool = false) { self.frozen = frozen }
    func now() -> Double {
        lock.withLock { (frozen ? 1_000_000 : ProcessInfo.processInfo.systemUptime * 1000) + skew }
    }
    func advance(seconds: Double) { lock.withLock { skew += seconds * 1000 } }
}

final class DecoderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _codecs: [PaneCodec] = []
    private var _decoded = 0
    func made(_ c: PaneCodec) { lock.withLock { _codecs.append(c) } }
    func count() { lock.withLock { _decoded += 1 } }
    var codecs: [PaneCodec] { lock.withLock { _codecs } }
    var decoded: Int { lock.withLock { _decoded } }
}

/// Behaves like a video codec: after creation or `reset()` it takes nothing until a keyframe, and a delta frame only
/// directly after the frame before it. A refused frame throws and never reaches the store.
final class FakePaneDecoder: PaneDecoderProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var last: (position: UInt64?, time: Double)?
    private let log: DecoderLog
    init(log: DecoderLog) { self.log = log }
    var parameterSetGeneration: Int { 0 }
    func decode(_ frame: PlaybackFrame, into store: PaneStore) throws {
        let position = FakeAccessUnit.position(frame.accessUnit)
        let n: UInt64 = try lock.withLock {
            if !frame.isKeyframe {
                guard let l = last else { throw PaneDecoderError.invalidInput }
                if let p = position, let q = l.position {
                    guard p == q + 1 else { throw PaneDecoderError.invalidInput }
                } else {   // the real fixture's frames carry no position: the next frame of a 15 fps stream
                    guard frame.time > l.time, frame.time - l.time < 0.1 else { throw PaneDecoderError.invalidInput }
                }
            }
            last = (position, frame.time)
            sequence += 1
            return sequence
        }
        log.count()
        store.recordDecoded(DecodedFrameRecord(sequence: n, time: frame.time, isKeyframe: frame.isKeyframe))
    }
    func reset() { lock.withLock { last = nil } }
}

/// The fake session's access units carry their position in the stream, so the fake decoder can tell a gap.
enum FakeAccessUnit {
    private static let header: [UInt8] = [0, 0, 0, 1, 0x65, 0x55, 0x34, 0x30]
    static func make(_ position: UInt64) -> Data {
        Data(header) + withUnsafeBytes(of: position.bigEndian) { Data($0) }
    }
    static func position(_ unit: Data) -> UInt64? {
        guard unit.count == header.count + 8, Array(unit.prefix(header.count)) == header else { return nil }
        return unit.suffix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// One fake socket. Events are pulled, so `consumed` says how far the controller has really read.
final class FakeSession: @unchecked Sendable {
    let channel: String, start: String, speed: String
    private let lock = NSLock()
    private var queue: [PlaybackEvent] = []
    private var head = 0
    private var ended = false
    private var waiter: CheckedContinuation<PlaybackEvent?, Never>?
    private var _sent: [PlaybackCommand] = []
    private var _closed = false
    private var _consumed = 0
    private var _position: UInt64 = 0

    init(channel: String, start: String, speed: String) {
        self.channel = channel
        self.start = start
        self.speed = speed
    }

    var sent: [PlaybackCommand] { lock.withLock { _sent } }
    var closed: Bool { lock.withLock { _closed } }
    var consumed: Int { lock.withLock { _consumed } }
    func count(_ command: PlaybackCommand) -> Int { sent.filter { $0 == command }.count }
    var speedCommands: [PlaybackCommand] { sent.filter { if case .speed = $0 { true } else { false } } }

    func push(_ event: PlaybackEvent) {
        let w: CheckedContinuation<PlaybackEvent?, Never>? = lock.withLock {
            if let c = waiter { waiter = nil; _consumed += 1; return c }
            queue.append(event)
            return nil
        }
        w?.resume(returning: event)
    }

    func end() {
        let w: CheckedContinuation<PlaybackEvent?, Never>? = lock.withLock {
            ended = true
            defer { waiter = nil }
            return waiter
        }
        w?.resume(returning: nil)
    }

    func playing(displayFrom: Double, source: String = "calibration", scale: String = "1", codec: String = "h264") {
        push(.note(.playing(PlaybackSegment(codec: codec, timeSource: source, approx: source == "anchor",
                                            displayFrom: displayFrom, firstUTC: displayFrom, boundS: 1, scale: scale))))
    }

    /// The next frame of the stream.
    func frame(at time: Double, key: Bool) {
        let position: UInt64 = lock.withLock { _position += 1; return _position }
        push(.frame(PlaybackFrame(isKeyframe: key, time: time, accessUnit: FakeAccessUnit.make(position))))
    }

    /// Frames at `from + i/fps` below `to`, a keyframe first and then every `keyInterval` s. Returns their times.
    @discardableResult
    func frames(from: Double, to: Double, fps: Double = 15, keyInterval: Double = 2) -> [Double] {
        var times: [Double] = []
        var i = 0
        while from + Double(i) / fps < to - 1e-9 {
            let t = from + Double(i) / fps
            frame(at: t, key: i % Int(keyInterval * fps) == 0)
            times.append(t)
            i += 1
        }
        return times
    }

    func finish(_ d: PlaybackCloseDisposition, code: Int? = nil) {
        push(.finished(d, closeCode: code))
        end()
    }

    private func next() async -> PlaybackEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<PlaybackEvent?, Never>) in
                enum Step { case value(PlaybackEvent), end, wait }
                let step: Step = lock.withLock {
                    if head < queue.count { head += 1; _consumed += 1; return .value(queue[head - 1]) }
                    if ended || Task.isCancelled { return .end }
                    waiter = c
                    return .wait
                }
                switch step {
                case .value(let e): c.resume(returning: e)
                case .end: c.resume(returning: nil)
                case .wait: break
                }
            }
        } onCancel: {
            self.end()
        }
    }

    var connection: PlaybackConnection {
        PlaybackConnection(events: AsyncStream(unfolding: { await self.next() }),
                           send: { [self] c in lock.withLock { _sent.append(c) } },
                           close: { [self] in lock.withLock { _closed = true } })
    }
}

final class FakeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _sessions: [FakeSession] = []
    var sessions: [FakeSession] { lock.withLock { _sessions } }
    func latest(_ channel: String) -> FakeSession? { sessions.last { $0.channel == channel } }
    var connector: PlaybackConnector {
        { [self] channel, start, speed in
            let s = FakeSession(channel: channel, start: start, speed: speed)
            lock.withLock { _sessions.append(s) }
            return s.connection
        }
    }
    func endAll() { sessions.forEach { $0.end() } }
}

/// What the web player shows: the newest frame not past `t` (2 ms tolerance).
func frameNotAfter(_ times: [Double], _ t: Double) -> Double? { times.filter { $0 <= t + 0.002 }.max() }

/// Ticks the controller (as the display link would) until `condition` holds or `seconds` pass.
@MainActor
func tickUntil(_ c: PlaybackController, _ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    repeat {
        c.tick()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    } while ContinuousClock.now < end
    return condition()
}

/// Ticks for a while, for assertions that something does NOT happen; `each` runs after every tick.
@MainActor
func tickFor(_ c: PlaybackController, _ seconds: Double = 0.3, each: () -> Void = {}) async {
    let end = ContinuousClock.now + .seconds(seconds)
    repeat {
        c.tick()
        each()
        try? await Task.sleep(for: .milliseconds(5))
    } while ContinuousClock.now < end
}
