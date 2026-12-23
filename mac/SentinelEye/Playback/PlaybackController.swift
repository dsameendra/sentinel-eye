// Frame-locked playback of one or more cameras (U-40, AC-405; port of the policy in web/js/playback.js and
// wcplayer.js): one master clock, one recorder session per pane, a new socket for a seek that needs new footage.
// It draws nothing: the screen calls `tick()` once per display frame and reads what each pane shows.
import Foundation
import SentinelCore

@MainActor
public final class PlaybackController {
    /// Look-ahead must leave the step-back window and the shown frame inside the decoded-frame cap.
    private static let maxAhead = PaneStoreConstants.maxDecodedFrames - PaneStoreConstants.stepBackWindow - 1
    private static let batchSize = 32
    /// Behind the decode position by more than this, decoding jumps to a later keyframe.
    private static let jumpLag = 16
    private static let keepBehindSeconds = 60.0
    private static let maxFrames = 20_000
    private static let reopenIntervalMs = 5_000.0
    private static let refusedSpeedMs = 10_000.0

    private final class Pane {
        let channel: String
        var session: PaneSession?
        /// The frame on screen.
        var shown: (time: Double, segment: PlaybackSegment?)?
        var finish: PlaybackCloseDisposition?
        var error: String?
        var reopenedAt: Double?
        var seeking = false
        var queued: (busy: Int, limit: Int)?
        /// An earlier session of this camera made a picture.
        var madePicture = false

        init(channel: String) { self.channel = channel }
    }

    public var focusPane = 0
    /// nil when no seek is in progress, else how far the slowest pane is through its keyframe pre-roll.
    public private(set) var seekProgress: Double?

    public var masterTime: Double { clock.time() }
    public var isPlaying: Bool { clock.playing }
    public var isWaiting: Bool { clock.waiting }
    public var speed: Double { clock.speed }

    private let panes: [Pane]
    private let connector: PlaybackConnector
    private let makeDecoder: @Sendable (PaneCodec) -> any PaneDecoderProtocol
    private let canChangeFeedSpeed: Bool
    private let utcOffsetMinutes: Int?
    private let now: @Sendable () -> Double
    private let clock: MasterClock
    private var seekTarget: Double?
    private var closed = false

    /// - Parameters:
    ///   - channels: one pane per camera id.
    ///   - canChangeFeedSpeed: false for a viewer, whose feed is always 1x (the server ignores `speed`).
    ///   - utcOffsetMinutes: the recorder's offset; nil (unknown) means no time labels.
    ///   - now: milliseconds, drives the master clock and the rate limits.
    public init(channels: [String],
                connector: @escaping PlaybackConnector,
                makeDecoder: @escaping @Sendable (PaneCodec) -> any PaneDecoderProtocol,
                canChangeFeedSpeed: Bool,
                utcOffsetMinutes: Int?,
                now: @escaping @Sendable () -> Double) {
        self.panes = channels.map(Pane.init(channel:))
        self.connector = connector
        self.makeDecoder = makeDecoder
        self.canChangeFeedSpeed = canChangeFeedSpeed
        self.utcOffsetMinutes = utcOffsetMinutes
        self.now = now
        self.clock = MasterClock(now: now)
    }

    // MARK: - transport

    /// Every pane goes to `epoch`, keeping play or pause. A pane already holding it is left alone.
    public func seek(to epoch: Double) {
        guard !closed, PlaybackFrameParser.isUsableTime(epoch) else { return }
        clock.seek(epoch)
        seekTarget = epoch
        let needing = Set(SeekPlanner.panesNeedingSession(panes.map(buffer), target: epoch))
        for (index, pane) in panes.enumerated() {
            pane.seeking = needing.contains(index)
            if pane.seeking {
                pane.shown = nil
                open(index, at: epoch)
            }
        }
        updateSeekProgress(epoch)
    }

