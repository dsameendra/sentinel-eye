// One live stream's video decoder (AC-303, D-02, M-020): H.264 in hardware, H.265 in software unless the recorder's
// toggle says otherwise, and a watchdog that rebuilds a failing or silent hardware session in software.

import CoreMedia
import Foundation
import SentinelCore
import VideoToolbox

struct DecodedPicture: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let pts: Int64
    let timescale: UInt32
}

enum DecodeOutput: Sendable {
    case picture(DecodedPicture)
    case failed(OSStatus)
    case dropped
}

protocol VideoDecodeSession: AnyObject, Sendable {
    /// What VideoToolbox really did, not what was asked for.
    var usesHardware: Bool { get }
    /// Calls `completion` exactly once, unless the session is invalidated first.
    func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void)
    func invalidate()
}

protocol VideoDecodeSessionFactory: Sendable {
    func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession
}

// MARK: - Decoder

/// Decides which session decodes and counts what comes out. It has no queue of its own; `lock` guards the state and is
/// never held across a session call or a callback, because a completion takes it.
final class VideoDecoder: @unchecked Sendable {
    struct Policy: Equatable, Sendable {
        /// This many decode errors inside `errorWindow` rebuild a hardware session.
        var errorLimit: Int
        var errorWindow: Duration
        /// No picture for this long while samples keep arriving does the same.
        var silenceLimit: Duration

        init(errorLimit: Int, errorWindow: Duration, silenceLimit: Duration) {
            self.errorLimit = errorLimit
            self.errorWindow = errorWindow
            self.silenceLimit = silenceLimit
        }

        static let standard = Policy(errorLimit: 5, errorWindow: .seconds(2), silenceLimit: .seconds(2))
    }

    enum Mode: Equatable, Sendable {
        case hardware, software
    }

    struct Statistics: Equatable, Sendable {
        /// Samples handed to a session.
        var submitted = 0
        /// Pictures delivered.
        var decoded = 0
        /// Failed completions and failed session creations.
        var errors = 0
        var dropped = 0
    }

    private struct State {
        var config: FMP4Config?
        var session: (any VideoDecodeSession)?
        var mode: Mode?
        /// Bumped whenever the session is replaced, so late completions of the old one are ignored.
        var generation = 0
        /// Sticky: after a fallback, hardware is never asked for again.
        var fellBack = false
        var recovering = false
        var closed = false
        var needsKeyframe = true
        var errorTimes: [Duration] = []
        /// The first input since the last picture, or since input resumed after a gap.
        var silentSince: Duration?
        var lastInput: Duration?
        var statistics = Statistics()

        /// Takes the session out; the caller invalidates it outside the lock.
        mutating func retireSession() -> (any VideoDecodeSession)? {
            let old = session
            session = nil
            generation += 1
            needsKeyframe = true
            errorTimes = []
            silentSince = nil
            lastInput = nil
            return old
        }
    }

    private let allowHardwareHEVC: Bool
    private let policy: Policy
    private let factory: any VideoDecodeSessionFactory
    private let now: @Sendable () -> Duration
    private let onPicture: @Sendable (DecodedPicture) -> Void
    private let onRestart: @Sendable () -> Void
    private let lock = NSLock()
    private var state = State()

    init(allowHardwareHEVC: Bool = false,
         policy: Policy = .standard,
         factory: any VideoDecodeSessionFactory = VideoToolboxSessionFactory(),
         now: @escaping @Sendable () -> Duration,
         onPicture: @escaping @Sendable (DecodedPicture) -> Void,
         onRestart: @escaping @Sendable () -> Void) {
        self.allowHardwareHEVC = allowHardwareHEVC
        self.policy = policy
        self.factory = factory
        self.now = now
        self.onPicture = onPicture
        self.onRestart = onRestart
    }

    deinit {
        state.session?.invalidate()
    }

    /// What the current session was asked for; nil before `configure`.
    var mode: Mode? { lock.withLock { state.mode } }
    /// From a fallback until the new session's first picture.
    var isRecovering: Bool { lock.withLock { state.recovering } }
    var statistics: Statistics { lock.withLock { state.statistics } }

