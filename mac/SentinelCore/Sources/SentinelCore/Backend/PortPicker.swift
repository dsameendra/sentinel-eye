import Darwin
import Foundation

public struct PortAllocation: Equatable, Sendable {
    public let serverPort: UInt16
    public let webrtcPort: UInt16

    public init(serverPort: UInt16, webrtcPort: UInt16) {
        self.serverPort = serverPort
        self.webrtcPort = webrtcPort
    }
}

public enum PortPickerError: Error, Equatable, Sendable {
    case busy(port: UInt16)
    case exhausted
}

public enum PortPicker {
    public static let lanServerPort: UInt16 = 18007
    public static let lanWebRTCPort: UInt16 = 18555

    public static let forbiddenPorts: Set<UInt16> = [
        8007, 1984, 8554, 8555,
        8081, 1990, 1994, 8654, 8656, 8664, 8665,
        18007, 18555,
    ]

    private static let maxAttempts = 64

    public static func pick(lanEnabled: Bool) throws(PortPickerError) -> PortAllocation {
        if lanEnabled {
            try ensureAvailable(port: lanServerPort)
            try ensureAvailable(port: lanWebRTCPort)
            return PortAllocation(serverPort: lanServerPort, webrtcPort: lanWebRTCPort)
        }

        let serverPort = try pickRandomFreePort(excluding: [])
        let webrtcPort = try pickRandomFreePort(excluding: [serverPort])
        return PortAllocation(serverPort: serverPort, webrtcPort: webrtcPort)
    }

    private static func ensureAvailable(port: UInt16) throws(PortPickerError) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw .busy(port: port)
        }
        defer { close(fd) }

        // Intentionally do not set SO_REUSEADDR so existing listeners return EADDRINUSE.
        var addr = makeLoopbackAddress(port: port)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 {
            throw .busy(port: port)
        }
    }

    private static func pickRandomFreePort(excluding: Set<UInt16>) throws(PortPickerError) -> UInt16 {
        for _ in 0..<maxAttempts {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                continue
            }
            defer { close(fd) }

            var addr = makeLoopbackAddress(port: 0)
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                continue
            }

            var assigned = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &assigned) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    getsockname(fd, sockPtr, &length)
                }
            }
            guard named == 0 else {
                continue
            }

            let port = UInt16(bigEndian: assigned.sin_port)
            guard port != 0, !forbiddenPorts.contains(port), !excluding.contains(port) else {
                continue
            }
            return port
        }

        throw .exhausted
    }

    private static func makeLoopbackAddress(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return addr
    }
}
