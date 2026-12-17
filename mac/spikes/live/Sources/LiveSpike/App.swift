/// SwiftUI window with an NxN grid of live tiles; CLI flags drive a timed, self-reporting measurement run.
///   LiveSpike --url rtsp://127.0.0.1:8664/t1_sub --tiles 16 --mode vt-hw --seconds 60 --out run.json
import SwiftUI
import AppKit
import CoreImage

struct Config {
    var url = "rtsp://127.0.0.1:8664/t1_sub"
    var tiles = 16
    var mode = DecodeMode.vtHW
    var seconds = 60.0
    var warmup = 5.0
    var out = ""
    var snapshot = ""
    var autoExit = true
    static func parse() -> Config {
        var c = Config(); let a = CommandLine.arguments; var i = 1
        while i < a.count {
            let v = i + 1 < a.count ? a[i + 1] : ""
            switch a[i] {
            case "--url": c.url = v; i += 1
            case "--tiles": c.tiles = Int(v) ?? 16; i += 1
            case "--mode": c.mode = DecodeMode(rawValue: v) ?? .vtHW; i += 1
            case "--seconds": c.seconds = Double(v) ?? 60; i += 1
            case "--out": c.out = v; i += 1
            case "--snapshot": c.snapshot = v; i += 1
            case "--no-exit": c.autoExit = false
            default: break
            }
            i += 1
        }
        return c
    }
}

final class Model: ObservableObject, @unchecked Sendable {
    let cfg = Config.parse()
    var tiles: [Tile] = []
    var baseline: [(rx: Int, shown: Int, dropped: Int, errs: Int, dec: Int)] = []
    var events: [String] = []
    let evLock = NSLock()
    var t0 = Date()
    var startOfMeasure = Date()

    init() {
        for i in 0..<cfg.tiles {
            let t = Tile(id: i, url: URL(string: cfg.url)!, mode: cfg.mode)
            t.onEvent = { [weak self] e in self?.evLock.lock(); self?.events.append(e); print("EVENT", e); fflush(stdout); self?.evLock.unlock() }
            tiles.append(t)
        }
    }

