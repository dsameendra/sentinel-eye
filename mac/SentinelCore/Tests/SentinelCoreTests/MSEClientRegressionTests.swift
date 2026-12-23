// U-31 review round 1: regressions for backpressure (C1), demuxer caps (C2), which failures retry (M1), write
// deadlines (M2) and framing strictness.
// Round 2: per-push demuxer budgets and the typed unanswered hello. Uses WireTransport/WireServer from MSEClientWireTests. Synthetic only.

import Darwin
import Foundation
import Testing
@testable import SentinelCore

private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
}

private func be32(_ v: UInt32) -> Data {
    Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
}

private func box(_ type: String, _ payload: Data = Data()) -> Data {
    be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
}

private func moov(timescale: UInt32 = 90_000) -> Data {
    var entry = Data(count: 78)
    entry[25] = 64
    entry[27] = 48
    entry.append(box("avcC", Data([1, 0x64, 0, 0x29, 0xFF, 0xE0, 0])))
    let table = box("stsd", be32(0) + be32(1) + box("avc1", entry))
    let header = box("mdhd", be32(0) + be32(0) + be32(0) + be32(timescale) + be32(0) + be32(0))
    return box("moov", box("trak", box("mdia", header + box("minf", box("stbl", table)))))
}

/// Delivers each message after its delay; then nothing, or endlessly `repeating`.
private actor Source: MSEWebSocketSession {
    private var script: [(Int, MSEWireMessage)]
    private let repeating: MSEWireMessage?
    let reads: Count

    init(_ script: [(Int, MSEWireMessage)], repeating: MSEWireMessage? = nil, reads: Count = Count()) {
        self.script = script
        self.repeating = repeating
        self.reads = reads
    }

    func sendText(_ text: String) async throws {}

    func receive() async throws -> MSEWireMessage {
        if !script.isEmpty {
            let (delay, message) = script.removeFirst()
            try await Task.sleep(for: .milliseconds(delay))
            reads.add()
            return message
        }
        if let repeating {
            reads.add()
            return repeating
        }
        try await Task.sleep(for: .seconds(60))
        return .closed(code: 1000, reason: "")
    }

    func close() async {}
}

private struct HungSendText: MSEWebSocketSession {
    func sendText(_ text: String) async throws { try await Task.sleep(for: .seconds(3600)) }
    func receive() async throws -> MSEWireMessage { .closed(code: 1000, reason: "") }
    func close() async {}
}

private let media = MSEWireMessage.binary(be32(8) + Data("moof".utf8))

