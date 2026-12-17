// One camera's playback pane: a Swift port of web/js/wcplayer.js's store / decode pump / status / feed steering,
// with VideoToolbox in place of WebCodecs. A passive renderer of the shared MasterClock: what it presents is the
// newest decoded frame whose recorded time is <= T. What arrives is kept *encoded* (length-prefixed samples) a
// few seconds ahead and up to a minute behind T; only a handful of frames around T are decoded.
import CoreVideo
import Foundation
import PlaybackCore

enum PaneState: String { case idle, connecting, queued, playing, paused, error }

private let KEEP_ENCODED_BEHIND_S = 60.0
private let MAX_INFLIGHT = 8
private let MAX_INFLIGHT_PRE = 32

struct Chunk { var t: Double; var key: Bool; var sample: Data; var params: ParamSets; var shown: Bool }
struct DecodedFrame { var t: Double; var pb: CVPixelBuffer }

final class Pane {
    let channel: String
    let decoderMode: DecoderMode
    let host: String
    let clock: MasterClock
    var maxSpeed: () -> String = { "1" }
    var keepBehind = 8
    var webByteCap = false   // true: wcplayer.js's exact rule (total bytes), which can deadlock at high bitrates
    var onSegment: ((Pane, SegmentInfo) -> Void)?
    var onPresent: ((Pane, CVPixelBuffer, Double) -> Void)?
    var onState: ((Pane, PaneState, String?) -> Void)?

    private(set) var state: PaneState = .idle
    private var link: WSLink?
    var connected: Bool { link != nil }
    private(set) var codec: Codec = .hevc
    private(set) var segment: SegmentInfo?
    private var decoder: ChannelDecoder?
    private enum Cfg { case new, ready, failed }
    private var cfg: Cfg = .new
    private var generation: UInt64 = 0

    private(set) var chunks: [Chunk] = []
    private var base = 0
    private(set) var dispT: [Double] = []
    private var dispI: [Int] = []
    private(set) var bytes = 0.0
    private var decodePos = 0
    private var inflight = 0
    private(set) var frames: [DecodedFrame] = []
    private(set) var painted: Double?
    private(set) var ended = false
    private var feed = FeedState(hold: false, scale: nil)
    private var feedAck: FeedAck?
    private var refusedAt = 0.0
    private var notReady = 0
    var retryDelay = 2.0
    private(set) var decodeErrors = 0
    private(set) var framesPresented = 0
    private(set) var framesReceived = 0
    private(set) var feedHolds = 0
    private(set) var feedRefused = 0
    private(set) var framesBeforeDisplayFrom = 0
    var lastDecoderInfo: String { decoder.map { "\($0.codec.rawValue) hw=\($0.usingHardware.map { $0 ? "HW" : "SW" } ?? "SW (VT reports no HW property)") sessions=\($0.created)" } ?? "-" }
    var usingHardware: Bool? { decoder?.usingHardware }

    init(channel: String, host: String, clock: MasterClock, decoderMode: DecoderMode) {
        self.channel = channel; self.host = host; self.clock = clock; self.decoderMode = decoderMode
    }

    // MARK: store
    private func reset() {
        frames.removeAll(); chunks.removeAll(); base = 0; dispT.removeAll(); dispI.removeAll(); bytes = 0
        decodePos = 0; inflight = 0; painted = nil; ended = false
        feed = FeedState(hold: false, scale: nil); feedAck = nil
        generation &+= 1
    }