    func run() {
        t0 = Date()
        // stagger connects slightly so go2rtc is not hit by 16 SETUPs in the same millisecond
        for (i, t) in tiles.enumerated() { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.03) { t.start() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup) { self.beginMeasure() }
        if !cfg.snapshot.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup + 8) { self.snapshot() } }
        if cfg.autoExit { DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup + cfg.seconds) { self.finish() } }
        if let w = NSApp.windows.first(where: { $0.isVisible }) { w.level = .floating; w.orderFrontRegardless(); w.makeKeyAndOrderFront(nil); let h = NSScreen.screens[0].frame.height; let f = w.frame; print("WINDOW_ID \(w.windowNumber)"); print("WINDOW_RECT \(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),\(Int(f.height))"); fflush(stdout) }
    }

    func beginMeasure() {
        startOfMeasure = Date()
        baseline = tiles.map { t in t.stats.lock.lock(); defer { t.stats.lock.unlock() }
            let r = (t.stats.rxAU, t.stats.displayed, t.stats.dropped, t.stats.decodeErrors, t.stats.decoded)
            t.stats.pipelineMs.removeAll(); t.stats.arrivalOffsets.removeAll(); return r }
        print("MEASURE_START epoch=\(Date().timeIntervalSince1970)"); fflush(stdout)
    }

    /// Composite of the latest decoded frame of every tile (VT modes). Window capture is not available to this
    /// process under the agent sandbox, so this proves decode output rather than on-screen pixels.
    func snapshot() {
        let n = Int(Double(tiles.count).squareRoot().rounded(.up)); let tw = 480, th = 270
        var canvas = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: n * tw, height: n * th))
        for (i, t) in tiles.enumerated() {
            t.stats.lock.lock(); let px = t.lastImage; t.stats.lock.unlock()
            guard let px else { continue }
            var img = CIImage(cvPixelBuffer: px)
            let sc = min(CGFloat(tw) / img.extent.width, CGFloat(th) / img.extent.height)
            img = img.transformed(by: CGAffineTransform(scaleX: sc, y: sc))
            img = img.transformed(by: CGAffineTransform(translationX: CGFloat(i % n * tw) + (CGFloat(tw) - img.extent.width) / 2, y: CGFloat((n - 1 - i / n) * th)))
            canvas = img.composited(over: canvas)
        }
        let ctx = CIContext()
        if let d = ctx.pngRepresentation(of: canvas, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) { try? d.write(to: URL(fileURLWithPath: cfg.snapshot)); print("SNAPSHOT \(cfg.snapshot)") } else { print("SNAPSHOT failed") }
    }

    func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? 0 : a.sorted()[min(a.count - 1, Int(Double(a.count) * p))] }

    func finish() {
        let dur = Date().timeIntervalSince(startOfMeasure)
        var rows: [[String: Any]] = []
        for (i, t) in tiles.enumerated() {
            t.stats.lock.lock()
            let b = baseline[i]
            let off = t.stats.arrivalOffsets; let mn = off.min() ?? 0
            let jit = off.map { ($0 - mn) * 1000 }
            rows.append(["tile": i, "codec": t.stats.codec, "dim": t.stats.dim, "decoder": t.stats.usingHW,
                         "fps": Double(t.stats.displayed - b.shown) / dur, "rx_fps": Double(t.stats.rxAU - b.rx) / dur,
                         "decoded": t.stats.decoded - b.dec, "displayed": t.stats.displayed - b.shown,
                         "dropped": t.stats.dropped - b.dropped, "decode_errors": t.stats.decodeErrors - b.errs,
                         "lost_rtp": t.stats.lost, "reconnects": t.stats.reconnects,
                         "pipe_ms_p50": pct(t.stats.pipelineMs, 0.5), "pipe_ms_p95": pct(t.stats.pipelineMs, 0.95), "pipe_ms_max": t.stats.pipelineMs.max() ?? 0,
                         "arrival_jitter_ms_p50": pct(jit, 0.5), "arrival_jitter_ms_p95": pct(jit, 0.95), "arrival_jitter_ms_max": jit.max() ?? 0])
            t.stats.lock.unlock()
        }
        let result: [String: Any] = ["mode": cfg.mode.rawValue, "tiles": cfg.tiles, "url": cfg.url, "seconds": dur, "per_tile": rows, "events": events]
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]), !cfg.out.isEmpty { try? d.write(to: URL(fileURLWithPath: cfg.out)) }
        let fps = rows.map { $0["fps"] as! Double }
        print(String(format: "SUMMARY mode=%@ tiles=%d fps min=%.1f avg=%.1f max=%.1f dropped=%d errors=%d", cfg.mode.rawValue, cfg.tiles, fps.min() ?? 0, fps.reduce(0, +) / Double(max(fps.count, 1)), fps.max() ?? 0,
                     rows.reduce(0) { $0 + ($1["dropped"] as! Int) }, rows.reduce(0) { $0 + ($1["decode_errors"] as! Int) }))
        fflush(stdout)
        exit(0)
    }
}

struct TileView: NSViewRepresentable {
    let tile: Tile
    func makeNSView(context: Context) -> NSView {
        let v = NSView(); v.layer = tile.layer; v.wantsLayer = true; return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

struct GridView: View {
    @ObservedObject var model: Model
    var body: some View {
        let n = Int(Double(model.cfg.tiles).squareRoot().rounded(.up))
        GeometryReader { _ in
            VStack(spacing: 2) {
                ForEach(0..<n, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<n, id: \.self) { c in
                            let i = r * n + c
                            if i < model.tiles.count { TileView(tile: model.tiles[i]) } else { Color.black }
                        }
                    }
                }
            }
        }.background(Color.black)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
}

@main
struct LiveSpikeApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var model = Model()
    var body: some Scene {
        WindowGroup {
            GridView(model: model)
                .frame(minWidth: 1280, minHeight: 720)
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { model.run() } }
        }.defaultSize(width: 1280, height: 720)
    }
}