    public func play() {
        guard !closed else { return }
        clock.play()
        let time = clock.time()
        for (index, pane) in panes.enumerated() {
            guard let session = pane.session, session.ended, pane.finish == nil, pane.error == nil,
                  !covers(session, time + 1) else { continue }
            open(index, at: time)
        }
    }

    public func pause() {
        clock.pause()
    }

    /// False, and nothing changes, above what the recorder's budget allows for this many panes (web: _pickSpeed).
    @discardableResult
    public func setSpeed(_ speed: Double) -> Bool {
        guard speed > 0, let most = Double(FeedPlan.maxSpeedFor(panes: panes.count)), speed <= most else { return false }
        clock.setSpeed(speed)   // each pane's feed follows on the next tick
        return true
    }

    /// One frame of the focus pane on or back; every pane then shows its frame for that instant.
    public func step(_ direction: Int) async {
        guard !closed, direction != 0, panes.indices.contains(focusPane) else { return }
        pause()
        let pane = panes[focusPane]
        let session = pane.session
        let time = clock.time()
        // The frame at T rather than the one last drawn, so that a quick second step is not lost.
        let times = session?.history.times ?? []
        let at = MasterClock.shownIndex(times, time)
        let from = at >= 0 ? times[at] : time
        let deadline = ContinuousClock.now + SeekPlanner.nextFrameTimeout
        while !closed {
            let open = session.map { !$0.ended && pane.finish == nil && pane.error == nil } ?? false
            switch SeekPlanner.step(times: session?.history.times ?? [], from: from, direction: direction,
                                    sessionOpen: open) {
            case .move(let next):
                clock.seek(next)
                return
            case .reopen(let at):
                seek(to: at)
                return
            case .none:
                return
            case .waitForNext:
                guard ContinuousClock.now < deadline else { return }
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                // moved meanwhile
                guard clock.time() == time, pane.session === session else { return }
            }
        }
    }

    public func close() {
        closed = true
        seekProgress = nil
        for pane in panes {
            pane.session?.close()
            pane.session = nil
        }
    }

    // MARK: - what a pane shows

    public func shownTime(pane: Int) -> Double? {
        panes.indices.contains(pane) ? panes[pane].shown?.time : nil
    }

    public func paneStatus(pane: Int) -> PaneStatus {
        guard panes.indices.contains(pane) else { return .off }
        return info(panes[pane], clock.time()).state
    }

    /// How the pane's socket ended, when it did not end normally.
    public func paneFinish(pane: Int) -> PlaybackCloseDisposition? {
        panes.indices.contains(pane) ? panes[pane].finish : nil
    }

    /// Set while the server has the pane waiting for one of its playback sessions (W-003).
    public func paneQueued(pane: Int) -> (busy: Int, limit: Int)? {
        panes.indices.contains(pane) ? panes[pane].queued : nil
    }

    /// The server's error message.
    public func paneError(pane: Int) -> String? {
        panes.indices.contains(pane) ? panes[pane].error : nil
    }

    public func timeLabel(pane: Int) -> TimeLabel? {
        guard panes.indices.contains(pane), let shown = panes[pane].shown else { return nil }
        return TimeLabel(frameTime: shown.time, segment: shown.segment, utcOffsetMinutes: utcOffsetMinutes)
    }

    // MARK: - the display frame

    /// Where each pane stands at T, whether the clock must wait, then each pane's picture, decoding and feed.
    public func tick() {
        guard !closed else { return }
        var time = clock.time()
        let states = panes.map { info($0, time) }
        if clock.playing {
            if let next = MasterClock.gapJump(states, time) {
                clock.seek(next)
                time = next
            }
            clock.setWaiting(MasterClock.shouldWait(states, clock.waiting))
        } else {
            clock.setWaiting(false)
        }
        time = clock.time()
        if clock.playing { reopenEnded(time) }
        for (index, pane) in panes.enumerated() {
            guard let session = pane.session else { continue }
            present(pane, session, time)
            decode(index, session, time)
            steer(pane, session, time)
            evict(session, time)
        }
        updateSeekProgress(time)
    }

