import Darwin
import Foundation
import SentinelCore

/// Spawns and tracks the Python guardian wrapper in its own process group.
///
/// The guardian is launched with:
/// - a dedicated process group (`POSIX_SPAWN_SETPGROUP`, `pgroup = 0`),
/// - `stdin` wired to a pipe whose write end stays open only in this process,
/// - `POSIX_SPAWN_CLOEXEC_DEFAULT` so unrelated file descriptors never leak,
/// - a from-scratch `envp` built solely from `GuardianLaunchSpec.environment`.
final class GuardianLauncher: @unchecked Sendable {
    struct SpawnedProcess: Sendable, Equatable {
        let pid: pid_t
        let pgid: pid_t
    }

    enum LaunchError: Error, Sendable, CustomStringConvertible {
        case symlinkFailed(path: String, message: String)
        case pipeFailed(errno: Int32)
        case spawnFailed(errno: Int32)
        case emptyArguments

        var description: String {
            switch self {
            case let .symlinkFailed(path, message):
                return "Failed to prepare binary symlink at \(path): \(message)"
            case let .pipeFailed(code):
                return "pipe() failed: \(String(cString: strerror(code)))"
            case let .spawnFailed(code):
                return "posix_spawn() failed: \(String(cString: strerror(code)))"
            case .emptyArguments:
                return "Guardian launch specification had no executable argument"
            }
        }
    }

    private let lock = NSLock()
    private var currentProcess: SpawnedProcess?
    private var stdinWriteFD: Int32 = -1
    private var normalCleanupPGIDs: Set<pid_t> = []
    private let logWriter: @Sendable (String) -> Void

    init(logWriter: @escaping @Sendable (String) -> Void) {
        self.logWriter = logWriter
    }

    deinit {
        closeStdinPipe()
    }

    var activeProcess: SpawnedProcess? {
        lock.lock()
        defer { lock.unlock() }
        return currentProcess
    }

    func prepareSymlinks(config: GuardianLaunchConfig, spec: GuardianLaunchSpec) throws {
        try createOrReplaceSymlink(at: spec.ffmpegSymlinkPath, target: config.bundleFFmpegPath)
        try createOrReplaceSymlink(at: spec.ffprobeSymlinkPath, target: config.bundleFFprobePath)
        if let link = spec.go2rtcSymlinkPath {
            try createOrReplaceSymlink(at: link, target: config.go2rtcPath)
        }
    }

    func spawn(
        spec: GuardianLaunchSpec,
        backendLogPath: String?,
        onExit: @escaping @Sendable (_ pgid: pid_t, _ status: Int32, _ normalCleanup: Bool) -> Void
    ) throws -> SpawnedProcess {
        guard let executable = spec.arguments.first, !executable.isEmpty else {
            throw LaunchError.emptyArguments
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            throw LaunchError.pipeFailed(errno: errno)
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        // Ensure the parent's write end is never inherited by children.
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            close(readFD)
            close(writeFD)
            throw LaunchError.spawnFailed(errno: errno)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        guard posix_spawn_file_actions_adddup2(&fileActions, readFD, STDIN_FILENO) == 0,
              posix_spawn_file_actions_addclose(&fileActions, readFD) == 0,
              posix_spawn_file_actions_addclose(&fileActions, writeFD) == 0 else {
            close(readFD)
            close(writeFD)
            throw LaunchError.spawnFailed(errno: errno)
        }

        if let logPath = backendLogPath {
            guard posix_spawn_file_actions_addopen(
                &fileActions,
                STDOUT_FILENO,
                logPath,
                O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW,
                0o600
            ) == 0,
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO) == 0 else {
                close(readFD)
                close(writeFD)
                throw LaunchError.spawnFailed(errno: errno)
            }
        } else {
            guard posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
                  posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO) == 0 else {
                close(readFD)
                close(writeFD)
                throw LaunchError.spawnFailed(errno: errno)
            }
        }