    /// Called once per connection. The session is rebuilt even for an unchanged config, so a reconnect also recovers
    /// from a session that went bad (after sleep, say); a fallback stays in force.
    func configure(_ config: FMP4Config) {
        let change: (old: (any VideoDecodeSession)?, generation: Int, mode: Mode)? = lock.withLock {
            guard !state.closed else { return nil }
            state.config = config
            let old = state.retireSession()
            let hardware = !state.fellBack && (config.codec == .h264 || allowHardwareHEVC)
            state.mode = hardware ? .hardware : .software
            return (old, state.generation, hardware ? .hardware : .software)
        }
        guard let change else { return }
        change.old?.invalidate()
        makeSession(config: config, mode: change.mode, generation: change.generation)
    }

    func decode(_ sample: FMP4Sample) {
        let time = now()
        let target: (session: any VideoDecodeSession, generation: Int)? = lock.withLock {
            guard let session = state.session else { return nil }
            if state.needsKeyframe {
                guard sample.isKeyframe else { return nil }
                state.needsKeyframe = false
            }
            if let last = state.lastInput, time - last >= policy.silenceLimit {
                state.silentSince = nil
            }
            state.lastInput = time
            if state.silentSince == nil { state.silentSince = time }
            state.statistics.submitted += 1
            return (session, state.generation)
        }
        if let target {
            let pts = sample.pts
            let timescale = sample.timescale
            target.session.decode(sample) { [weak self] output in
                self?.complete(output, generation: target.generation, pts: pts, timescale: timescale)
            }
        }
        tick()
    }

    /// The watchdog. Also run after each sample, so it works between the owner's ticks.
    func tick() {
        let time = now()
        let fallback: (old: (any VideoDecodeSession)?, config: FMP4Config, generation: Int)? = lock.withLock {
            guard state.mode == .hardware, state.session != nil, let config = state.config else { return nil }
            let failing = recentErrors(at: time) >= policy.errorLimit
            let silent: Bool = if let since = state.silentSince, let last = state.lastInput {
                last - since >= policy.silenceLimit
            } else {
                false
            }
            guard failing || silent else { return nil }
            let old = state.retireSession()
            enterFallback()
            return (old, config, state.generation)
        }
        guard let fallback else { return }
        fallback.old?.invalidate()
        onRestart()
        makeSession(config: fallback.config, mode: .software, generation: fallback.generation)
    }

    /// Final: a late `configure` from a stream that is being stopped must not open a session.
    func invalidate() {
        let old = lock.withLock {
            state.closed = true
            state.config = nil
            return state.retireSession()
        }
        old?.invalidate()
    }

    // MARK: Private

    /// Call with `lock` held.
    private func enterFallback() {
        state.fellBack = true
        state.recovering = true
        state.mode = .software
    }

    /// Call with `lock` held.
    private func recentErrors(at time: Duration) -> Int {
        state.errorTimes.removeAll { time - $0 >= policy.errorWindow }
        return state.errorTimes.count
    }

    private func makeSession(config: FMP4Config, mode: Mode, generation: Int) {
        let session: any VideoDecodeSession
        do {
            session = try factory.makeSession(config: config, hardware: mode == .hardware)
        } catch {
            let retry = lock.withLock {
                state.statistics.errors += 1
                guard mode == .hardware, generation == state.generation else { return false }
                enterFallback()
                return true
            }
            if retry {
                onRestart()
                makeSession(config: config, mode: .software, generation: generation)
            }
            return
        }
        let wanted = lock.withLock {
            guard generation == state.generation else { return false }
            state.session = session
            return true
        }
        if !wanted { session.invalidate() }
    }

    /// Runs on whatever thread the session delivers on. It only records; `tick` acts on what it recorded.
    private func complete(_ output: DecodeOutput, generation: Int, pts: Int64, timescale: UInt32) {
        let time = now()
        let picture: DecodedPicture? = lock.withLock {
            guard generation == state.generation else { return nil }
            switch output {
            case let .picture(picture):
                state.statistics.decoded += 1
                state.silentSince = nil
                state.recovering = false
                return DecodedPicture(pixelBuffer: picture.pixelBuffer, pts: pts, timescale: timescale)
            case .failed:
                state.statistics.errors += 1
                // Only a hardware session has a fallback to count towards (and `tick` only prunes for one).
                if state.mode == .hardware { state.errorTimes.append(time) }
            case .dropped:
                state.statistics.dropped += 1
            }
            return nil
        }
        if let picture { onPicture(picture) }
    }
}

// MARK: - VideoToolbox

struct VideoToolboxSessionFactory: VideoDecodeSessionFactory {
    init() {}

