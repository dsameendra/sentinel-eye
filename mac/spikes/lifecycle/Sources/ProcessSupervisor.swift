import Foundation
import Darwin

/// Config handed to the app via `--config <json>` so the test harness controls every path and port.
struct SpikeConfig: Decodable {
    var repoRoot: String          // worktree holding app/ and web/
    var python: String            // absolute path to the .venv python
    var dataDir: String           // SENTINEL_DATA scratch dir (never the real data/)
    var port: Int
    var extraEnv: [String: String]
    var logDir: String            // supervisor.log, backend.log, probe.json land here
    var guardian: String          // path to guardian.py
    var lanProbe: String?         // path to lan_probe.py (optional)
    var graceSeconds: Double
}

/// Owns exactly one `guardian.py` process (a process-group leader) which in turn owns uvicorn and everything
/// uvicorn starts. The app holds the only write end of a pipe wired to the guardian's stdin: when the app dies
/// by ANY means (Cmd-Q, SIGTERM, SIGKILL, crash) the kernel closes it and the guardian tears the group down.
final class ProcessSupervisor: @unchecked Sendable {
    enum State: String { case stopped, starting, healthy, backoff, stopping }

    let cfg: SpikeConfig
    private let q = DispatchQueue(label: "supervisor")
    private(set) var state: State = .stopped { didSet { log("state \(oldValue.rawValue) -> \(state.rawValue)"); onChange?() } }
    private(set) var guardianPid: pid_t = 0
    private var pipeWrite: Int32 = -1
    private var procSource: DispatchSourceProcess?
    private var healthTimer: DispatchSourceTimer?
    private var backoff: Double = 1
    private var wantRunning = false
    private var healthySince: Date?
    var onChange: (@Sendable () -> Void)?

    init(_ cfg: SpikeConfig) { self.cfg = cfg }

    func log(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [app \(getpid())] \(s)\n"
        let p = cfg.logDir + "/supervisor.log"
        if let h = FileHandle(forWritingAtPath: p) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { FileManager.default.createFile(atPath: p, contents: Data(line.utf8)) }
    }

    func start() { q.async { self.wantRunning = true; self.backoff = 1; self.spawn(); self.startHealth() } }

    func restartNow() { q.async { self.killGroup(SIGKILL) } }   // exit handler respawns

    // MARK: spawn

