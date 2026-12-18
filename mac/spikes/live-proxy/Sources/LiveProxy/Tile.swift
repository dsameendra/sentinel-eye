/// One live tile: WebSocket (go2rtc MSE protocol, through the backend's /ws proxy or straight at go2rtc) ->
/// fMP4 demux -> (VTDecompressionSession | direct layer) -> AVSampleBufferDisplayLayer, with reconnect.
/// Decode/display code is spike 1's, so any difference in the numbers comes from the transport.
import AppKit
import AVFoundation
import CoreMedia
import VideoToolbox
import Foundation

enum DecodeMode: String { case layer, vtHW = "vt-hw", vtSW = "vt-sw" }

final class TileStats: @unchecked Sendable {
    let lock = NSLock()
    var rxFrames = 0, decoded = 0, displayed = 0, dropped = 0, decodeErrors = 0, reconnects = 0, wsMessages = 0, wsBytes = 0
    var pipelineMs: [Double] = []     // WS message received -> sample enqueued on the display layer (decode included)
    var ttffMs: [Double] = []         // socket open -> first frame enqueued, per (re)connect
    var gapMs: [Double] = []          // wall-clock gap between consecutive displayed frames
    var usingHW = "n/a", codec = "", dim = ""
    var lastDisplay: UInt64 = 0
    var arrivals: [(size: Int, t: Double)] = []   // fragment sizes + arrival times, for the A/B latency comparison
    func with(_ f: () -> Void) { lock.lock(); f(); lock.unlock() }
}

final class Tile: @unchecked Sendable {
    let id: Int
    let request: URLRequest
    let mode: DecodeMode
    let layer = AVSampleBufferDisplayLayer()
    nonisolated(unsafe) let renderer: AVSampleBufferVideoRenderer   // documented as safe to enqueue from any thread
    let stats = TileStats()
    let queue: DispatchQueue
    var onEvent: (@Sendable (String) -> Void)?
    var recordArrivals = false

    var lastImage: CVPixelBuffer?
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var track: VideoTrack?
    private var buffer = BoxBuffer()
    private var vt: VTDecompressionSession?
    private var haveKey = false, stopped = false, gotFrame = false
    private var backoff = 0.25
    private var connectedAt: UInt64 = 0
    private var lastRx = DispatchTime.now().uptimeNanoseconds
    private var watchdog: DispatchSourceTimer?
    private var generation = 0

    init(id: Int, request: URLRequest, mode: DecodeMode) {
        self.id = id; self.request = request; self.mode = mode
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
        queue = DispatchQueue(label: "tile.\(id)", qos: .userInteractive)
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start() {
        queue.async { self.connect() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self, !self.stopped, self.task != nil else { return }
            if DispatchTime.now().uptimeNanoseconds - self.lastRx > 2_000_000_000 { self.teardown("no data 2s") }
        }
        t.resume(); watchdog = t
    }

    func stop() { queue.async { self.stopped = true; self.teardown("stop", retry: false) } }

    private func connect() {
        guard !stopped else { return }
        haveKey = false; gotFrame = false; track = nil; buffer = BoxBuffer()
        connectedAt = DispatchTime.now().uptimeNanoseconds; lastRx = connectedAt
        generation += 1
        let gen = generation
        let t = session.webSocketTask(with: request)
        t.maximumMessageSize = 64 << 20          // a 1080p H.265 keyframe fragment is ~50 KB here, a real one can be MBs
        task = t
        t.resume()
        // go2rtc waits for the client's codec offer; it answers {"type":"mse","value":"video/mp4; codecs=..."} and then binary.
        let offer = #"{"type":"mse","value":"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"}"#
        t.send(.string(offer)) { [weak self] err in
            if let err { self?.queue.async { self?.teardown("send: \(err.localizedDescription)") } }
        }
        receive(t, gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            let now = DispatchTime.now().uptimeNanoseconds     // stamped before the hop to the tile queue
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation, !self.stopped else { return }
                switch result {
                case .failure(let e): self.teardown("ws: \(e.localizedDescription)")
                case .success(let m):
                    self.lastRx = now
                    switch m {
                    case .string: break                                   // the codec-confirmation JSON
                    case .data(let d): self.onBinary(d, receivedAt: now)
                    @unknown default: break
                    }
                    self.receive(t, gen)
                }
            }
        }
    }

