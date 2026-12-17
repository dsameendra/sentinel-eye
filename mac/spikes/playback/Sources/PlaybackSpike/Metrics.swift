// Judging a run: from the per-tick rows (what every pane showed at each master time) and the footage index (what
// each pane *should* have shown), plus process CPU / memory sampling for the HW-vs-SW comparison.
import Darwin
import Foundation
import PlaybackCore

struct Summary {
    var text: String
    var ok: Bool
}

func summarize(_ name: String, rows allRows: [TickRow], intervals: [Double], maxGaps: [Double], expectedSpeed: Double?, hz: Double, gapAfter: (Int, Double) -> Double?) -> Summary {
    let rows = allRows.filter { !$0.tag.isEmpty }
    guard let first = rows.first, let last = rows.last else { return Summary(text: "\(name): no measured rows", ok: false) }
    let allOK = rows.filter { $0.states.allSatisfy { $0 == .ok } && $0.painted.allSatisfy { $0 != nil } }
    var maxLag = [Double](repeating: 0, count: 4), minLag = [Double](repeating: 9, count: 4)
    var maxSpread = 0.0, oracleBad = 0, barBad = 0, barN = 0, lagOver = 0, lockedRunning = 0
    var worstRatio = 0.0, worstGapRatio = 0.0
    for r in allOK {
        let p = r.painted.map { $0! }
        for c in 0..<4 {
            let lag = r.T - p[c]
            maxLag[c] = max(maxLag[c], lag); minLag[c] = min(minLag[c], lag)
            worstRatio = max(worstRatio, lag / intervals[c])
            if let g = gapAfter(c, p[c]) { worstGapRatio = max(worstGapRatio, lag / g) }
            if lag > intervals[c] + 0.020 { lagOver += 1 }
            if let o = r.oracle[c], abs(o - p[c]) > 1e-4 { oracleBad += 1 }
            if let b = r.barcode[c] { barN += 1; if abs(b - p[c]) > 0.0006 { barBad += 1 } }
        }
        maxSpread = max(maxSpread, p.max()! - p.min()!)
        if r.running { lockedRunning += 1 }
    }
    let running = rows.filter { $0.running }
    let runningNotOK = running.filter { r in r.states.contains { $0 != .ok && $0 != .off } }.count
    let waitRows = rows.filter { $0.waiting }.count
    let offRows = rows.filter { $0.states.contains(.off) }.count
    let pausedRows = rows.filter { !$0.playing }.count
    let dt = last.wall - first.wall
    let effective = dt > 0 && running.count > 1 ? (running.last!.T - running.first!.T) / max(1e-9, Double(running.count) / hz) : 0
    // media seconds advanced by the clock while measured / wall seconds measured (waiting included)
    let span = rows.filter { $0.playing }
    let eff2 = span.count > 1 ? (span.last!.T - span.first!.T) / (span.last!.wall - span.first!.wall) : 0
    _ = effective
    let maxI = intervals.max()!
    let ms = { (v: Double) in String(format: "%.1f", v * 1000) }
    var t = "== \(name) ==\n"
    t += "ticks measured: \(rows.count) over \(String(format: "%.1f", dt)) s (all-4-ok ticks: \(allOK.count), clock running: \(running.count), waiting: \(waitRows), paused: \(pausedRows))\n"
    t += "ticks with a pane off (error/closed; must be 0): \(offRows)\n"
    t += "clock running while a pane was not ok (strict sync, must be 0): \(runningNotOK)\n"
    t += "frame choice vs file-index oracle on all-ok ticks (must be 0 mismatches): \(oracleBad) of \(allOK.count * 4) pane-ticks\n"
    t += "burnt-in barcode vs delivered label on all-ok ticks: \(barBad) mismatches of \(barN)\n"
    t += "max lag of a pane behind T per channel (ms; own interval ms): " + (0..<4).map { "ch\($0 + 1) \(ms(maxLag[$0])) (\(ms(intervals[$0])))" }.joined(separator: ", ") + "\n"
    t += "min lag per channel (ms; negative = ahead of T by label rounding): " + (0..<4).map { "ch\($0 + 1) \(ms(minLag[$0]))" }.joined(separator: ", ") + "\n"
    t += "worst lag / own frame interval: \(String(format: "%.3f", worstRatio)); pane-ticks lagging more than interval + 20 ms jitter: \(lagOver)\n"
    t += "worst lag / the actual spacing to that frame's successor (must be < 1): \(String(format: "%.3f", worstGapRatio))\n"
    t += "max spread across the 4 shown frames: \(ms(maxSpread)) ms (largest frame interval \(ms(maxI)) ms) = \(String(format: "%.2f", maxSpread / maxI)) intervals\n"
    t += "effective speed (media s / wall s while playing, waits included): \(String(format: "%.2f", eff2))x\n"
    // The literal "within one frame interval" test, two ways. Against the real spacing of the labels (nominal 1/fps
    // plus the footage's jitter): every pane's lag is below its successor's gap (worstGapRatio < 1) and the spread of
    // the four shown frames is no more than the largest real gap. For jitter-free footage the real gap IS 1/fps, so the
    // same test is the nominal one: lag < 1/fps and spread <= the largest 1/fps (+1 us for float noise).
    let jitterFree = (0..<4).allSatisfy { abs(maxGaps[$0] - intervals[$0]) < 1e-6 }
    let maxRealGap = maxGaps.max()!
    let spreadOK = maxSpread <= maxRealGap + 1e-6
    t += "spread vs the largest real label gap (\(ms(maxRealGap)) ms)\(jitterFree ? " = nominal 1/fps, footage is jitter-free" : ""): \(spreadOK ? "within" : "EXCEEDS")\n"
    let nominalOK = !jitterFree || (worstRatio < 1.0 && maxSpread <= maxI + 1e-6)
    if jitterFree { t += "jitter-free control: nominal lag ratio \(String(format: "%.3f", worstRatio)) (< 1) and spread \(ms(maxSpread)) <= \(ms(maxI)) ms: \(nominalOK ? "yes" : "NO")\n" }
    let speedOK = expectedSpeed.map { eff2 >= 0.9 * $0 } ?? true
    if let e = expectedSpeed { t += "effective speed >= 90% of the requested \(e)x: \(speedOK ? "yes" : "NO (playback was held back)")\n" }
    let ok = runningNotOK == 0 && offRows == 0 && oracleBad == 0 && barBad == 0 && lagOver == 0 && worstGapRatio < 1 && spreadOK && nominalOK && speedOK && !allOK.isEmpty
    t += "RESULT \(name): \(ok ? "PASS" : "FAIL")\n"
    return Summary(text: t, ok: ok)
}