/// Waits for something that must happen; the ceiling only stops a broken build from hanging.
private func eventually(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let ceiling = clock.now + .seconds(30)
    while !condition(), clock.now < ceiling {
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func mse(
    startup: Duration = .seconds(10),
    stall: Duration = .seconds(10),
    sleeper: @escaping @Sendable (Duration) async throws -> Void = { _ in },
    opener: @escaping MSEWebSocketOpener
) -> MSEClient {
    MSEClient(
        connection: WireServer([]).connection,
        config: MSEClientConfig(streamName: "t1_sub", stallTimeout: stall, startupTimeout: startup),
        opener: opener,
        sleeper: sleeper
    )
}

@Suite("MSEClient: backpressure (C1)")
struct MSEBackpressureTests {
    @Test("a consumer that stops reading stops the socket reads")
    func stalledStream() async throws {
        let reads = Count()
        let live = mse { _, _, _ in Source([], repeating: media, reads: reads) }
        var iterator = live.events().makeAsyncIterator()
        _ = await iterator.next()
        try await Task.sleep(for: .milliseconds(300))
        #expect(reads.value == 1)
        _ = await iterator.next()
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.value == 2)
        live.cancel()
        #expect(await iterator.next() == nil)
    }

    @Test("run() does not read while the handler is busy")
    func busyHandler() async throws {
        let reads = Count()
        let live = mse { _, _, _ in Source([], repeating: media, reads: reads) }
        let task = Task {
            await live.run { _ in try await Task.sleep(for: .seconds(60)) }
        }
        try await eventually { reads.value > 0 }
        // Long enough for an unthrottled loop to read again; a slow machine cannot make this fail.
        try await Task.sleep(for: .milliseconds(300))
        #expect(reads.value == 1)
        task.cancel()
        await task.value
    }

    // A stall reconnects forever here, so without the limit a regression would hang instead of failing.
    @Test("a consumer slower than the deadlines is not a stall", .timeLimit(.minutes(1)), arguments: [
        MSEWireMessage.text("{\"type\":\"mse\",\"value\":\"x\"}"),
        .binary(be32(8) + Data("ftyp".utf8)),
        media,
    ])
    func slowConsumer(first: MSEWireMessage) async {
        // The consumer takes longer than either deadline; the camera itself is never silent for long.
        let live = mse(startup: .seconds(2), stall: .seconds(2)) { _, _, _ in
            Source([(0, first), (50, media), (50, .closed(code: 1000, reason: ""))])
        }
        var events: [MSEClientEvent] = []
        for await event in live.events() {
            events.append(event)
            try? await Task.sleep(for: .seconds(3))
        }
        #expect(!events.contains(.stalled))
        #expect(events.last == .closed(code: 1000, action: .stopped))
    }

    @Test("dropping the stream closes the socket")
    func abandonedStream() async throws {
        let server = WireServer([.accept(frames: wireFrame(0x2, Data([1])) + wireFrame(0x2, Data([2])))])
        let live = wireClient(server)
        do {
            for await _ in live.events() { break }
        }
        try await eventually { server.transports.first?.state == .cancelled }
        #expect(server.transports.first?.state == .cancelled)
        withExtendedLifetime(live) {}
    }
}

@Suite("MSEClient: what retries (M1)")
struct MSERetryTests {
    @Test("an unanswered hello and 500/503 reconnect with back-off", arguments: [
        WireTransport.Step.silentHello,
        .helloEOF,
        .status(500),
        .status(503),
    ])
    private func retried(step: WireTransport.Step) async {
        let server = WireServer([step, step])
        let events = await wireCollect(wireClient(server), reconnects: 2)
        #expect(events == [
            .reconnecting(attempt: 0, delay: .milliseconds(250)),
            .reconnecting(attempt: 1, delay: .milliseconds(500)),
        ])
        #expect(server.transports.count >= 2)
    }

    @Test("a refused connection reconnects")
    func refused() async throws {
        // A port that was free a moment ago: nothing listens on it.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port: UInt16 = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, length)
                _ = getsockname(fd, $0, &length)
            }
            return UInt16(bigEndian: pointer.pointee.sin_port)
        }
        close(fd)

        let live = MSEClient(
            connection: VerifiedConnection(port: port, secret: wireSecret),
            config: MSEClientConfig(streamName: "t1_sub"),
            sleeper: { _ in }
        )
        #expect(await wireCollect(live) == [.reconnecting(attempt: 0, delay: .milliseconds(250))])
    }

    @Test("an unanswered hello is typed apart from a wrong one, with the same AC-020 text", arguments: [
        (WireTransport.Step.silentHello, false),
        (.helloEOF, false),
        (.helloStatus(503), true),
        (.badProof, true),
    ])
    private func typed(step: WireTransport.Step, answered: Bool) async throws {
        let connection = WireServer([step]).connection
        let error = try #require(await #expect(throws: VerifiedConnectionError.self) {
            _ = try await connection.verifyForRequest(purpose: .ws)
        })
        switch error {
        case .unverified: #expect(answered)
        case .unanswered: #expect(!answered)
        default: Issue.record("unexpected case \(error)")
        }
        #expect(error.isFinal == answered)
        #expect(error.description == "This isn't the Sentinel Eye video engine on port 18996")
    }

    @Test("after a silent hello, credentials follow only the fresh valid proof")
    func silentThenProven() async throws {
        let server = WireServer([.silentHello, .accept(frames: Data())])
        _ = await wireCollect(wireClient(server, stall: .milliseconds(60)), reconnects: 2)

        let silent = server.transports[0].sent.map { String(decoding: $0, as: UTF8.self) }
        let proven = server.transports[1].sent.map { String(decoding: $0, as: UTF8.self) }
        try #require(silent.count == 1 && proven.count >= 2)
        #expect(silent[0].hasPrefix("GET /api/app/hello?n="))
        #expect(!silent[0].contains("se_session") && !silent[0].contains(wireSecret.rawValue))
        #expect(proven[0].hasPrefix("GET /api/app/hello?n="))
        #expect(!proven[0].contains("se_session") && !proven[0].contains(wireSecret.rawValue))
        #expect(proven[0].prefix(70) != silent[0].prefix(70), "a fresh nonce")
        #expect(proven[1].hasPrefix("GET /ws?src=t1_sub"))
        #expect(proven[1].contains("Cookie: se_session=abc"))
        #expect(proven[1].contains("X-Sentinel-App: \(wireSecret.rawValue)"))
    }

    @Test("a silent hello followed by a wrong proof ends the stream, with no credential written")
    func silentThenWrong() async {
        let server = WireServer([.silentHello, .badProof])
        let events = await wireCollect(wireClient(server), reconnects: 3)
        #expect(events.first == .reconnecting(attempt: 0, delay: .milliseconds(250)))
        #expect(events.count == 2)
        #expect(events.last == .failed("This isn't the Sentinel Eye video engine on port 18996"))
        #expect(server.transports.count == 2)
        #expect(server.transports.allSatisfy { $0.sent.count == 1 })
    }

    @Test("a wrong hello answer or an HTTP 403 upgrade is terminal", arguments: [
        WireTransport.Step.helloStatus(404),
        .helloStatus(503),
        .status(403),
    ])
    private func terminal(step: WireTransport.Step) async {
        let server = WireServer([step])
        let events = await wireCollect(wireClient(server))
        #expect(events.count == 1)
        #expect(events.contains { if case .failed = $0 { true } else { false } })
        #expect(server.transports.count == 1)
    }

    @Test("close 4401 and an HTTP 401 upgrade end the stream as auth required", arguments: [
        WireTransport.Step.accept(frames: wireClose(4401)),
        .status(401),
    ])
    private func authRequired(step: WireTransport.Step) async {
        let server = WireServer([step])
        let events = await wireCollect(wireClient(server))
        #expect(events == [.closed(code: 4401, action: .authRequired)])
        #expect(server.transports.count == 1)
    }

    @Test("close 4403 ends the stream as forbidden")
    func forbiddenClose() async {
        let step = WireTransport.Step.accept(frames: wireClose(4403))
        let server = WireServer([step, step])
        let events = await wireCollect(wireClient(server), reconnects: 1)
        #expect(events == [.closed(code: 4403, action: .forbidden)])
        #expect(server.transports.count == 1)
    }

    @Test("a handler that rejects the data gets a new socket, further apart each time")
    func rejectedData() async {
        struct Bad: Error {}
        let opened = Count()
        let delays = Delays()
        let live = mse { _, _, _ in
            opened.add()
            return Source([(0, media)])
        }
        let task = Task {
            await live.run { event in
                if case let .reconnecting(_, delay) = event {
                    delays.add(delay)
                    if delays.values.count == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                }
                if case .fragment = event { throw Bad() }
            }
        }
        await task.value
        #expect(delays.values == [.milliseconds(250), .milliseconds(500), .seconds(1)])
        #expect(opened.value == 3)
    }
}

