// Spike launcher: finds its own bundle, builds a clean environment and execs the bundled Python running uvicorn.
// The real app will do this from the SwiftUI process (Process/posix_spawn) instead; this proves the layout.
import Foundation

var path = [CChar](repeating: 0, count: 4096)
var size = UInt32(path.count)
_ = _NSGetExecutablePath(&path, &size)
let real = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
let res = real.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources").path

var env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()
env["PATH"] = "\(res)/bin:/usr/bin:/bin"                    // ffmpeg, ffprobe (and go2rtc's own ffmpeg: sources)
env["PYTHONDONTWRITEBYTECODE"] = "1"                         // (-I ignores PYTHON* env vars, so -B below is what really stops writes into the signed bundle)
env["SENTINEL_DATA"] = env["SENTINEL_DATA"] ?? "\(home)/Library/Application Support/SentinelEye"
let port = env["SENTINEL_PORT"] ?? "8007"

let argv = ["\(res)/python/bin/python3.14", "-I", "-B", "-m", "uvicorn", "--app-dir", "\(res)/app",
            "server:app", "--host", "127.0.0.1", "--port", port]
var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
var cenv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
execve(argv[0], &cargs, &cenv)
perror("execve")
exit(127)