final class ResourceSampler {
    private var cpu0 = 0.0, xpc0 = 0.0, wall0 = 0.0, sys0 = (0.0, 0.0)
    private var rss: [Double] = []
    private var timer: DispatchSourceTimer?

    static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }
    static func rssMB() -> Double {
        var info = mach_task_basic_info(); var n = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n) } }
        return Double(info.resident_size) / 1_048_576
    }
    /// CPU seconds used so far by every VTDecoderXPCService process (VideoToolbox decodes out of process: that is
    /// where software decoding, and some hardware decode setup, is charged, not to this app).
    static func xpcCPUSeconds() -> Double {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let n = proc_listallpids(nil, 0)
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var total = 0.0
        for pid in pids.prefix(Int(got)) where pid > 0 {
            var name = [CChar](repeating: 0, count: 256)
            proc_name(pid, &name, 255)
            guard String(cString: name).hasPrefix("VTDecoderXPCServ") else { continue }
            var ri = rusage_info_v2()
            let r = withUnsafeMutablePointer(to: &ri) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) } }
            if r == 0 { total += Double(ri.ri_user_time &+ ri.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e9 }
        }
        return total
    }
    /// (busy ticks, total ticks) across all cores, whole machine.
    static func systemTicks() -> (Double, Double) {
        var cnt = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info()
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &cnt) } }
        if r != KERN_SUCCESS { return (0, 1) }
        let t = info.cpu_ticks
        let busy = Double(t.0) + Double(t.1) + Double(t.3), total = busy + Double(t.2)
        return (busy, total)
    }

    func start() {
        cpu0 = Self.cpuSeconds(); xpc0 = Self.xpcCPUSeconds(); wall0 = ProcessInfo.processInfo.systemUptime; sys0 = Self.systemTicks(); rss = []
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.rss.append(Self.rssMB()) }
        t.resume(); timer = t
    }

    func stop() -> String {
        timer?.cancel()
        let wall = ProcessInfo.processInfo.systemUptime - wall0
        let cpu = Self.cpuSeconds() - cpu0
        let xpc = Self.xpcCPUSeconds() - xpc0
        let s1 = Self.systemTicks()
        let sysBusy = (s1.0 - sys0.0) / max(1, s1.1 - sys0.1)
        return String(format: "app CPU %.0f%% of one core (%.1f cpu-s / %.1f s), VTDecoderXPCService CPU %.0f%% of one core (%.1f cpu-s), app+decoder %.0f%%, RSS avg %.0f MB max %.0f MB, machine-wide busy %.1f%% of %d cores",
                      100 * cpu / wall, cpu, wall, 100 * xpc / wall, xpc, 100 * (cpu + xpc) / wall, rss.isEmpty ? 0 : rss.reduce(0, +) / Double(rss.count), rss.max() ?? 0, 100 * sysBusy, ProcessInfo.processInfo.activeProcessorCount)
    }
}