    private func teardown(_ why: String, retry: Bool = true) {
        guard task != nil || !retry else { return }
        task?.cancel(with: .goingAway, reason: nil); task = nil
        generation += 1
        if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }
        guard retry, !stopped else { return }
        stats.with { stats.reconnects += 1 }
        onEvent?("tile=\(id) lost (\(why)) epoch=\(Date().timeIntervalSince1970)")
        let delay = backoff; backoff = min(backoff * 2, 1.0)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func onBinary(_ d: Data, receivedAt: UInt64) {
        stats.with { stats.wsMessages += 1; stats.wsBytes += d.count
            if recordArrivals { stats.arrivals.append((d.count, Double(receivedAt) / 1e9)) } }
        buffer.append(d)
        let chunk = buffer.takeComplete()
        guard !chunk.isEmpty else { return }
        do {
            if track == nil {
                let top = boxes(in: chunk, 0..<chunk.count)
                if top.contains(where: { $0.type == "moov" }) {
                    let tr = try InitSegment.parse(chunk)
                    track = tr
                    if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }
                    stats.with { stats.codec = tr.hevc ? "H265" : "H264"; stats.dim = "\(tr.width)x\(tr.height)" }
                }
                // anything after moov in the same chunk is handled below
            }
            guard let tr = track else { return }
            let samples = try Fragment.parse(chunk, track: tr)
            for s in samples { handle(s, tr, receivedAt) }
        } catch {
            onEvent?("tile=\(id) parse error \(error)")
            teardown("parse \(error)")
        }
    }

    private func handle(_ s: Sample, _ tr: VideoTrack, _ receivedAt: UInt64) {
        stats.with { stats.rxFrames += 1 }
        if !haveKey { if !s.sync { return }; haveKey = true }
        guard let sb = makeSample(s, tr.format) else { return }
        switch mode {
        case .layer: display(sb, receivedAt)
        case .vtHW, .vtSW: decode(sb, tr.format, receivedAt)
        }
    }

    private func makeSample(_ s: Sample, _ fmt: CMVideoFormatDescription) -> CMSampleBuffer? {
        let data = s.data
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &bb) == noErr, let bb else { return nil }
        guard data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count) }) == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: s.duration, presentationTimeStamp: s.pts, decodeTimeStamp: s.dts)
        var size = data.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        markImmediate(sb, s.sync)
        return sb
    }

    private func markImmediate(_ sb: CMSampleBuffer, _ key: Bool) {
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !key { CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()) }
        }
    }

    private func noteDisplayed(_ receivedAt: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let ms = Double(now - receivedAt) / 1e6
        stats.with {
            stats.displayed += 1; stats.pipelineMs.append(ms)
            if stats.lastDisplay != 0 { stats.gapMs.append(Double(now - stats.lastDisplay) / 1e6) }
            stats.lastDisplay = now
        }
        let first: Bool = stats.lock.withLock { let f = !gotFrame; gotFrame = true; if f { backoff = 0.25 }; return f }
        if first {
            let t = Double(now - connectedAt) / 1e6
            stats.with { stats.ttffMs.append(t) }
            onEvent?("tile=\(id) frame ttff=\(Int(t))ms epoch=\(Date().timeIntervalSince1970)")
        }
    }

    private func display(_ sb: CMSampleBuffer, _ receivedAt: UInt64) {
        if renderer.status == .failed { renderer.flush(); haveKey = false; stats.with { stats.decodeErrors += 1 }; return }
        guard renderer.isReadyForMoreMediaData else { stats.with { stats.dropped += 1 }; return }
        renderer.enqueue(sb)
        stats.with { stats.decoded += 1 }
        noteDisplayed(receivedAt)
    }

    private func decode(_ sb: CMSampleBuffer, _ fmt: CMVideoFormatDescription, _ receivedAt: UInt64) {
        if vt == nil {
            let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: mode == .vtHW]
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            ]
            var s: VTDecompressionSession?
            let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
            guard st == noErr, let s else { stats.with { stats.decodeErrors += 1; stats.usingHW = "create failed \(st)" }; return }
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            var hw: CFTypeRef?
            VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &hw)
            let isHW = (hw as? Bool) ?? ((hw as? NSNumber)?.boolValue ?? false)
            stats.with { stats.usingHW = isHW ? "hardware" : "software" }
            vt = s
        }
        guard let s = vt else { return }
        let st = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
            guard let self else { return }
            guard status == noErr, let image else { self.stats.with { self.stats.decodeErrors += 1 }; return }
            self.stats.with { self.stats.decoded += 1 }
            var df: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &df)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var out: CMSampleBuffer?
            guard let df, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: df, sampleTiming: &timing, sampleBufferOut: &out) == noErr, let out else { return }
            self.markImmediate(out, true)
            self.stats.with { self.lastImage = image }
            if self.renderer.status == .failed { self.renderer.flush() }
            guard self.renderer.isReadyForMoreMediaData else { self.stats.with { self.stats.dropped += 1 }; return }
            self.renderer.enqueue(out)
            self.noteDisplayed(receivedAt)
        }
        if st != noErr { stats.with { stats.decodeErrors += 1 }; if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }; haveKey = false }
    }
}
