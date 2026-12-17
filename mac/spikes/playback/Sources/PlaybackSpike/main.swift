// PlaybackSpike: frame-locked 4-camera playback from /api/playback/ws, VideoToolbox decode, master-clock display.
//   PlaybackSpike --footage DIR [--server 127.0.0.1:8097] [--decoder auto|hw|sw]
//                 [--scenario play|chaos|none] [--speed 1|4] [--duration 60] [--start 80] [--seed 7]
//                 [--csv FILE] [--out FILE] [--snapshot PNG --snapshot-at S [--screenshot PNG]] [--gui]
import AppKit
import PlaybackCore
import SwiftUI

var opts = Options()
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    func v() -> String { args.isEmpty ? "" : args.removeFirst() }
    switch a {
    case "--footage": opts.footage = v()
    case "--server": opts.server = v()
    case "--decoder": opts.decoder = DecoderMode(rawValue: v()) ?? .auto
    case "--scenario": opts.scenario = v()
    case "--speed": opts.speed = v()
    case "--duration": opts.duration = Double(v()) ?? 60
    case "--start": opts.start = Double(v()) ?? 80
    case "--seed": opts.seed = UInt64(v()) ?? 7
    case "--csv": opts.csv = v()
    case "--out": opts.out = v()
    case "--snapshot": opts.snapshot = v()
    case "--snapshot-at": opts.snapshotAt = Double(v()) ?? 15
    case "--screenshot": opts.screenshot = v()
    case "--gui": opts.gui = true
    case "--web-byte-cap": opts.webByteCap = true
    default: print("unknown argument \(a)"); exit(2)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var model: PlaybackModel!
    var runner: ScenarioRunner?

    func applicationDidFinishLaunching(_ n: Notification) {
        do { model = PlaybackModel(footage: try Footage(dir: opts.footage), host: opts.server, decoder: opts.decoder, webByteCap: opts.webByteCap) }
        catch { print("cannot load footage index: \(error)"); exit(2) }
        if let csv = opts.csv {
            FileManager.default.createFile(atPath: csv, contents: nil)
            model.csv = FileHandle(forWritingAtPath: csv)
            model.csv?.write("tick,wall,T,playing,waiting,running,tag,ch1_state,ch1_shown,ch1_barcode,ch1_oracle,ch2_state,ch2_shown,ch2_barcode,ch2_oracle,ch3_state,ch3_shown,ch3_barcode,ch3_oracle,ch4_state,ch4_shown,ch4_barcode,ch4_oracle\n".data(using: .utf8)!)
        }
        let w = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1100, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Sentinel Eye playback spike"
        w.contentView = NSHostingView(rootView: ContentView(model: model))
        w.makeKeyAndOrderFront(nil)
        window = w
        model.startTicking()
        if opts.gui && opts.scenario == "none" {
            model.setSpeed("1")
            model.seekTo(LABEL_EPOCH + opts.start, forcePlay: true)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            let r = ScenarioRunner(model: model, options: opts)
            runner = r
            Task { @MainActor in await r.run() }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(opts.gui ? .regular : .accessory)
app.run()
