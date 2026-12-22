// U-31 / AC-301 / AC-029 / AC-026: the real MSEClient (production opener, real NWConnection) against the synthetic rig.
//
// Run only by tools/mac_it_live_mse.py, which starts the rig and sets SENTINEL_IT_MSE_MODE; a plain `swift test` skips
// it. The script does not trust this process's exit code (`--filter` that matches nothing also exits 0): it requires the
// JSON result written to SENTINEL_IT_MSE_OUT and checks it against what the backend and the relay observed.
//
//   direct    live t1_sub and t1_main through VerifiedConnection, demuxed and decoded in software
//   captured  the /ws bytes of a backend started WITHOUT the secret, through the same demuxer and decoder
//   relay     the client pointed at a byte-forwarding relay with a cookie to lose: must end in .failed
//
// Public API only.

import CoreMedia
import CoreVideo
import Foundation
import SentinelCore
import Testing
import VideoToolbox

private let rigEnv = ProcessInfo.processInfo.environment
private let wantedSamples = 20

private struct StreamResult: Codable {
    var stream: String
    var connected = false
    var fragments = 0
    var codec = ""
    var sampleEntry = ""
    var configRecord = ""
    var preferSoftwareDecode = false
    var width = 0
    var height = 0
    var samples = 0
    var firstSampleIsKeyframe = false
    var decoded = 0
    var decodedWidth = 0
    var decodedHeight = 0
    var decodeErrors: [Int32] = []
    var failure: String?
    var serverErrors: [String] = []
    var stalls = 0
    var reconnects = 0
    var timedOut = false
}

private struct RigResult: Codable {
    var mode: String
    var streams: [StreamResult]
}

private final class DecodeTally: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var width = 0
    private var height = 0
    private var errors: [Int32] = []

    func record(_ status: OSStatus, _ image: CVImageBuffer?) {
        lock.withLock {
            guard status == noErr, let image else {
                errors.append(status)
                return
            }
            frames += 1
            width = CVPixelBufferGetWidth(image)
            height = CVPixelBufferGetHeight(image)
        }
    }

    func copy(into result: inout StreamResult) {
        lock.withLock {
            result.decoded = frames
            result.decodedWidth = width
            result.decodedHeight = height
            result.decodeErrors = errors
        }
    }
}

/// FMP4Demuxer followed by a software VTDecompressionSession (D-02).
private struct Pipeline {
    private var demuxer = FMP4Demuxer()
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private let tally = DecodeTally()
    private(set) var result: StreamResult

    init(stream: String) {
        result = StreamResult(stream: stream)
    }

    mutating func push(_ data: Data) throws {
        result.fragments += 1
        for event in try demuxer.push(data) {
            switch event {
            case let .config(config):
                try configure(config)
            case let .sample(sample):
                if result.samples == 0 {
                    result.firstSampleIsKeyframe = sample.isKeyframe
                }
                result.samples += 1
                decode(sample)
            }
        }
    }

    mutating func finish() -> StreamResult {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        tally.copy(into: &result)
        return result
    }

    private mutating func configure(_ config: FMP4Config) throws {
        result.codec = config.codec.rawValue
        result.sampleEntry = config.sampleEntryType
        result.configRecord = config.configRecord.map { String(format: "%02x", $0) }.joined()
        result.preferSoftwareDecode = config.preferSoftwareDecode
        result.width = Int(config.width)
        result.height = Int(config.height)
        let description = try config.makeFormatDescription()
        format = description
        let software = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: description,
            decoderSpecification: software,
            imageBufferAttributes: nil,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        if status != noErr { tally.record(status, nil) }
        session = created
    }