    // MARK: connection
    func connect(iso: String) {
        disconnect()
        reset()
        setupDecoder()
        setState(.connecting)
        segment = nil
        let scale = maxSpeed()
        var c = URLComponents()
        c.scheme = "ws"; c.host = host.split(separator: ":").first.map(String.init); c.port = host.split(separator: ":").last.flatMap { Int($0) }
        c.path = "/api/playback/ws"
        c.queryItems = [URLQueryItem(name: "channel", value: channel), URLQueryItem(name: "start", value: iso), URLQueryItem(name: "speed", value: scale)]
        let l = WSLink(url: c.url!)
        link = l
        feed = FeedState(hold: false, scale: scale)
        l.onText = { [weak self, weak l] s in guard let self, self.link === l else { return }; self.notReady = 0; self.onText(s) }
        l.onData = { [weak self, weak l] d in guard let self, self.link === l else { return }; self.notReady = 0; self.onBinary(d) }
        l.onClose = { [weak self, weak l] code, err, status in
            guard let self, self.link === l else { return }
            // 4409 ("not calibrated yet, retry") and the other refuse-before-accept closes reach a non-browser
            // client as a failed handshake (no close code, HTTP 403): retry while nothing has arrived, like the
            // web player does for 1006, every `retryDelay` s up to 30 times.
            if self.segment == nil, code == nil || code == 4409, self.notReady < 30 {
                self.notReady += 1
                self.link = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + self.retryDelay) { [weak self] in
                    if let self, self.link == nil, self.state == .connecting { self.connect(iso: iso) }
                }
                return
            }
            self.link = nil
            if self.state != .error { self.ended = true; self.setState(.paused) }
        }
    }

    func disconnect(keepStore: Bool = false) {
        if let l = link { link = nil; l.close() }
        if keepStore { ended = true }
    }

    private func send(_ pairs: [(String, Any)]) { link?.send(controlJSON(pairs)) }

    private func setState(_ s: PaneState, _ msg: String? = nil) {
        if state == s && msg == nil { return }
        state = s
        onState?(self, s, msg)
    }

    // MARK: decoder
    private func setupDecoder() {
        decoder?.invalidate()
        decodeErrors = 0; inflight = 0
        let d = ChannelDecoder(codec: codec, mode: decoderMode)
        d.onOutput = { [weak self] gen, t, pb, st in self?.onDecoded(gen: gen, t: t, pb: pb, status: st) }
        decoder = d
        cfg = .new
    }

    private func configure(_ ps: ParamSets) {
        guard let d = decoder else { return }
        d.codec = codec
        do { try d.configure(ps); cfg = .ready }
        catch { cfg = .failed; setState(.error, "decoder: \(error)") }
    }

    private func chunk(_ i: Int) -> Chunk { chunks[i - base] }
    private var end: Int { base + chunks.count }

    private func decodeFrom(_ i: Int) {
        var k = min(i, end - 1)
        while k >= base && !chunk(k).key { k -= 1 }
        if k < base { return }
        generation &+= 1          // outputs of the old run are dropped when they arrive
        inflight = 0
        decodePos = k
        let want = chunk(i).t
        frames.removeAll { $0.t > want + EPS }
    }

    private func decodedAt(_ t: Double) -> DecodedFrame? {
        let i = frameAt(frames.map { $0.t }, t)
        return i >= 0 && abs(frames[i].t - t) < 1e-4 ? frames[i] : nil
    }

    /// Feed the decoder up to the frame for T, then a few frames ahead (decodeAhead), never more than MAX_INFLIGHT.
    func pump() {
        if cfg == .new {
            if let k = chunks.first(where: { $0.key && $0.params.complete }) { configure(k.params) }
            if cfg != .ready { return }
        }
        guard cfg == .ready, let dec = decoder else { return }
        let T = clock.time()
        let want = shownIndex(dispT, T)
        if want >= 0 {
            let wi = dispI[want]
            let have = decodedAt(dispT[want]) != nil
            if !have && decodePos > wi && inflight == 0 { decodeFrom(wi) }
            else if !have && wi - decodePos > 2 * MAX_INFLIGHT {
                var k = wi
                while k > decodePos && !chunk(k).key { k -= 1 }
                if k > decodePos + MAX_INFLIGHT { decodeFrom(k) }
            }
        }
        let aheadCap = decodeAhead(clock.speed)
        var ahead = 0
        var i = frames.count - 1
        while i >= 0 && frames[i].t > T + EPS { ahead += 1; i -= 1 }
        while decodePos < end {
            let c = chunk(decodePos)
            let pre = c.t < T - EPS
            if inflight >= (pre ? MAX_INFLIGHT_PRE : MAX_INFLIGHT) || (!pre && ahead + inflight >= aheadCap) { break }
            if c.key, c.params.complete, c.params != dec.params { configure(c.params) }   // parameter sets changed: new session
            decodePos += 1
            let st = dec.decode(sample: c.sample, t: c.t, gen: generation)
            if st == noErr { inflight += 1 } else { decodeErrors += 1 }
        }
    }

    private func onDecoded(gen: UInt64, t: Double, pb: CVPixelBuffer?, status: OSStatus) {
        if gen != generation { return }
        inflight = max(0, inflight - 1)
        guard let pb, status == noErr else { decodeErrors += 1; pump(); return }
        var i = frames.count
        while i > 0 && frames[i - 1].t > t { i -= 1 }
        if i > 0 && abs(frames[i - 1].t - t) < 1e-4 { /* re-decode of one we have */ } else { frames.insert(DecodedFrame(t: t, pb: pb), at: i) }
        trim()
        pump()
    }

    private func trim() {
        let T = clock.time()
        let times = frames.map { $0.t }
        var s = frameAt(times, T)
        if s < 0 { s = 0 }
        let lo = max(0, s - keepBehind), hi = s + decodeAhead(clock.speed)
        if lo == 0 && hi >= frames.count - 1 { return }
        frames = frames.enumerated().filter { $0.offset >= lo && $0.offset <= hi }.map { $0.element }
    }

    // MARK: render (every display tick)
    func render(_ T: Double) {
        pump()
        trim()
        let want = shownIndex(dispT, T)
        if want >= 0, let f = decodedAt(dispT[want]), f.t != painted {
            painted = f.t
            framesPresented += 1
            if let df = segment?.displayFrom, f.t < df - 0.02 { framesBeforeDisplayFrom += 1 }
            onPresent?(self, f.pb, f.t)
        }
        steerFeed(T)
        evict(T)
    }

    func status(_ T: Double) -> (state: PaneStatus, ahead: Double, cur: Double?, next: Double?, newest: Double?, ended: Bool) {
        let n = dispT.count
        let i = shownIndex(dispT, T)
        let cur = i >= 0 ? dispT[i] : nil
        let nxt = i + 1 < n ? dispT[i + 1] : nil
        let isEnded = ended || (link == nil && n > 0)
        let off = state == .error || cfg == .failed || (link == nil && n == 0 && !ended && state != .connecting)
        let p = PaneInfo(off: off, first: dispT.first, newest: dispT.last, ended: isEnded, cur: cur, next: nxt,
                         shownOk: cur != nil && decodedAt(cur!) != nil)
        let st: PaneStatus = (state == .queued && n == 0) ? .connecting : paneState(p, T)
        return (st, aheadWall(ended: isEnded, newest: dispT.last, T: T, speed: clock.speed), cur, nxt, dispT.last, isEnded)
    }

    private func steerFeed(_ T: Double) {
        guard link != nil, segment != nil else { return }
        let ahead = aheadWall(ended: false, newest: dispT.last, T: T, speed: clock.speed)
        // DEVIATION from wcplayer.js, which passes the pane's *total* encoded bytes (ahead and behind T): with the
        // recorder's real ~5 KB frames that never reaches the 48 MB cap, but a pane whose buffer *behind* T alone
        // exceeds it (here 4 Mbit/s synthetic footage, 96 s of it) holds the feed while starved for T: T can't
        // advance, eviction can't free anything (the next keyframe is within KEEP_ENCODED_BEHIND_S), so playback
        // stalls for good. Counting only what is buffered ahead of T keeps the cap's purpose and cannot deadlock.
        let wi = shownIndex(dispT, T)
        var aheadBytes = 0.0
        if wi >= 0 { var k = max(base, dispI[wi] + 1); while k < end { aheadBytes += Double(chunk(k).sample.count); k += 1 } }
        let plan = feedPlan(ahead: ahead, cur: feed, speed: clock.speed, maxSpeed: maxSpeed(), bytes: webByteCap ? bytes : aheadBytes)
        if plan.hold != feed.hold {
            send([("type", plan.hold ? "hold" : "resume")])
            feed.hold = plan.hold
            if plan.hold { feedHolds += 1 }
        }
        let suppressed = feedAck?.refused == plan.scale && (ProcessInfo.processInfo.systemUptime - refusedAt) < 10
        if plan.scale != feed.scale && !suppressed {
            send([("type", "speed"), ("scale", plan.scale!)])
            feed.scale = plan.scale
        }
        if bytes > 2 * FEED.maxBytes { disconnect(keepStore: true) }   // an older server that ignores "hold"
    }

    private func evict(_ T: Double) {
        let limit = T - KEEP_ENCODED_BEHIND_S
        var cut = -1
        var i = base
        while i < min(decodePos, end) {
            let c = chunk(i)
            if c.t > limit { break }
            if c.key && i > base { cut = i }
            i += 1
        }
        if cut <= base { return }
        let n = cut - base
        for c in chunks.prefix(n) { bytes -= Double(c.sample.count) }
        chunks.removeFirst(n)
        base = cut
        var d = 0
        while d < dispI.count && dispI[d] < cut { d += 1 }
        if d > 0 { dispI.removeFirst(d); dispT.removeFirst(d) }
    }

    // MARK: messages
    private func onText(_ s: String) {
        guard let note = parseNote(s) else { return }
        switch note {
        case .playing(let seg):
            if let sc = seg.scale { feed.scale = sc }
            applySegment(seg)
            setState(.playing)
        case .segment(let seg): applySegment(seg)
        case .feed(let ack):
            feedAck = ack
            if let r = ack.refused, r != "hold" { refusedAt = ProcessInfo.processInfo.systemUptime; feed.scale = ack.scale; feedRefused += 1 }
            if ack.refused == "hold" { feed.hold = false }
        case .queued: setState(.queued)
        case .error(let m): setState(.error, m)
        }
    }

    private func applySegment(_ seg: SegmentInfo) {
        if let c = Codec(rawValue: seg.codec), c != codec, cfg != .new || decoder == nil { codec = c; setupDecoder() } else if let c = Codec(rawValue: seg.codec) { codec = c }
        segment = seg
        onSegment?(self, seg)
    }

    private func onBinary(_ d: Data) {
        guard let (h, au) = parseFrame(d) else { return }
        framesReceived += 1
        let cu = convertAccessUnit(au, codec: codec)
        // A frame no newer than one already received (a recorder that restarted from a keyframe): decoded for the
        // ones after it, never shown as new, so the picture can't jump back.
        let shown = dispT.isEmpty || h.t > dispT.last! + 1e-6
        let i = end
        chunks.append(Chunk(t: h.t, key: h.key || cu.key, sample: cu.sample, params: cu.params, shown: shown))
        bytes += Double(cu.sample.count)
        if shown { dispT.append(h.t); dispI.append(i) }
        if decoder != nil { pump() }
    }

    // MARK: controls
    func stepTime(_ T: Double, _ dir: Int) -> Double? { PlaybackCore.stepTime(dispT, T, dir) }
    func covers(_ t: Double) -> Bool {
        guard let f = dispT.first, let l = dispT.last else { return false }
        return t >= f - EPS && t <= l + EPS
    }
    var hasSocket: Bool { link != nil }
    func shutdown() { disconnect(); decoder?.invalidate(); frames.removeAll() }
}
