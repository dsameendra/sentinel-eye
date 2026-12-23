import Darwin
import Foundation

/// Identifies a specific running process instance using both PID and start time
/// to defeat PID reuse attacks.
public struct ProcessIdentity: Equatable, Sendable {
    public let pid: Int32
    public let startTime: Date

    public init(pid: Int32, startTime: Date) {
        self.pid = pid
        self.startTime = startTime
    }
}

/// Ownership lookup result for a single listening TCP socket on a port.
public enum ListenerOwnerRecord: Equatable, Sendable {
    case owned(ProcessIdentity)
    case unreadable
}

/// Why the owner of a port can't be told: the engine just died, `lsof` timed out, or the process is unreadable.
public enum UnknownOwner: Equatable, Sendable {
    case noListener
    case unreadable
}

/// Error thrown when a TCP port is not exclusively owned by the expected process.
public enum ListenerOwnershipError: Error, Equatable, Sendable {
    /// Refused like any other failure, but it says nothing about who is there.
    case unknown(port: UInt16, cause: UnknownOwner)
    /// Somebody else listens on the port.
    case notOwned(port: UInt16, reason: String)
}

/// Abstraction over inspecting OS TCP listeners on a given local port.
public protocol ProcessTableProviding: Sendable {
    func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord]
}

/// macOS process-table provider backed by `lsof` and `proc_pidinfo`.
///
/// Fails closed: any permission failure, spawn error, or unreadable PID start time
/// is reported as `.unreadable` so callers never mistake an unreadable listener
/// for an absent or valid one.
public struct LibprocProcessTable: ProcessTableProviding, Sendable {
    private static let lsofTimeoutSeconds: TimeInterval = 2.0

    public init() {}

    public func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exited.signal()
        }

        do {
            try proc.run()
        } catch {
            return [.unreadable]
        }

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        if exited.wait(timeout: .now() + Self.lsofTimeoutSeconds) == .timedOut {
            proc.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut {
                kill(proc.processIdentifier, SIGKILL)
            }
            return [.unreadable]
        }

        _ = group.wait(timeout: .now() + 0.5)

        let outData = outBox.get()
        let errData = errBox.get()

        let outText = String(decoding: outData, as: UTF8.self)
        let errText = String(decoding: errData, as: UTF8.self)

        if !errText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [.unreadable]
        }

        if proc.terminationStatus != 0 {
            // `lsof` exits 1 with empty stdout/stderr when no matching listener exists.
            if proc.terminationStatus == 1
                && outText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return []
            }
            return [.unreadable]
        }

        var pids: [Int32] = []
        var seen = Set<Int32>()
        for line in outText.split(whereSeparator: \.isNewline) {
            // `-Fp` always adds one `f<descriptor>` line per socket.
            if line.hasPrefix("f") { continue }
            guard line.hasPrefix("p"),
                  let pid = Int32(line.dropFirst()),
                  pid > 0
            else {
                // Fail closed on unexpected/malformed `lsof -Fp` output.
                return [.unreadable]
            }
            if seen.insert(pid).inserted {
                pids.append(pid)
            }
        }

        if pids.isEmpty {
            return []
        }

        return pids.map { pid in
            guard let startTime = Self.processStartTime(pid: pid) else {
                return .unreadable
            }
            return .owned(ProcessIdentity(pid: pid, startTime: startTime))
        }
    }

    private static func processStartTime(pid: Int32) -> Date? {
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard ret == size else {
            return nil
        }
        let secs = TimeInterval(bsdInfo.pbi_start_tvsec)
        let usecs = TimeInterval(bsdInfo.pbi_start_tvusec) / 1_000_000.0
        return Date(timeIntervalSince1970: secs + usecs)
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.withLock { data = newData }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}

/// Verifies that every TCP listener on a loopback port belongs exclusively to
/// the expected `(pid, startTime)` process identity.
public struct ListenerOwnership: Sendable {
    public let provider: any ProcessTableProviding

    public init(provider: any ProcessTableProviding = LibprocProcessTable()) {
        self.provider = provider
    }

    /// A listener that is certainly foreign wins over an unreadable one beside it.
    public func verify(port: UInt16, expected: ProcessIdentity) throws {
        guard let records = try? provider.tcpListeners(onPort: port) else {
            throw ListenerOwnershipError.unknown(port: port, cause: .unreadable)
        }
        for case let .owned(identity) in records {
            if identity.pid != expected.pid {
                throw ListenerOwnershipError.notOwned(
                    port: port,
                    reason: "foreign pid \(identity.pid) on port \(port)"
                )
            }
            if identity.startTime != expected.startTime {
                throw ListenerOwnershipError.notOwned(
                    port: port,
                    reason: "start time mismatch for pid \(identity.pid) on port \(port)"
                )
            }
        }
        if records.isEmpty { throw ListenerOwnershipError.unknown(port: port, cause: .noListener) }
        if records.contains(.unreadable) { throw ListenerOwnershipError.unknown(port: port, cause: .unreadable) }
    }
}
