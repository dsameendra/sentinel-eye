// The playback coordinator: a Swift port of the orchestration in web/js/playback.js (seekTo / play / pause /
// setSpeed / stepFrame / _tick / _onSegment) over four Panes and one MasterClock, plus the instrumentation that
// judges frame lock: one log row per display tick.
import AppKit
import CoreVideo
import Foundation
import PlaybackCore
import SwiftUI

struct TickRow {
    var tick: Int, wall: Double, T: Double, playing: Bool, waiting: Bool, running: Bool, tag: String
    var states: [PaneStatus], painted: [Double?], barcode: [Double?], oracle: [Double?], ahead: [Double]
}

final class PlaybackModel: ObservableObject {
    let footage: Footage
    let host: String
    let clock = MasterClock()
    let channels = ["ch1", "ch2", "ch3", "ch4"]
    var panes: [Pane] = []
    let displays = (0..<4).map { _ in PaneDisplay() }
    @Published var hud = ["", "", "", ""]
    @Published var status = ""
    @Published var playing = false
    @Published var speedLabel = "1"
    var seekTarget: Double?
    var rows: [TickRow] = []
    var tag = ""
    var tickCount = 0
    private var barcode: [Double?] = [nil, nil, nil, nil]
    private var barcodeBad = 0
    private(set) var barcodeChecks = 0
    private var timer: DispatchSourceTimer?
    private var reopenAt = [Double](repeating: 0, count: 4)
    private let t0wall = ProcessInfo.processInfo.systemUptime
    var csv: FileHandle?
    var tickHz = 60.0
    var interval: [Double] { channels.map { 1 / footage.chans[$0]!.fps } }

    init(footage: Footage, host: String, decoder: DecoderMode, webByteCap: Bool = false) {
        self.footage = footage; self.host = host
        panes = channels.map { Pane(channel: $0, host: host, clock: clock, decoderMode: decoder) }
        for (i, p) in panes.enumerated() {
            p.webByteCap = webByteCap
            p.maxSpeed = { [weak self] in maxSpeedFor(self?.panes.count ?? 4) }
            p.onSegment = { [weak self] pane, seg in self?.onSegment(pane, seg) }
            p.onPresent = { [weak self] pane, pb, t in
                guard let self else { return }
                self.displays[i].show(pb)
                if let b = readBarcode(pb) {
                    self.barcodeChecks += 1
                    self.barcode[i] = b.label
                    if abs(b.label - t) > 0.0006 || b.channel != i + 1 { self.barcodeBad += 1 }
                } else { self.barcode[i] = nil }
            }
        }
    }

    var wall: Double { ProcessInfo.processInfo.systemUptime - t0wall }
    var barcodeMismatches: Int { barcodeBad }

    // MARK: tick
    func startTicking() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 1.0 / tickHz, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stopTicking() { timer?.cancel(); timer = nil }

    func tick() {
        var T = clock.time()
        let st = panes.map { $0.status(T) }
        if playing {
            if let j = gapJump(st.map { ($0.state, $0.next) }, T) { clock.seek(j); T = j }
            clock.setWaiting(shouldWait(st.map { ($0.state, $0.ahead) }, waiting: clock.waiting))
        } else { clock.setWaiting(false) }
        T = clock.time()
        if playing {
            // A pane whose session ended (end of footage, a dropped socket) reopens at T as T nears the end of
            // what it has; at most every 5 s a pane.
            let now = ProcessInfo.processInfo.systemUptime
            for (i, p) in panes.enumerated() where p.ended && p.state != .error && st[i].newest != nil && (st[i].newest! - T) / clock.speed < 2 && now - reopenAt[i] > 5 {
                reopenAt[i] = now
                connect([p], T)
            }
        }
        for p in panes { p.render(T) }
        tickCount += 1
        let row = TickRow(tick: tickCount, wall: wall, T: T, playing: playing, waiting: clock.waiting, running: clock.running, tag: tag,
                          states: st.map { $0.state }, painted: panes.map { $0.painted }, barcode: barcode,
                          oracle: channels.map { footage.oracle($0, T) }, ahead: st.map { $0.ahead })
        rows.append(row)
        if let csv {
            func f(_ v: Double?) -> String { v.map { String(format: "%.4f", $0) } ?? "" }
            let line = ([String(row.tick), String(format: "%.4f", row.wall), String(format: "%.4f", row.T), row.playing ? "1" : "0", row.waiting ? "1" : "0", row.running ? "1" : "0", row.tag]
                + (0..<4).flatMap { [row.states[$0].rawValue, f(row.painted[$0]), f(row.barcode[$0]), f(row.oracle[$0])] }).joined(separator: ",") + "\n"
            csv.write(line.data(using: .utf8)!)
        }
        if tickCount % 6 == 0 { updateHUD(T, st.map { $0.state }) }
    }

