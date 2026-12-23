import AppKit
import Darwin
import Foundation
import SentinelCore

/// Starts the `AppModel` and stops its engine before the process ends, whether by Quit, `SIGTERM` or log-out.
/// The two log lines written here are what mac/build/test_lifecycle.sh looks for.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel(source: .resolve())
    private var sigtermSource: DispatchSourceSignal?
    private var mayDiscardChanges = false
    /// `NSApp.delegate` is SwiftUI's own object, so the running instance is kept here.
    private static weak var current: AppDelegate?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.current = self
        installSignalHandler()
        model.router.onConfirmQuitApp = { [weak self] in
            self?.mayDiscardChanges = true
            Self.quit()
        }
        model.start()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockMenu.make(context: model.context, showMainWindow: { [weak model] in
            DockMenu.showMainWindow(open: model?.openMainWindow)
        })
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        #if DEBUG
        if case .inert = model.source { return false }
        #endif
        return AppTerminationPolicy.applicationShouldTerminateAfterLastWindowClosed()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.log("applicationShouldTerminate")

        // Quit again while the engine is still stopping: wait for the stop that is running, don't leave it behind.
        if model.isShuttingDown { return .terminateLater }

        // Ask only when there is a window to show the question in.
        if !mayDiscardChanges, case .shell = model.screen, sender.windows.contains(where: \.isVisible),
           case .prompt = model.router.requestQuitApp()
        {
            return .terminateCancel
        }

        guard model.needsShutdown else { return .terminateNow }
        model.shutDown {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func installSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.log("SIGTERM -> terminate")
                guard !self.model.isShuttingDown else { return }
                self.mayDiscardChanges = true
                Self.terminateFromRunLoop()
            }
        }
        source.resume()
        sigtermSource = source
    }

    /// The only way this app may end itself. AppKit exits at once, without asking the delegate, when it is told to
    /// terminate again while a `.terminateLater` is pending, and that would leave the engine half stopped.
    static func quit() {
        guard current?.model.isShuttingDown != true else { return }
        NSApp.terminate(nil)
    }

    /// `terminate` waits in a nested run loop until the engine has stopped. Started from a main-queue block it would
    /// block that queue, which is also what delivers the "stopped" reply, and the app would never exit.
    static func terminateFromRunLoop() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { quit() }
        }
    }
}