    // MARK: - sessions

    private var feedSpeed: String {
        canChangeFeedSpeed ? FeedPlan.maxSpeedFor(panes: panes.count) : "1"
    }

    private func open(_ index: Int, at epoch: Double) {
        let pane = panes[index]
        if pane.session?.worker.madePicture == true { pane.madePicture = true }
        pane.session?.close()
        pane.finish = nil
        pane.error = nil
        pane.queued = nil
        let speed = feedSpeed
        let connection = connector(pane.channel, SeekPlanner.startString(epoch), speed)
        let session = PaneSession(connection: connection, pane: index, scale: speed, madePicture: pane.madePicture)
        pane.session = session
        // Read as events arrive, paused or not: the feed is held by command, and a socket left unread would
        // stop answering the server's pings.
        session.reader = Task { [weak self, weak session] in
            for await event in connection.events {
                guard let self, let session, !Task.isCancelled else { return }
                self.handle(event, index, session)
            }
            if !Task.isCancelled { session?.ended = true }
        }
    }

    private func handle(_ event: PlaybackEvent, _ index: Int, _ session: PaneSession) {
        let pane = panes[index]
        guard pane.session === session else { return }   // replaced meanwhile
        switch event {
        case .attempt:
            pane.queued = nil
        case .note(let note):
            handle(note, pane, session)
        case .frame(let frame):
            session.history.append(frame, segment: session.segment)
            bound(session)
        case .finished(let disposition, _):
            session.ended = true
            pane.queued = nil
            if disposition != .feedEnded { pane.finish = disposition }
        }
    }

    private func handle(_ note: PlaybackNote, _ pane: Pane, _ session: PaneSession) {
        switch note {
        case .playing(let segment):
            pane.queued = nil
            if let scale = segment.scale { session.feed.scale = scale }
            apply(segment, session)
        case .segment(let segment):
            pane.queued = nil
            apply(segment, session)
        case .feed(let scale, _, let refused):
            if refused == "hold" {
                session.feed.hold = false
            } else if let refused {
                session.refusedScale = refused
                session.refusedAt = now()
                session.feed.scale = scale
            }
        case .error(let message):
            pane.queued = nil
            pane.error = message.isEmpty ? "Playback failed" : message
        case .queued(let busy, let limit):
            pane.queued = (busy, limit)
        }
    }

    /// The recorder could not serve the instant asked for: the clock moves back to where the session starts.
    private func apply(_ segment: PlaybackSegment, _ session: PaneSession) {
        session.segment = segment
        guard let target = seekTarget,
              let back = SeekPlanner.rewindTarget(displayFrom: segment.displayFrom, seekTarget: target,
                                                  masterTime: clock.time()) else { return }
        clock.seek(back)
        seekTarget = back
    }

    /// A feed that ended (a server restart, a network blip, a server that ignores "hold") is reopened at T as T
    /// nears the end of what it has; at most every 5 s a pane, so a session that keeps closing cannot spin.
    private func reopenEnded(_ time: Double) {
        for (index, pane) in panes.enumerated() {
            guard let session = pane.session, session.ended, pane.finish == nil, pane.error == nil,
                  let newest = session.history.times.last, (newest - time) / clock.speed < 2 else { continue }
            if let last = pane.reopenedAt, now() - last <= Self.reopenIntervalMs { continue }
            pane.reopenedAt = now()
            open(index, at: time)
        }
    }

    // MARK: - per pane

    private func buffer(_ pane: Pane) -> PaneBuffer {
        let session = pane.session
        let open = session != nil && session?.ended == false && pane.finish == nil && pane.error == nil
        return PaneBuffer(sessionOpen: open, first: session?.history.times.first, newest: session?.history.times.last)
    }