private final class Delays: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Duration] = []
    var values: [Duration] { lock.withLock { list } }
    func add(_ d: Duration) { lock.withLock { list.append(d) } }
}

@Suite("MSEClient: write deadlines and framing (M2, lows)")
struct MSEWireStrictnessTests {
    @Test("a first message that never leaves reconnects")
    func hungSendText() async {
        let live = mse { _, _, _ in HungSendText() }
        #expect(await wireCollect(live) == [.reconnecting(attempt: 0, delay: .milliseconds(250))])
    }

    @Test("a close frame that never leaves still releases the socket")
    func hungClose() async {
        let server = WireServer([.hungSend(0x88)])
        let clock = ContinuousClock()
        let start = clock.now
        _ = await wireCollect(wireClient(server, stall: .milliseconds(50)))
        // Without the deadline the close frame hangs for an hour.
        #expect(start.duration(to: clock.now) < .seconds(60))
        #expect(server.transports[0].state == .cancelled)
    }

    @Test("a protocol violation is answered with close 1002", arguments: [
        wireFrame(0x2, Data([1]), fin: false) + wireFrame(0x2, Data([2])),
        wireFrame(0x2, Data([1]), fin: false) + wireFrame(0x1, Data([2])),
        wireFrame(0x9, Data([1]), fin: false),
        wireFrame(0x9, Data(count: 126)),
        wireFrame(0x0, Data([1])),
    ])
    func violations(frames: Data) async {
        let server = WireServer([.accept(frames: frames)])
        let events = await wireCollect(wireClient(server))
        #expect(events == [
            .closed(code: 1002, action: .reconnect),
            .reconnecting(attempt: 0, delay: .milliseconds(250)),
        ])
        // The close frame's payload is masked: byte 0 is the opcode, bytes 2..<6 the key.
        let close = [UInt8](server.transports[0].sent.last!)
        #expect(close[0] == 0x88)
        #expect([close[6] ^ close[2], close[7] ^ close[3]] == [0x03, 0xEA])
    }

    @Test("the default opener keeps to the configured message size")
    func maximumMessageSize() async {
        let server = WireServer([.accept(frames: wireFrame(0x2, Data(count: 1025)))])
        let live = MSEClient(
            connection: server.connection,
            config: MSEClientConfig(streamName: "t1_sub", maximumMessageSize: 1024),
            sleeper: { _ in }
        )
        #expect(await wireCollect(live) == [.reconnecting(attempt: 0, delay: .milliseconds(250))])
    }
}