    private func spawn() {
        guard wantRunning, guardianPid == 0 else { return }
        state = .starting
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { log("pipe failed"); return }
        let (rd, wr) = (fds[0], fds[1])
        _ = fcntl(wr, F_SETFD, FD_CLOEXEC)          // belt and braces; CLOEXEC_DEFAULT below also closes it

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_adddup2(&fa, rd, 0)
        let backendLog = cfg.logDir + "/backend.log"
        posix_spawn_file_actions_addopen(&fa, 1, backendLog, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&fa, 1, 2)

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        var all = sigset_t(); sigfillset(&all)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all)  // AppKit/our handlers must not leak: TERM must be default in the child
        posix_spawnattr_setsigmask(&attr, &none)
        // New process group (pgid == child pid) so killpg reaches every descendant; CLOEXEC_DEFAULT closes every fd
        // we did not name, so no write end of the pipe (or anything else) leaks into the backend tree.
        let flags = Int32(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | 0x4000 /* POSIX_SPAWN_CLOEXEC_DEFAULT */)
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)

        let backend = [cfg.python, "-m", "uvicorn", "--app-dir", cfg.repoRoot + "/app", "server:app",
                       "--host", "127.0.0.1", "--port", String(cfg.port)]
        let args = [cfg.python, cfg.guardian, String(getpid()), String(cfg.graceSeconds), "--"] + backend
        var env = ProcessInfo.processInfo.environment
        env["SENTINEL_DATA"] = cfg.dataDir
        env["PYTHONUNBUFFERED"] = "1"
        for (k, v) in cfg.extraEnv { env[k] = v }
        let envp = env.map { "\($0.key)=\($0.value)" }

        var pid: pid_t = 0
        let rc = withCStrings(args) { argv in
            withCStrings(envp) { envv in
                FileManager.default.changeCurrentDirectoryPath(cfg.repoRoot)   // children inherit cwd (ROOT-relative paths)
                return posix_spawn(&pid, cfg.python, &fa, &attr, argv, envv)
            }
        }
        posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr)
        close(rd)
        guard rc == 0 else { log("posix_spawn failed rc=\(rc)"); close(wr); scheduleRespawn(); return }
        pipeWrite = wr; guardianPid = pid
        log("spawned guardian pid=\(pid) (pgid=\(pid)) port=\(cfg.port)")

        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: q)
        src.setEventHandler { [weak self] in self?.guardianExited(pid) }
        src.resume(); procSource = src
        if guardianPid != 0 { probeOnce() }
    }

    private func guardianExited(_ pid: pid_t) {
        var st: Int32 = 0
        waitpid(pid, &st, 0)
        log("guardian \(pid) exited status=\(st) wasWanted=\(wantRunning)")
        procSource?.cancel(); procSource = nil
        // Whatever the cause, nothing from that group may survive before we respawn (it would hold our ports).
        killpg(pid, SIGKILL)
        if pipeWrite >= 0 { close(pipeWrite); pipeWrite = -1 }
        guardianPid = 0
        if wantRunning { scheduleRespawn() } else { state = .stopped }
    }

    private func scheduleRespawn() {
        let wait = backoff; backoff = min(backoff * 2, 30)
        state = .backoff
        log("respawn in \(wait)s")
        q.asyncAfter(deadline: .now() + wait) { self.spawn() }
    }

    // MARK: health

    private func startHealth() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.checkHealth() }
        t.resume(); healthTimer = t
    }

    func checkHealth() {
        guard guardianPid != 0, state != .stopping else { return }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(cfg.port)/api/status")!)
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self else { return }
            self.q.async {
                guard self.guardianPid != 0, self.state != .stopping else { return }
                if let h = resp as? HTTPURLResponse, h.statusCode == 200 {
                    if self.state != .healthy { self.healthySince = Date(); self.state = .healthy }
                    if let s = self.healthySince, Date().timeIntervalSince(s) > 30 { self.backoff = 1 }
                }
            }
        }.resume()
    }

    // MARK: stop

    private func killGroup(_ sig: Int32) { if guardianPid != 0 { killpg(guardianPid, sig) } }

    /// Graceful stop used by Cmd-Q and SIGTERM. TERM to the guardian (it TERMs the group, waits `grace`, then
    /// KILLs the group); we add our own deadline in case the guardian itself wedges. Calls back off the main thread.
    func stop(completion: @escaping @Sendable () -> Void) {
        q.async {
            self.wantRunning = false
            self.healthTimer?.cancel(); self.healthTimer = nil
            guard self.guardianPid != 0 else { self.state = .stopped; completion(); return }
            let pgid = self.guardianPid
            self.state = .stopping
            kill(pgid, SIGTERM)
            let deadline = Date().addingTimeInterval(self.cfg.graceSeconds + 3)
            DispatchQueue.global().async {
                while kill(pgid, 0) == 0, Date() < deadline { usleep(50_000) }
                if kill(pgid, 0) == 0 { killpg(pgid, SIGKILL); self.log("stop: deadline hit, SIGKILL group") }
                self.q.async { completion() }
            }
        }
    }

    // MARK: Local Network probe (child of the app, so the app is the responsible process)

    func probeOnce() {
        guard let probe = cfg.lanProbe else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cfg.python)
        p.arguments = [probe]
        FileManager.default.createFile(atPath: cfg.logDir + "/probe.json", contents: nil)
        p.standardOutput = FileHandle(forWritingAtPath: cfg.logDir + "/probe.json")
        try? p.run()
        log("lan probe pid=\(p.processIdentifier)")
    }

    // MARK: sleep / wake (stub: the real app will pause playback + re-check)

    func willSleep() { log("willSleep: (plan) leave children running; WebSocket clients will drop") }
    func didWake()   { log("didWake: forcing health re-check"); q.async { self.checkHealth() } }
}

func withCStrings<R>(_ strs: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    var ptrs: [UnsafeMutablePointer<CChar>?] = strs.map { strdup($0) }
    ptrs.append(nil)
    defer { ptrs.forEach { free($0) } }
    return body(ptrs)
}