    private func covers(_ session: PaneSession, _ time: Double) -> Bool {
        guard let first = session.history.times.first, let newest = session.history.times.last else { return false }
        return time >= first - MasterClock.eps && time <= newest + MasterClock.eps
    }

    private func info(_ pane: Pane, _ time: Double) -> PaneSyncInfo {
        let off = pane.finish != nil || pane.error != nil
        guard let session = pane.session else { return PaneSyncInfo(state: off ? .off : .connecting) }
        let times = session.history.times
        let at = MasterClock.shownIndex(times, time)
        let current = at >= 0 ? times[at] : nil
        let input = PaneStateInput(
            off: off,
            first: times.first,
            newest: times.last,
            ended: session.ended,
            cur: current,
            next: at + 1 < times.count ? times[at + 1] : nil,
            shownOk: current.map {
                session.worker.has($0) || session.worker.isBlank($0) || session.undecodable == $0
            } ?? false)
        return PaneSyncInfo(state: MasterClock.paneState(input, time),
                            ahead: MasterClock.aheadWall(input, time, clock.speed),
                            next: input.next)
    }

    /// The frame for T is chosen from what has arrived and shown once it is decoded. Until then the previous
    /// picture stays, unless it is later than T: a later frame is never shown.
    private func present(_ pane: Pane, _ session: PaneSession, _ time: Double) {
        let history = session.history
        let at = MasterClock.shownIndex(history.times, time)
        guard at >= 0 else {
            if !history.times.isEmpty { pane.shown = nil }
            return
        }
        let wanted = history.times[at]
        if session.worker.has(wanted) {
            pane.shown = (wanted, history[history.indexes[at]].segment)
            session.restartedFor = nil
            session.undecodable = nil
        } else if let shown = pane.shown, shown.time > max(time, wanted) + MasterClock.eps {
            pane.shown = nil
        }
    }

    /// Hands the decoder its next batch: everything up to the frame for T (the pre-roll included), then a little
    /// ahead. Going back past the decoded frames, or far forward, restarts at the keyframe before T.
    private func decode(_ index: Int, _ session: PaneSession, _ time: Double) {
        let history = session.history
        let at = MasterClock.shownIndex(history.times, time)
        // What was tried for another frame says nothing about this one. Checked while the worker is busy too, or a
        // seek made then would leave the record behind and the frame it names blank for good.
        if at >= 0, session.restartedFor != history.times[at] { session.restartedFor = nil }
        if at >= 0, session.undecodable != history.times[at] { session.undecodable = nil }
        let worker = session.worker
        guard !worker.isBusy else { return }
        if worker.hasGivenUp {
            panes[index].error = "This camera's recording can't be decoded"
            session.close()
            return
        }
        session.cursor = max(session.cursor, history.base)
        var restart = false

        if at >= 0 {
            let wanted = history.times[at]
            let wantedIndex = history.indexes[at]
            if !worker.has(wanted), !worker.isBlank(wanted) {
                if session.cursor > wantedIndex {
                    if session.restartedFor != wanted, let key = history.keyframe(atOrBefore: wantedIndex) {
                        session.cursor = key
                        session.restartedFor = wanted
                        restart = true
                    } else {
                        session.undecodable = wanted   // don't hold the clock for it
                    }
                } else if wantedIndex - session.cursor > Self.jumpLag,
                          let key = history.keyframe(atOrBefore: wantedIndex), key > session.cursor + Self.jumpLag / 2 {
                    session.cursor = key
                    restart = true
                }
            }
        }

        let limit = min(MasterClock.decodeAhead(clock.speed), Self.maxAhead)
        var ahead = 0
        var fed = session.cursor - 1
        while !restart, ahead < limit, fed >= history.base, history[fed].frame.time > time + MasterClock.eps {
            ahead += 1
            fed -= 1
        }

        var batch: [PlaybackFrame] = []
        var codec = session.codec
        while session.cursor < history.end, batch.count < Self.batchSize {
            let unit = history[session.cursor]
            if unit.frame.time > time + MasterClock.eps {
                if ahead >= limit { break }
                ahead += 1
            }
            let unitCodec: PaneCodec = unit.segment?.codec == "h264" ? .h264 : .hevc
            if unitCodec != codec {
                if !batch.isEmpty { break }
                codec = unitCodec
                session.decoder = nil
            }
            batch.append(unit.frame)
            session.cursor += 1
        }
        guard let codec, !batch.isEmpty else { return }
        session.codec = codec
        if session.decoder == nil {
            session.decoder = makeDecoder(codec)
            restart = true
        }
        if let decoder = session.decoder { worker.submit(batch, to: decoder, restart: restart) }
    }

