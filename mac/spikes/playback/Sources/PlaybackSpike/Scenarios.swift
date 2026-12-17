// The measured runs, driven from the command line (no clicking): 1x and 4x playback, and a "chaos" run of random
// seeks, pauses, frame steps and speed changes. Each ends with a summary judged against the footage index.
import AppKit
import Foundation
import PlaybackCore

struct SplitMix { var s: UInt64
    mutating func next() -> Double { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; z ^= z >> 31; return Double(z >> 11) / Double(1 << 53) }
}

struct Options {
    var scenario = "none", footage = "", server = "127.0.0.1:8097", decoder = DecoderMode.auto
    var duration = 60.0, seed: UInt64 = 7, start = 80.0, speed = "1"
    var csv: String?, out: String?, snapshot: String?, screenshot: String?, snapshotAt = 15.0
    var gui = false, webByteCap = false
}

@MainActor
final class ScenarioRunner {
    let m: PlaybackModel
    let o: Options
    var report = ""
    var allOK = true
    init(model: PlaybackModel, options: Options) { m = model; o = options }

    func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

    private var lastRow: TickRow? { m.rows.last }
    private func locked(requireRunning: Bool) -> Bool {
        guard let r = lastRow, r.states.allSatisfy({ $0 == .ok }), r.painted.allSatisfy({ $0 != nil }) else { return false }
        return requireRunning ? r.running : true
    }

    /// Wait until every pane shows the frame for T (and the clock is running when playing). Returns seconds waited, nil on timeout.
    func waitLocked(timeout: Double = 40) async -> Double? {
        let t0 = m.wall
        await sleep(0.1)
        while m.wall - t0 < timeout {
            if locked(requireRunning: m.playing), m.rows.suffix(3).allSatisfy({ $0.states.allSatisfy { $0 == .ok } }) { return m.wall - t0 }
            await sleep(0.02)
        }
        return nil
    }

    func note(_ s: String) { print(s); report += s + "\n" }

    func landing(_ label: String) -> Bool {
        let T = m.clock.time()
        guard let r = lastRow else { return false }
        let bad = (0..<4).filter { c in r.oracle[c] == nil || r.painted[c] == nil || abs(r.oracle[c]! - r.painted[c]!) > 1e-4 }
        note(String(format: "  %@: T=%.3f landed %@ (oracle mismatches: %d)", label, T - LABEL_EPOCH, bad.isEmpty ? "on the requested frame in all 4 panes" : "WRONG", bad.count))
        return bad.isEmpty
    }

