import SwiftUI
import AppKit

@MainActor final class Model: ObservableObject {
    @Published var state = "stopped"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    nonisolated(unsafe) static var model: Model?
    nonisolated(unsafe) static var supervisor: ProcessSupervisor?   // set at launch, independent of any window
    var sigSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let cfg = Self.loadConfig() else { NSLog("no --config"); return }
        let sup = ProcessSupervisor(cfg)
        sup.onChange = { DispatchQueue.main.async { Self.model?.state = sup.state.rawValue } }
        Self.supervisor = sup
        sup.start()
        // Default SIGTERM/SIGINT/SIGHUP would kill the app without cleanup. Route them into the normal quit
        // path so applicationShouldTerminate runs (graceful). SIGKILL cannot be caught: the guardian covers it.
        for s in [SIGTERM, SIGINT, SIGHUP] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { sup.log("signal \(s) -> terminate")
                // NOT NSApp.terminate(nil) directly: with .terminateLater it spins a nested run loop inside this
                // main-queue block, so the later main-queue reply could never run (deadlock, observed). A run-loop
                // timer is not a main-queue block, so the reply is serviced.
                NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            }
            src.resume(); sigSources.append(src)
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in sup.willSleep() }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in sup.didWake() }
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let sup = Self.supervisor else { return .terminateNow }
        sup.log("applicationShouldTerminate: stopping children")
        sup.stop { DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater      // never block the main thread
    }

    static func loadConfig() -> SpikeConfig? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--config"), i + 1 < a.count,
              let d = FileManager.default.contents(atPath: a[i + 1]) else { return nil }
        return try? JSONDecoder().decode(SpikeConfig.self, from: d)
    }
}

@main struct LifecycleSpikeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var model = Model()
    init() {}
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Backend: \(model.state)").font(.title2)
                Button("Restart backend") { AppDelegate.supervisor?.restartNow() }
            }.frame(width: 300, height: 120).padding()
            .onAppear { AppDelegate.model = model }
        }
    }
}