    private func updateHUD(_ T: Double, _ st: [PaneStatus]) {
        for (i, p) in panes.enumerated() {
            let lag = p.painted.map { String(format: "%+.0f ms", ($0 - T) * 1000) } ?? "-"
            hud[i] = "\(channels[i]) \(st[i].rawValue)  t=\(p.painted.map { String(format: "%.3f", $0 - LABEL_EPOCH) } ?? "-")  \(lag)  hw=\(p.usingHardware.map { $0 ? "Y" : "N" } ?? "N")"
        }
        status = String(format: "T=%.3f  %@  %@x", T - LABEL_EPOCH, clock.waiting ? "WAIT" : (playing ? "play" : "paused"), speedLabel)
        playing = self.playing
    }

    // MARK: controls (web/js/playback.js)
    func isoString(_ epoch: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: epoch))
    }

    func connect(_ ps: [Pane], _ epoch: Double) {
        let iso = isoString(epoch)
        for p in ps { p.connect(iso: iso) }
    }

    func play() {
        playing = true
        clock.play()
        let T = clock.time()
        connect(panes.filter { !$0.connected || ($0.ended && !$0.covers(T + 1)) }, T)
    }

    func pause() { playing = false; clock.pause() }
    func togglePlay() { playing ? pause() : play() }

    /// Go to `epoch`: every pane moves to the same instant. Within what's buffered that is just the clock moving;
    /// otherwise each pane gets a fresh recorder session there and the clock waits until every pane can show it.
    func seekTo(_ epoch: Double, forcePlay: Bool = false) {
        playing = playing || forcePlay
        if playing { clock.play() } else { clock.pause() }
        clock.seek(epoch)
        seekTarget = epoch
        connect(panes.filter { !($0.hasSocket && $0.covers(epoch) && $0.covers(epoch + 1)) }, epoch)
    }

    func setSpeed(_ s: String) {
        speedLabel = s
        clock.setSpeed(Double(s) ?? 1)
    }

    /// Frame step: the master time moves to the next/previous frame of the focused pane (the first), and every pane
    /// shows its frame for that instant.
    func stepFrame(_ dir: Int) async {
        pause()
        guard let focus = panes.first else { return }
        let T = clock.time()
        let from = focus.painted ?? T
        var t = focus.stepTime(from, dir)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while t == nil && dir > 0 && focus.hasSocket && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(40))
            if clock.time() != T { return }
            t = focus.stepTime(from, dir)
        }
        if let t { clock.seek(t) }
        else if dir < 0 { seekTo(from - 1.0 / 15) }
    }

    private func onSegment(_ pane: Pane, _ seg: SegmentInfo) {
        let T = clock.time()
        if let target = seekTarget, seg.displayFrom < target - 1, seg.displayFrom < T {
            clock.seek(seg.displayFrom)
            seekTarget = seg.displayFrom
        }
    }

    func shutdown() {
        stopTicking()
        for p in panes { p.shutdown() }
    }

    func captions() -> [String] {
        panes.enumerated().map { i, p in String(format: "%@ shown=%.3f", channels[i], (p.painted ?? .nan) - LABEL_EPOCH) }
    }
}