@Suite("FMP4: caps (C2)")
struct FMP4CapTests {
    /// One `moof` of `runs` truns, each of `count` samples of `size` bytes from the start of the payload.
    private func fragment(runs: Int, count: Int, size: Int = 1, offsets: Bool = false, payload: Int) -> Data {
        func moof(_ offset: Int) -> Data {
            let tfhd = box("tfhd", be32(0x02_0030) + be32(1) + be32(UInt32(size)) + be32(0))
            var trun = be32(offsets ? 1 : 0) + be32(UInt32(count))
            if offsets { trun += be32(UInt32(offset)) }
            return box("moof", box("traf", (0..<runs).reduce(tfhd) { out, _ in out + box("trun", trun) }))
        }
        return moof(moof(0).count + 8) + box("mdat", Data(count: payload))
    }

    private func demuxer() throws -> FMP4Demuxer {
        var demux = FMP4Demuxer()
        _ = try demux.push(moov())
        return demux
    }

    @Test("1024 samples in a push, not 1025, however the runs are split", arguments: [(1, 1025), (2, 513)])
    func sampleCap(runs: Int, count: Int) throws {
        var demux = try demuxer()
        #expect(try demux.push(fragment(runs: 1, count: 1024, payload: 1024)).count == 1024)
        #expect(throws: FMP4DemuxError.malformedBox("too many samples in one push")) {
            _ = try demux.push(fragment(runs: runs, count: count, payload: 2048))
        }
    }

    @Test("fragments in one push share the sample budget", arguments: [(512, 512, true), (512, 513, false)])
    func sharedSampleBudget(first: Int, second: Int, fits: Bool) throws {
        var demux = try demuxer()
        let both = fragment(runs: 1, count: first, payload: first) + fragment(runs: 1, count: second, payload: second)
        if fits {
            #expect(try demux.push(both).count == 1024)
            // The budget is per push, so the next one starts again.
            #expect(try demux.push(both).count == 1024)
        } else {
            #expect(throws: FMP4DemuxError.malformedBox("too many samples in one push")) { _ = try demux.push(both) }
        }
    }

    @Test("1 MiB of full fragments is refused")
    func manyFragments() throws {
        var demux = try demuxer()
        let one = fragment(runs: 1, count: 1024, payload: 1024)
        var message = Data()
        while message.count + one.count <= 1 << 20 { message += one }
        // Over both caps; the box cap is met first.
        #expect(throws: FMP4DemuxError.self) { _ = try demux.push(message) }
    }

    @Test("samples dropped before the first keyframe count against the budget")
    func droppedSamplesCount() throws {
        var demux = try demuxer()
        let tfhd = box("tfhd", be32(0x02_0030) + be32(1) + be32(1) + be32(0x0001_0000))
        let inter = box("moof", box("traf", tfhd + box("trun", be32(0) + be32(1024)))) + box("mdat", Data(count: 1024))
        #expect(try demux.push(inter).isEmpty)
        #expect(throws: FMP4DemuxError.malformedBox("too many samples in one push")) {
            _ = try demux.push(inter + fragment(runs: 1, count: 1, payload: 1))
        }
    }

    private func free(_ count: Int) -> Data {
        (0..<count).reduce(into: Data()) { out, _ in out += box("free") }
    }

    @Test("a push frames at most 1024 top-level boxes")
    func topLevelBoxCap() throws {
        var buffer = BoxBuffer()
        // The start of one more box is not a box yet.
        #expect(try buffer.push(free(1024) + be32(8)).count == 1024)
        #expect(try buffer.push(Data("free".utf8)).count == 1)
        #expect(throws: FMP4DemuxError.malformedBox("too many boxes in one push")) { _ = try buffer.push(free(1025)) }
    }

    @Test("a moof and its mdat count as two and are never split", arguments: [(1022, true), (1023, false)])
    func pairAtTheCap(before: Int, fits: Bool) throws {
        var buffer = BoxBuffer()
        let input = free(before) + box("moof") + box("mdat")
        if fits {
            #expect(try buffer.push(input).count == 1024)
        } else {
            #expect(throws: FMP4DemuxError.malformedBox("too many boxes in one push")) { _ = try buffer.push(input) }
        }
    }

    @Test("a container holds at most 1024 child boxes", arguments: [(1023, true), (1024, false)])
    func childBoxCap(extra: Int, fits: Bool) throws {
        var demux = FMP4Demuxer()
        let plain = moov()
        // The same moov with `extra` children beside its trak.
        let padded = box("moov", free(extra) + plain.dropFirst(8))
        if fits {
            #expect(try demux.push(padded).count == 1)
        } else {
            #expect(throws: FMP4DemuxError.malformedBox("too many child boxes")) { _ = try demux.push(padded) }
        }
    }

    @Test("runs that overlap cannot copy more than the mdat holds")
    func overlappingRuns() throws {
        var demux = try demuxer()
        #expect(throws: FMP4DemuxError.malformedBox("samples exceed mdat payload")) {
            _ = try demux.push(fragment(runs: 2, count: 1, size: 100, offsets: true, payload: 100))
        }
        #expect(try demux.push(fragment(runs: 1, count: 1, size: 100, offsets: true, payload: 100)).count == 1)
    }

    @Test("a timescale must fit CMTime", arguments: [UInt32(0), 0x8000_0000, .max])
    func timescale(bad: UInt32) throws {
        var demux = FMP4Demuxer()
        #expect(throws: FMP4DemuxError.malformedBox("invalid timescale")) {
            _ = try demux.push(moov(timescale: bad))
        }
        _ = try demux.push(moov(timescale: 0x7FFF_FFFF))
        #expect(demux.currentConfig?.timescale == 0x7FFF_FFFF)
    }
}