        var attr: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attr) == 0 else {
            close(readFD)
            close(writeFD)
            throw LaunchError.spawnFailed(errno: errno)
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else {
            close(readFD)
            close(writeFD)
            throw LaunchError.spawnFailed(errno: errno)
        }

        var argvStrings: [UnsafeMutablePointer<CChar>] = []
        argvStrings.reserveCapacity(spec.arguments.count)
        defer {
            for ptr in argvStrings {
                free(ptr)
            }
        }
        for arg in spec.arguments {
            guard let dup = strdup(arg) else {
                close(readFD)
                close(writeFD)
                throw LaunchError.spawnFailed(errno: ENOMEM)
            }
            argvStrings.append(dup)
        }
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { Optional($0) } + [nil]

        // Build envp strictly from the allow-listed dictionary in spec.environment.
        var envStrings: [UnsafeMutablePointer<CChar>] = []
        envStrings.reserveCapacity(spec.environment.count)
        defer {
            for ptr in envStrings {
                free(ptr)
            }
        }
        for (key, value) in spec.environment.sorted(by: { $0.key < $1.key }) {
            guard let dup = strdup("\(key)=\(value)") else {
                close(readFD)
                close(writeFD)
                throw LaunchError.spawnFailed(errno: ENOMEM)
            }
            envStrings.append(dup)
        }
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { Optional($0) } + [nil]

        var pid: pid_t = 0
        let spawnResult = executable.withCString { execPtr in
            argv.withUnsafeMutableBufferPointer { argvBuf in
                envp.withUnsafeMutableBufferPointer { envpBuf in
                    posix_spawn(
                        &pid,
                        execPtr,
                        &fileActions,
                        &attr,
                        argvBuf.baseAddress,
                        envpBuf.baseAddress
                    )
                }
            }
        }

        // Parent never reads from the pipe.
        close(readFD)

        guard spawnResult == 0 else {
            close(writeFD)
            throw LaunchError.spawnFailed(errno: spawnResult)
        }

        let spawned = SpawnedProcess(pid: pid, pgid: pid)
        lock.lock()
        let oldWrite = stdinWriteFD
        stdinWriteFD = writeFD
        currentProcess = spawned
        lock.unlock()
        if oldWrite >= 0 {
            close(oldWrite)
        }

        logWriter("spawned guardian pid=\(pid) pgid=\(pid)")
        watchExit(spawned: spawned, onExit: onExit)
        return spawned
    }

    func markNormalCleanup(pgid: pid_t) {
        lock.lock()
        normalCleanupPGIDs.insert(pgid)
        lock.unlock()
    }

    func closeStdinPipe() {
        lock.lock()
        let fd = stdinWriteFD
        stdinWriteFD = -1
        lock.unlock()
        if fd >= 0 {
            close(fd)
        }
    }

    func killGroup(pgid: pid_t, signal: Int32, mechanism: String) {
        guard pgid > 0 else {
            return
        }
        let result = Darwin.killpg(pgid, signal)
        if result == 0 {
            logWriter("\(mechanism): sent signal \(signal) to pgid=\(pgid)")
        } else if errno != ESRCH {
            let errText = String(cString: strerror(errno))
            logWriter("\(mechanism): killpg(\(pgid), \(signal)) failed: \(errText)")
        }
    }

    private func watchExit(
        spawned: SpawnedProcess,
        onExit: @escaping @Sendable (_ pgid: pid_t, _ status: Int32, _ normalCleanup: Bool) -> Void
    ) {
        let logWriter = self.logWriter
        let queue = DispatchQueue(label: "com.sentineleye.guardian-exit.\(spawned.pid)", qos: .utility)
        queue.async { [weak self] in
            var status: Int32 = 0
            while true {
                let waited = waitpid(spawned.pid, &status, 0)
                if waited == spawned.pid {
                    break
                }
                if waited < 0 && errno == EINTR {
                    continue
                }
                break
            }

            let normalCleanup: Bool
            var fdToClose: Int32 = -1
            if let self {
                self.lock.lock()
                normalCleanup = self.normalCleanupPGIDs.remove(spawned.pgid) != nil
                if self.currentProcess?.pgid == spawned.pgid {
                    self.currentProcess = nil
                    fdToClose = self.stdinWriteFD
                    self.stdinWriteFD = -1
                }
                self.lock.unlock()
            } else {
                normalCleanup = false
            }
            if fdToClose >= 0 {
                close(fdToClose)
            }

            if !normalCleanup {
                logWriter("guardian-exit: guardian pid=\(spawned.pid) pgid=\(spawned.pgid) exited status=\(status)")
            } else {
                logWriter("guardian pid=\(spawned.pid) pgid=\(spawned.pgid) exited cleanly status=\(status)")
            }
            onExit(spawned.pgid, status, normalCleanup)
        }
    }

    private func createOrReplaceSymlink(at linkPath: String, target: String) throws {
        let parentDir = (linkPath as NSString).deletingLastPathComponent
        guard !parentDir.isEmpty && parentDir != "/" else {
            throw LaunchError.symlinkFailed(path: parentDir, message: "Refusing unsafe symlink parent directory")
        }

        try ensurePrivateOwnedDirectory(at: parentDir)

        var existing = stat()
        if lstat(linkPath, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFLNK else {
                throw LaunchError.symlinkFailed(path: linkPath, message: "Existing path is not a symlink")
            }
        } else if errno != ENOENT {
            throw LaunchError.symlinkFailed(path: linkPath, message: String(cString: strerror(errno)))
        }

        let tempPath = "\(linkPath).tmp.\(getpid()).\(UUID().uuidString)"
        guard symlink(target, tempPath) == 0 else {
            throw LaunchError.symlinkFailed(path: tempPath, message: String(cString: strerror(errno)))
        }
        guard rename(tempPath, linkPath) == 0 else {
            let errText = String(cString: strerror(errno))
            unlink(tempPath)
            throw LaunchError.symlinkFailed(path: linkPath, message: errText)
        }
    }

    private func ensurePrivateOwnedDirectory(at path: String) throws {
        var st = stat()
        if lstat(path, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            guard fileType == S_IFDIR else {
                throw LaunchError.symlinkFailed(path: path, message: "Parent path exists and is not a real directory")
            }
            guard st.st_uid == getuid() else {
                throw LaunchError.symlinkFailed(path: path, message: "Parent directory is owned by another user")
            }
            if (st.st_mode & 0o077) != 0 {
                guard chmod(path, 0o700) == 0 else {
                    throw LaunchError.symlinkFailed(path: path, message: String(cString: strerror(errno)))
                }
            }
            return
        }

        guard errno == ENOENT else {
            throw LaunchError.symlinkFailed(path: path, message: String(cString: strerror(errno)))
        }

        do {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            throw LaunchError.symlinkFailed(path: path, message: error.localizedDescription)
        }

        // Re-verify after creation (never follow symlinks).
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid() else {
            throw LaunchError.symlinkFailed(path: path, message: "Created parent directory failed ownership check")
        }
        guard chmod(path, 0o700) == 0 else {
            throw LaunchError.symlinkFailed(path: path, message: String(cString: strerror(errno)))
        }
    }
}