    /// Holds the recorder's feed once enough is buffered and resumes it as T catches up; short of footage, asks
    /// for the fastest feed the budget allows (never for a viewer).
    private func steer(_ pane: Pane, _ session: PaneSession, _ time: Double) {
        guard session.segment != nil, !session.ended, pane.error == nil else { return }
        let history = session.history
        let ahead = MasterClock.aheadWall(PaneStateInput(newest: history.times.last), time, clock.speed)
        let at = MasterClock.shownIndex(history.times, time)
        let bytes = at >= 0 ? history.bytesAhead(of: history.indexes[at]) : history.bytes   // ahead of T only
        let plan = FeedPlan.plan(ahead, session.feed,
                                 FeedPlan.Options(speed: clock.speed, maxSpeed: feedSpeed, bytes: bytes))
        if plan.hold != session.feed.hold {
            session.connection.send(plan.hold ? .hold : .resume)
            session.feed.hold = plan.hold
        }
        let refused = session.refusedScale == plan.scale && now() - session.refusedAt < Self.refusedSpeedMs
        if canChangeFeedSpeed, plan.scale != session.feed.scale, !refused {
            session.connection.send(.speed(plan.scale))
            session.feed.scale = plan.scale
        }
    }

    /// Drops footage more than a minute behind T, from a keyframe on and never past the decode position.
    private func evict(_ session: PaneSession, _ time: Double) {
        if let key = session.history.keyframe(recordedBy: time - Self.keepBehindSeconds, upTo: session.cursor - 1) {
            session.history.drop(before: key)
        }
    }

    /// Caps what one session holds, even with no ticks: past the cap everything before the GOP of the frame at T
    /// goes (never past the decode position, never the frame on screen); past twice the cap (a server that
    /// ignores "hold") the feed is closed, to be reopened when T gets there.
    private func bound(_ session: PaneSession) {
        guard session.history.bytes > FeedConstants.maxBytes || session.history.count > Self.maxFrames else { return }
        let at = MasterClock.shownIndex(session.history.times, clock.time())
        if at >= 0, let key = session.history.keyframe(atOrBefore: min(session.cursor - 1, session.history.indexes[at])) {
            session.history.drop(before: key)
        }
        if session.history.bytes > 2 * FeedConstants.maxBytes || session.history.count > 2 * Self.maxFrames {
            session.ended = true
            session.reader?.cancel()
            session.connection.close()
        }
    }

    private func updateSeekProgress(_ time: Double) {
        var slowest: Double?
        let target = seekTarget ?? time
        for pane in panes where pane.seeking {
            let state = info(pane, time).state
            let newest = pane.session?.history.times.last
            let arrived = newest.map { $0 >= target - MasterClock.eps } ?? false
            let landed = (arrived || pane.session?.ended == true) && state == .ok
            if state == .off || state == .gap || landed {
                pane.seeking = false
                continue
            }
            let progress = SeekPlanner.progress(first: pane.session?.history.times.first, newest: newest,
                                                target: target)
            slowest = min(slowest ?? 1, progress)
        }
        seekProgress = slowest
    }
}