    func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession {
        try VideoToolboxSession(config: config, hardware: hardware)
    }
}

private struct VideoToolboxError: Error {
    let status: OSStatus
}

/// All decoding runs on the session's own queue, so a decoder that hangs never blocks the stream's `onSample` (which
/// would stop the socket, and with it the watchdog's input). The backlog is bounded: beyond it, samples are dropped up
/// to the next keyframe.
private final class VideoToolboxSession: VideoDecodeSession, @unchecked Sendable {
    /// About 5 s at 25 fps: more than the burst that follows a network stall (the client gives up on a silent socket
    /// after 2 s), so only a decoder that is stuck or cannot keep up drops. Dropping on a burst would cost the picture
    /// until the next keyframe, which the silence watchdog would take for a dead decoder.
    private static let maxBacklog = 128

    let usesHardware: Bool
    private let session: VTDecompressionSession
    private let format: CMVideoFormatDescription
    private let queue = DispatchQueue(label: "sentinel.decode", qos: .userInteractive)
    private let lock = NSLock()
    private var backlog = 0
    private var resyncing = false
    private var dead = false

    init(config: FMP4Config, hardware: Bool) throws {
        format = try config.makeFormatDescription()
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: hardware,
        ]
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else { throw VideoToolboxError(status: status) }
        session = created
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var value: CFBoolean?
        let copied = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(created, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: kCFAllocatorDefault, valueOut: $0)
        }
        usesHardware = copied == noErr && value.map(CFBooleanGetValue) == true
    }

    deinit {
        if !dead { VTDecompressionSessionInvalidate(session) }
    }

    func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void) {
        let accepted = lock.withLock {
            guard !dead, !resyncing || sample.isKeyframe else { return false }
            resyncing = backlog >= Self.maxBacklog
            guard !resyncing else { return false }
            backlog += 1
            return true
        }
        guard accepted else {
            completion(.dropped)
            return
        }
        // VideoToolbox can report one failure both as the return value and to the handler.
        let once = Once { [weak self] output in
            self?.lock.withLock { self?.backlog -= 1 }
            completion(output)
        }
        queue.async { [self] in submit(sample, once: once) }
    }

    /// Returns at once: invalidating a stuck session may block, and the caller can be the main thread.
    func invalidate() {
        lock.withLock { dead = true }
        DispatchQueue.global(qos: .utility).async { [self] in VTDecompressionSessionInvalidate(session) }
    }

    private func submit(_ sample: FMP4Sample, once: Once) {
        guard !lock.withLock({ dead }) else {
            once.call(.dropped)
            return
        }
        let buffer: CMSampleBuffer
        do {
            buffer = try makeSampleBuffer(sample)
        } catch {
            once.call(.failed((error as? VideoToolboxError)?.status ?? kVTVideoDecoderBadDataErr))
            return
        }
        let timescale = sample.timescale
        let pts = sample.pts
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: buffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { status, _, image, _, _ in
            if status != noErr {
                once.call(.failed(status))
            } else if let image {
                once.call(.picture(DecodedPicture(pixelBuffer: image, pts: pts, timescale: timescale)))
            } else {
                once.call(.dropped)
            }
        }
        if status != noErr { once.call(.failed(status)) }
    }

    /// The demuxer's samples are already length-prefixed, as the format description's avcC/hvcC says.
    private func makeSampleBuffer(_ sample: FMP4Sample) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: sample.data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: sample.data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw VideoToolboxError(status: status) }
        status = sample.data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0,
                                                 dataLength: bytes.count)
        }
        guard status == noErr else { throw VideoToolboxError(status: status) }

        let scale = CMTimeScale(clamping: sample.timescale)
        var timing = CMSampleTimingInfo(duration: CMTime(value: Int64(sample.duration), timescale: scale),
                                        presentationTimeStamp: CMTime(value: sample.pts, timescale: scale),
                                        decodeTimeStamp: CMTime(value: sample.dts, timescale: scale))
        var size = sample.data.count
        var buffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw VideoToolboxError(status: status) }
        return buffer
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable (DecodeOutput) -> Void)?

    init(_ body: @escaping @Sendable (DecodeOutput) -> Void) { self.body = body }

    func call(_ output: DecodeOutput) {
        let pending = lock.withLock {
            defer { body = nil }
            return body
        }
        pending?(output)
    }
}
