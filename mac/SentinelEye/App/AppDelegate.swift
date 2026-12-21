import AppKit
import Darwin
import Foundation
import SentinelCore

/// Application delegate wiring graceful shutdown (`applicationShouldTerminate`,
/// `SIGTERM`) to `Supervisor.stop`, plus optional `--config <path>` bootstrap
/// for `mac/build/test_lifecycle.sh`.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var supervisor: Supervisor?
    private var supervisorLogPath: String?
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandler()

        guard let configPath = parseConfigArgument(from: CommandLine.arguments) else {
            return
        }
        startFromConfigFile(at: configPath)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Supervisor.appendLogLine("applicationShouldTerminate", to: supervisorLogPath)

        guard let supervisor else {
            return .terminateNow
        }
        if case .stopped = supervisor.state {
            return .terminateNow
        }
        if case .idle = supervisor.state {
            return .terminateNow
        }

        supervisor.stop {
            DispatchQueue.main.async {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    private func installSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                Supervisor.appendLogLine("SIGTERM -> terminate", to: self?.supervisorLogPath)
                NSApp.terminate(nil)
            }
        }
        source.resume()
        sigtermSource = source
    }

    private func parseConfigArgument(from args: [String]) -> String? {
        guard let idx = args.firstIndex(of: "--config"), idx + 1 < args.count else {
            return nil
        }
        let path = args[idx + 1]
        return path.isEmpty ? nil : path
    }

    private struct LaunchConfigFile: Decodable {
        let repoRoot: String
        let python: String
        let dataDir: String
        let port: UInt16
        let logDir: String
        let guardian: String
        let graceSeconds: Int?
        let extraEnv: [String: String]?
    }

    private func startFromConfigFile(at path: String) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(LaunchConfigFile.self, from: data) else {
            return
        }

        let supLog = (cfg.logDir as NSString).appendingPathComponent("supervisor.log")
        let backLog = (cfg.logDir as NSString).appendingPathComponent("backend.log")
        self.supervisorLogPath = supLog

        let appPID = getpid()
        let grace = cfg.graceSeconds ?? 8
        let webrtcPort = cfg.extraEnv?["SENTINEL_WEBRTC_PORT"].flatMap(UInt16.init) ?? PortPicker.lanWebRTCPort
        let launchPy = (cfg.repoRoot as NSString).appendingPathComponent("launch.py")
        let binDir = (cfg.repoRoot as NSString).appendingPathComponent("bin")
        let go2rtcPath = (binDir as NSString).appendingPathComponent("go2rtc")
        let secret = AppSecret.generate().rawValue

        let sup = Supervisor(
            logFilePath: supLog,
            backendLogPath: backLog,
            lanEnabledProvider: { false },
            configProvider: { allocation in
                GuardianLaunchConfig(
                    pythonPath: cfg.python,
                    launchPyPath: launchPy,
                    guardianPyPath: cfg.guardian,
                    appPID: appPID,
                    graceSeconds: grace,
                    serverPort: allocation.serverPort,
                    lanBindAddress: nil,
                    webrtcPort: webrtcPort,
                    webrtcBind: "127.0.0.1",
                    dataDirectory: cfg.dataDir,
                    bundleFFmpegPath: (binDir as NSString).appendingPathComponent("ffmpeg"),
                    bundleFFprobePath: (binDir as NSString).appendingPathComponent("ffprobe"),
                    go2rtcPath: go2rtcPath,
                    version: "0.1.0",
                    appSecret: secret,
                    bundleResourcesBinPath: binDir,
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                    temporaryDirectory: NSTemporaryDirectory()
                )
            }
        )
        self.supervisor = sup
        sup.start()
    }
}