    func run() async {
        let sampler = ResourceSampler()
        let (lo, hi) = m.footage.common
        note(String(format: "common footage window: T0+%.1f .. T0+%.1f s", lo - LABEL_EPOCH, hi - LABEL_EPOCH))
        m.setSpeed(o.speed)
        let startEpoch = LABEL_EPOCH + o.start
        var lockTimes: [Double] = []
        switch o.scenario {
        case "play":
            m.seekTo(startEpoch, forcePlay: true)
            guard let lt = await waitLocked() else { note("never locked"); allOK = false; break }
            lockTimes.append(lt)
            note(String(format: "first lock %.2f s after seek (pre-roll decode through keyframes up to 50 s early)", lt))
            m.tag = "play\(o.speed)x"
            sampler.start()
            if let snap = o.snapshot {
                await sleep(min(o.snapshotAt, o.duration))
                compositeSnapshot(displays: m.displays, captions: m.captions(), to: snap)
                if let shot = o.screenshot { screenshot(shot) }
                await sleep(max(0, o.duration - o.snapshotAt))
            } else { await sleep(o.duration) }
            note("resources: " + sampler.stop())
            m.tag = ""
        case "chaos":
            var rng = SplitMix(s: o.seed)
            func randomT() -> Double { lo + 30 + rng.next() * (hi - lo - 60) }
            m.seekTo(LABEL_EPOCH + 40, forcePlay: true)
            guard await waitLocked() != nil else { note("never locked"); allOK = false; break }
            m.tag = "chaos"
            sampler.start()
            var landings = 0, landingsOK = 0, pauses = 0, seeks = 0
            let speeds = ["1", "2", "4", "0.5", "1"]
            for i in 0..<10 {
                if i % 2 == 1 {
                    // pause, then seek while paused: every pane must land on the exact requested frame
                    m.pause(); pauses += 1
                    let t = randomT(); seeks += 1
                    m.seekTo(t)
                    let w = await waitLocked(timeout: 40)
                    note(String(format: "seek %d (paused) to T0+%.3f: locked after %@ s", i, t - LABEL_EPOCH, w.map { String(format: "%.2f", $0) } ?? "TIMEOUT"))
                    if let w { lockTimes.append(w) }
                    landings += 1; if landing("paused seek landing") { landingsOK += 1 }
                    await sleep(1.0)
                    let frozen = m.rows.suffix(30)
                    let still = Set(frozen.map { $0.T }).count == 1 && frozen.allSatisfy { $0.painted == frozen.first!.painted }
                    note("  paused 1 s: picture and T frozen: \(still)")
                    if !still { allOK = false }
                    await m.stepFrame(1); await m.stepFrame(1); await m.stepFrame(-1)
                    await sleep(0.4)
                    landings += 1; if landing("step +2 -1 landing") { landingsOK += 1 }
                    m.play()
                    if let w = await waitLocked(timeout: 30) { lockTimes.append(w) }
                } else {
                    let t = randomT(); seeks += 1
                    m.setSpeed(speeds[(i / 2) % speeds.count])
                    m.seekTo(t)
                    let w = await waitLocked(timeout: 40)
                    note(String(format: "seek %d (playing %@x) to T0+%.3f: locked after %@ s", i, m.speedLabel, t - LABEL_EPOCH, w.map { String(format: "%.2f", $0) } ?? "TIMEOUT"))
                    if let w { lockTimes.append(w) }
                    await sleep(3.5)
                    if i % 4 == 0 {
                        m.pause(); pauses += 1
                        await sleep(0.8)
                        let T1 = m.clock.time()
                        await sleep(0.4)
                        let held = m.clock.time() == T1
                        note("  mid-play pause held T: \(held)")
                        if !held { allOK = false }
                        m.play(); _ = await waitLocked(timeout: 20)
                        await sleep(1.5)
                    }
                }
            }
            note("seeks: \(seeks), pauses: \(pauses), landings on the requested frame: \(landingsOK)/\(landings)")
            if landingsOK != landings { allOK = false }
            note("resources: " + sampler.stop())
            m.tag = ""
        default:
            await sleep(o.duration)
        }
        if !lockTimes.isEmpty {
            let s = lockTimes.sorted()
            note(String(format: "time to lock after a seek/connect: n=%d median %.2f s max %.2f s", s.count, s[s.count / 2], s.last!))
        }
        if o.scenario != "none" {
            let s = summarize("\(o.scenario) \(o.speed)x decoder=\(o.decoder.rawValue)", rows: m.rows, intervals: m.interval, maxGaps: m.channels.map { m.footage.maxGap($0) }, expectedSpeed: o.scenario == "play" ? Double(o.speed) : nil, hz: m.tickHz, gapAfter: { [m] c, l in m.footage.gapAfter(m.channels[c], l) })
            note(s.text)
            allOK = allOK && s.ok
        }
        note("decoders: " + m.panes.map { "\($0.channel): \($0.lastDecoderInfo)" }.joined(separator: " | "))
        note("per pane: presented \(m.panes.map { String($0.framesPresented) }.joined(separator: "/")), received \(m.panes.map { String($0.framesReceived) }.joined(separator: "/")), decode errors \(m.panes.map { String($0.decodeErrors) }.joined(separator: "/")), feed holds \(m.panes.map { String($0.feedHolds) }.joined(separator: "/")), refused speeds \(m.panes.map { String($0.feedRefused) }.joined(separator: "/")); barcode checks \(m.barcodeChecks), bad \(m.barcodeMismatches)")
        if let out = o.out { try? report.write(toFile: out, atomically: true, encoding: .utf8) }
        m.shutdown()
        try? m.csv?.close()
        exit(allOK ? 0 : 1)
    }

    func screenshot(_ path: String) {
        guard let w = NSApp.windows.first(where: { $0.isVisible }) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(w.windowNumber), path]
        try? p.run(); p.waitUntilExit()
        note("screencapture -l \(w.windowNumber) exit \(p.terminationStatus)")
    }
}
