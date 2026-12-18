/// SwiftUI window with an NxN grid of live tiles; CLI flags drive a timed, self-reporting measurement run.
///   LiveProxy --url ws://127.0.0.1:18981/ws --src t1_sub --tiles 16 --mode vt-hw --seconds 60 --out run.json
import SwiftUI
import AppKit
import CoreImage

struct Config {
    var url = "ws://127.0.0.1:8007/ws"
    var src = "t1_sub"
    var tiles = 16
    var mode = DecodeMode.vtHW
    var seconds = 60.0
    var warmup = 5.0
    var out = ""
    var snapshot = ""
    var appHeader = ""        // value of X-Sentinel-App, when the backend runs in app mode
    var arrivalsTile = -1     // record fragment arrival times for this tile (A/B comparison)
    static func parse() -> Config {
        var c = Config(); let a = CommandLine.arguments; var i = 1
        while i < a.count {
            let v = i + 1 < a.count ? a[i + 1] : ""
            switch a[i] {
            case "--url": c.url = v; i += 1
            case "--src": c.src = v; i += 1
            case "--tiles": c.tiles = Int(v) ?? 16; i += 1
            case "--mode": c.mode = DecodeMode(rawValue: v) ?? .vtHW; i += 1
            case "--seconds": c.seconds = Double(v) ?? 60; i += 1
            case "--out": c.out = v; i += 1
            case "--snapshot": c.snapshot = v; i += 1
            case "--app-header": c.appHeader = v; i += 1
            case "--arrivals-tile": c.arrivalsTile = Int(v) ?? -1; i += 1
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
    var baseline: [(rx: Int, shown: Int, dropped: Int, errs: Int, dec: Int, bytes: Int)] = []
    var events: [String] = []
    let evLock = NSLock()
    var startOfMeasure = Date()

    init() {
        let cfg = self.cfg
        for i in 0..<cfg.tiles {
            var req = URLRequest(url: URL(string: "\(cfg.url)?src=\(cfg.src)")!)
            if !cfg.appHeader.isEmpty { req.setValue(cfg.appHeader, forHTTPHeaderField: "X-Sentinel-App") }
            let t = Tile(id: i, request: req, mode: cfg.mode)
            t.recordArrivals = (i == cfg.arrivalsTile)
            t.onEvent = { [weak self] e in guard let self else { return }; self.evLock.lock(); self.events.append(e); print("EVENT", e); fflush(stdout); self.evLock.unlock() }
            tiles.append(t)
        }
    }

    func run() {
        // stagger connects slightly so the backend is not hit by 16 handshakes in the same millisecond
        for (i, t) in tiles.enumerated() { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.03) { t.start() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup) { self.beginMeasure() }
        if !cfg.snapshot.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup + 8) { self.snapshot() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + cfg.warmup + cfg.seconds) { self.finish() }
        if let w = NSApp.windows.first(where: { $0.isVisible }) { w.level = .floating; w.orderFrontRegardless(); w.makeKeyAndOrderFront(nil) }
        print("PID \(getpid())"); fflush(stdout)
    }

    func beginMeasure() {
        startOfMeasure = Date()
        baseline = tiles.map { t in t.stats.lock.lock(); defer { t.stats.lock.unlock() }
            let r = (t.stats.rxFrames, t.stats.displayed, t.stats.dropped, t.stats.decodeErrors, t.stats.decoded, t.stats.wsBytes)
            t.stats.pipelineMs.removeAll(); t.stats.gapMs.removeAll(); return r }
        print("MEASURE_START epoch=\(Date().timeIntervalSince1970)"); fflush(stdout)
    }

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
        var arrivals: [[Double]] = []
        for (i, t) in tiles.enumerated() {
            t.stats.lock.lock()
            let b = baseline[i]
            rows.append(["tile": i, "codec": t.stats.codec, "dim": t.stats.dim, "decoder": t.stats.usingHW,
                         "fps": Double(t.stats.displayed - b.shown) / dur, "rx_fps": Double(t.stats.rxFrames - b.rx) / dur,
                         "decoded": t.stats.decoded - b.dec, "displayed": t.stats.displayed - b.shown,
                         "dropped": t.stats.dropped - b.dropped, "decode_errors": t.stats.decodeErrors - b.errs,
                         "reconnects": t.stats.reconnects, "mbit_s": Double(t.stats.wsBytes - b.bytes) * 8 / dur / 1e6,
                         "ttff_ms": t.stats.ttffMs.first ?? 0,
                         "pipe_ms_p50": pct(t.stats.pipelineMs, 0.5), "pipe_ms_p95": pct(t.stats.pipelineMs, 0.95), "pipe_ms_max": t.stats.pipelineMs.max() ?? 0,
                         "gap_ms_p50": pct(t.stats.gapMs, 0.5), "gap_ms_p95": pct(t.stats.gapMs, 0.95), "gap_ms_max": t.stats.gapMs.max() ?? 0])
            if i == cfg.arrivalsTile { arrivals = t.stats.arrivals.map { [Double($0.size), $0.t] } }
            t.stats.lock.unlock()
        }
        let result: [String: Any] = ["mode": cfg.mode.rawValue, "tiles": cfg.tiles, "url": cfg.url, "src": cfg.src, "seconds": dur,
                                     "per_tile": rows, "events": events, "arrivals": arrivals]
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]), !cfg.out.isEmpty { try? d.write(to: URL(fileURLWithPath: cfg.out)) }
        let fps = rows.map { $0["fps"] as! Double }
        print(String(format: "SUMMARY mode=%@ tiles=%d fps min=%.1f avg=%.1f max=%.1f dropped=%d errors=%d reconnects=%d", cfg.mode.rawValue, cfg.tiles, fps.min() ?? 0, fps.reduce(0, +) / Double(max(fps.count, 1)), fps.max() ?? 0,
                     rows.reduce(0) { $0 + ($1["dropped"] as! Int) }, rows.reduce(0) { $0 + ($1["decode_errors"] as! Int) }, rows.reduce(0) { $0 + ($1["reconnects"] as! Int) }))
        fflush(stdout)
        exit(0)
    }
}

struct TileView: NSViewRepresentable {
    let tile: Tile
    func makeNSView(context: Context) -> NSView { let v = NSView(); v.layer = tile.layer; v.wantsLayer = true; return v }
    func updateNSView(_ v: NSView, context: Context) {}
}

struct GridView: View {
    @ObservedObject var model: Model
    var body: some View {
        let n = Int(Double(model.cfg.tiles).squareRoot().rounded(.up))
        VStack(spacing: 2) {
            ForEach(0..<n, id: \.self) { r in
                HStack(spacing: 2) {
                    ForEach(0..<n, id: \.self) { c in
                        let i = r * n + c
                        if i < model.tiles.count { TileView(tile: model.tiles[i]) } else { Color.black }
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
struct LiveProxyApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var model = Model()
    var body: some Scene {
        WindowGroup {
            GridView(model: model)
                .frame(minWidth: 1280, minHeight: 720)
                .onAppear { let m = model; DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { m.run() } }
        }.defaultSize(width: 1280, height: 720)
    }
}
