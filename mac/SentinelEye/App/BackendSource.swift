// Decides which backend this launch uses and turns that into paths: the bundled one (SPEC 1.3), a `--config` file
// (mac/build/test_lifecycle.sh), or, in Debug builds only, one that is already running (AC-814).

import Foundation
import SentinelCore

/// JSON passed with `--config <path>`: the scratch harness of mac/build/test_lifecycle.sh.
struct LaunchConfigFile: Decodable {
    let repoRoot: String
    let python: String
    let dataDir: String
    /// Fixed server port, reused on every respawn so the script can find the backend. 0 or absent: random.
    let port: UInt16?
    let logDir: String
    let guardian: String
    let graceSeconds: Int?
    let extraEnv: [String: String]?
    /// Ports to check for another Sentinel Eye. Absent: none, because a scratch run must not depend on what else the
    /// developer has running.
    let foreignProbePorts: [UInt16]?
}

/// Everything needed to start and supervise a backend this app owns.
struct EnginePlan {
    let pythonPath: String
    let launchPyPath: String
    let guardianPyPath: String
    let binPath: String
    let dataDirectory: URL
    let supervisorLogPath: String
    let backendLogPath: String
    let graceSeconds: Int
    let fixedPorts: PortAllocation?
    let foreignProbePorts: [UInt16]
    let foreignGo2rtcPort: UInt16?
    /// False for scratch runs, so they never read, replace or delete the user's real session.
    let usesUserKeychain: Bool
    /// Bundle-relative names of what the bundle lacks; checked before anything is written to disk.
    let missingItems: [String]

    static let dataDirectoryName = "SentinelEye"

    /// Honours the config's port, otherwise picks random ones (LAN access is off until its settings unit exists).
    func allocatePorts() throws(PortPickerError) -> PortAllocation {
        if let fixedPorts { return fixedPorts }
        return try PortPicker.pick(lanEnabled: false)
    }

    func launchConfig(allocation: PortAllocation, secret: AppSecret, version: String) -> GuardianLaunchConfig {
        GuardianLaunchConfig(
            pythonPath: pythonPath,
            launchPyPath: launchPyPath,
            guardianPyPath: guardianPyPath,
            appPID: getpid(),
            graceSeconds: graceSeconds,
            serverPort: allocation.serverPort,
            lanBindAddress: nil,
            webrtcPort: allocation.webrtcPort,
            webrtcBind: "127.0.0.1",
            dataDirectory: dataDirectory.path,
            bundleFFmpegPath: "\(binPath)/ffmpeg",
            bundleFFprobePath: "\(binPath)/ffprobe",
            go2rtcPath: "\(binPath)/go2rtc",
            version: version,
            appSecret: secret.rawValue,
            bundleResourcesBinPath: binPath,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            temporaryDirectory: NSTemporaryDirectory()
        )
    }

    var resetConfiguration: ResetRunnerConfiguration {
        ResetRunnerConfiguration(
            pythonPath: pythonPath,
            launchPyPath: launchPyPath,
            dataDirectoryPath: dataDirectory.path
        )
    }
}

enum BackendSource {
    case engine(EnginePlan)
    /// `--config` was given but the file can't be used.
    case invalid(message: String)
    #if DEBUG
    case external(DevBackendTarget)
    /// This process is the host of a unit-test bundle: start nothing.
    case inert
    #endif

    static func resolve(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> BackendSource {
        #if DEBUG
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil {
            return .inert
        }
        if environment[DevBackendOverride.environmentKey] != nil {
            guard let target = DevBackendTarget.resolve(from: environment) else {
                return .invalid(message: "\(DevBackendOverride.environmentKey) must be an http address on this Mac.")
            }
            return .external(target)
        }
        #endif

        if let index = arguments.firstIndex(of: "--config") {
            guard index + 1 < arguments.count,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[index + 1])),
                  let file = try? JSONDecoder().decode(LaunchConfigFile.self, from: data)
            else {
                return .invalid(message: "The launch configuration file can't be read.")
            }
            return .engine(plan(for: file))
        }

        return .engine(bundledPlan(resourcesPath: bundle.resourcePath ?? bundle.bundlePath, environment: environment))
    }

    private static func plan(for file: LaunchConfigFile) -> EnginePlan {
        let webrtcPort = file.extraEnv?["SENTINEL_WEBRTC_PORT"].flatMap(UInt16.init) ?? PortPicker.lanWebRTCPort
        let fixedPort = file.port.flatMap { $0 == 0 ? nil : $0 }
        return EnginePlan(
            pythonPath: file.python,
            launchPyPath: "\(file.repoRoot)/launch.py",
            guardianPyPath: file.guardian,
            binPath: "\(file.repoRoot)/bin",
            dataDirectory: URL(fileURLWithPath: file.dataDir, isDirectory: true),
            supervisorLogPath: "\(file.logDir)/supervisor.log",
            backendLogPath: "\(file.logDir)/backend.log",
            graceSeconds: file.graceSeconds ?? 8,
            fixedPorts: fixedPort.map { PortAllocation(serverPort: $0, webrtcPort: webrtcPort) },
            foreignProbePorts: file.foreignProbePorts ?? [],
            foreignGo2rtcPort: nil,
            usesUserKeychain: false,
            missingItems: []
        )
    }

    private static func bundledPlan(resourcesPath: String, environment: [String: String]) -> EnginePlan {
        let layout = BackendBundleLayout(resourcesPath: resourcesPath)
        let files = FileManager.default
        var dataDirectory = files.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(EnginePlan.dataDirectoryName, isDirectory: true)
        var isScratch = false
        #if DEBUG
        // Lets a developer run the bundled backend without touching the real data directory.
        if let override = environment["SENTINEL_EYE_DEV_DATA_DIR"], override.hasPrefix("/") {
            dataDirectory = URL(fileURLWithPath: override, isDirectory: true)
            isScratch = true
        }
        #endif
        return EnginePlan(
            pythonPath: layout.pythonPath,
            launchPyPath: layout.launchPyPath,
            guardianPyPath: layout.guardianPyPath,
            binPath: layout.binPath,
            dataDirectory: dataDirectory,
            supervisorLogPath: dataDirectory.appendingPathComponent("supervisor.log").path,
            backendLogPath: dataDirectory.appendingPathComponent("sentinel.log").path,
            graceSeconds: 8,
            fixedPorts: nil,
            foreignProbePorts: InstanceGuardConstants.defaultForeignProbePorts,
            foreignGo2rtcPort: InstanceGuardConstants.defaultGo2rtcProbePort,
            usesUserKeychain: !isScratch,
            missingItems: layout.missingItems(
                isExecutable: files.isExecutableFile(atPath:),
                isReadable: files.isReadableFile(atPath:)
            )
        )
    }
}