    private func decode(_ sample: FMP4Sample) {
        guard let session, let format else {
            tally.record(kVTInvalidSessionErr, nil)
            return
        }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: sample.data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: sample.data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard status == noErr, let block else {
            tally.record(status, nil)
            return
        }
        status = sample.data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count
            )
        }
        let timescale = Int32(clamping: sample.timescale)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: Int64(sample.duration), timescale: timescale),
            presentationTimeStamp: CMTime(value: sample.pts, timescale: timescale),
            decodeTimeStamp: CMTime(value: sample.dts, timescale: timescale)
        )
        var size = sample.data.count
        var buffer: CMSampleBuffer?
        if status == noErr {
            status = CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer
            )
        }
        guard status == noErr, let buffer else {
            tally.record(status, nil)
            return
        }
        let tally = tally
        status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil
        ) { decodeStatus, _, image, _, _ in
            tally.record(decodeStatus, image)
        }
        if status != noErr { tally.record(status, nil) }
    }
}

private func liveStream(_ name: String, port: String, secret: String, cookie: String) async throws -> StreamResult {
    let connection = VerifiedConnection(port: try #require(.init(port)), secret: try AppSecret(secret))
    let client = MSEClient(connection: connection, config: MSEClientConfig(streamName: name, cookie: cookie))
    var pipeline = Pipeline(stream: name)
    var notes = StreamResult(stream: name)
    let deadline = Task {
        try await Task.sleep(for: .seconds(40))
        client.cancel()
        return true
    }
    for await event in client.events() {
        switch event {
        case .connected:
            notes.connected = true
        case let .fragment(data):
            try pipeline.push(data)
        case let .serverError(text):
            notes.serverErrors.append(text)
        case .stalled:
            notes.stalls += 1
        case .reconnecting:
            notes.reconnects += 1
        case let .failed(reason):
            notes.failure = reason
        case .closed:
            break
        }
        if pipeline.result.samples >= wantedSamples || notes.reconnects > 3 {
            break
        }
    }
    client.cancel()
    deadline.cancel()
    let timedOut = (try? await deadline.value) ?? false

    var result = pipeline.finish()
    result.connected = notes.connected
    result.serverErrors = notes.serverErrors
    result.stalls = notes.stalls
    result.reconnects = notes.reconnects
    result.failure = notes.failure
    result.timedOut = timedOut
    return result
}

/// A capture file is the server's binary messages, each prefixed with its 4-byte big-endian length.
private func capturedStream(_ name: String, path: String) throws -> StreamResult {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    var pipeline = Pipeline(stream: name)
    var offset = data.startIndex
    while offset + 4 <= data.endIndex {
        let length = data[offset ..< offset + 4].reduce(0) { $0 << 8 | Int($1) }
        offset += 4
        let end = try #require(offset + length <= data.endIndex ? offset + length : nil)
        try pipeline.push(Data(data[offset ..< end]))
        offset = end
    }
    return pipeline.finish()
}

@Suite("MSEClient: synthetic rig (AC-301, AC-029, AC-026)", .serialized)
struct MSEClientRigTests {
    @Test("driven by tools/mac_it_live_mse.py", .enabled(if: rigEnv["SENTINEL_IT_MSE_MODE"] != nil))
    func rig() async throws {
        let mode = try #require(rigEnv["SENTINEL_IT_MSE_MODE"])
        let out = try #require(rigEnv["SENTINEL_IT_MSE_OUT"])
        var streams: [StreamResult] = []
        if mode == "captured" {
            for name in ["t1_sub", "t1_main"] {
                let path = try #require(rigEnv["SENTINEL_IT_MSE_CAPTURE_\(name)"])
                streams.append(try capturedStream(name, path: path))
            }
        } else {
            let port = try #require(rigEnv["SENTINEL_IT_MSE_PORT"])
            let secret = try #require(rigEnv["SENTINEL_IT_MSE_SECRET"])
            let cookie = try #require(rigEnv["SENTINEL_IT_MSE_COOKIE"])
            for name in mode == "relay" ? ["t1_sub"] : ["t1_sub", "t1_main"] {
                streams.append(try await liveStream(name, port: port, secret: secret, cookie: cookie))
            }
        }
        try JSONEncoder().encode(RigResult(mode: mode, streams: streams)).write(to: URL(fileURLWithPath: out))
    }
}
