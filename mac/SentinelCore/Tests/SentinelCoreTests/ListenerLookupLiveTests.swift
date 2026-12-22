// U-INT: the real `lsof` lookup against a real listener. Every other ownership test injects a fake process table, which
// is how output that no fake produced (`-Fp` also prints an `f` line per descriptor) went unnoticed.

import Darwin
import Foundation
@testable import SentinelCore
import Testing

@Suite("Listener lookup with the real lsof (AC-028)")
struct ListenerLookupLiveTests {
    @Test func findsThisProcessAsTheOwnerOfItsOwnListener() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port: UInt16 = try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                try #require(bind(fd, raw, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, raw, &length) == 0)
            }
            return UInt16(bigEndian: pointer.pointee.sin_port)
        }

        let records = try LibprocProcessTable().tcpListeners(onPort: port)
        guard records.count == 1, case let .owned(identity) = records[0] else {
            Issue.record("expected one readable owner, got \(records)")
            return
        }
        #expect(identity.pid == getpid())
        try ListenerOwnership().verify(port: port, expected: identity)
    }
}
