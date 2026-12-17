/// One live tile: RTSP -> depacketize -> (VTDecompressionSession | direct layer) -> AVSampleBufferDisplayLayer,
/// with automatic reconnect.
import AppKit
import AVFoundation
import CoreMedia
import VideoToolbox
import Foundation

enum DecodeMode: String { case layer, vtHW = "vt-hw", vtSW = "vt-sw" }

final class TileStats: @unchecked Sendable {
    let lock = NSLock()
    var rxAU = 0, decoded = 0, displayed = 0, dropped = 0, decodeErrors = 0, reconnects = 0, lost = 0
    var pipelineMs: [Double] = []     // AU complete -> enqueued on display layer
    var arrivalOffsets: [Double] = [] // wall arrival - RTP clock (s), normalised later
    var usingHW: String = "n/a"
    var codec = ""
    var dim = ""
    func with(_ f: () -> Void) { lock.lock(); f(); lock.unlock() }
}

final class Tile: @unchecked Sendable {
    let id: Int
    let url: URL
    let mode: DecodeMode
    let layer = AVSampleBufferDisplayLayer()
    let stats = TileStats()
    let queue: DispatchQueue
    var onEvent: ((String) -> Void)?

    var lastImage: CVPixelBuffer?
    private var rtsp: RTSPSession?
    private var depack: Depacketizer?
    private var hevc = false
    private var params: [UInt8: Data] = [:]    // nal type -> bytes
    private var fmt: CMVideoFormatDescription?
    private var vt: VTDecompressionSession?
    private var haveKey = false
    private var stopped = false
    private var backoff = 0.25
    private var firstRTP: (wall: Double, ts: UInt32)?
    private var gotFrameSinceConnect = false
    private var watchdog: DispatchSourceTimer?
    private var lastRx = DispatchTime.now().uptimeNanoseconds

    init(id: Int, url: URL, mode: DecodeMode) {
        self.id = id; self.url = url; self.mode = mode
        queue = DispatchQueue(label: "tile.\(id)", qos: .userInteractive)
        layer.videoGravity = .resizeAspect
        layer.preventsCapture = false
        layer.backgroundColor = NSColor.black.cgColor
    }

    func start() {
        queue.async { self.connect() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self, !self.stopped, self.rtsp != nil else { return }
            if DispatchTime.now().uptimeNanoseconds - self.lastRx > 2_000_000_000 { self.teardown("no data 2s") }
        }
        t.resume(); watchdog = t
    }

    func stop() { queue.async { self.stopped = true; self.teardown("stop", retry: false) } }

    private func connect() {
        guard !stopped else { return }
        haveKey = false; firstRTP = nil; gotFrameSinceConnect = false
        lastRx = DispatchTime.now().uptimeNanoseconds
        let s = RTSPSession(url: url, queue: queue)
        rtsp = s
        s.onSDP = { [weak self] sdp in
            guard let self else { return }
            self.hevc = sdp.codec == "H265"
            self.stats.with { self.stats.codec = sdp.codec }
            let d = Depacketizer(hevc: self.hevc)
            d.onAU = { [weak self] au in self?.handle(au) }
            self.depack = d
            for p in sdp.paramSets { self.noteParam(p) }
        }
        s.onRTP = { [weak self] p in
            guard let self else { return }
            self.lastRx = DispatchTime.now().uptimeNanoseconds
            if self.firstRTP == nil { self.firstRTP = (Double(self.lastRx) / 1e9, p.timestamp) }
            self.depack?.push(p)
        }
        s.onClosed = { [weak self] why in self?.teardown(why) }
        s.start()
    }

    private func teardown(_ why: String, retry: Bool = true) {
        guard rtsp != nil || !retry else { return }
        let r = rtsp; rtsp = nil
        r?.onClosed = nil; r?.close(why)
        if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }
        guard retry, !stopped else { return }
        stats.with { stats.reconnects += 1 }
        onEvent?("tile=\(id) lost (\(why)) epoch=\(Date().timeIntervalSince1970)")
        let delay = backoff
        backoff = min(backoff * 2, 1.0)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func nalType(_ n: Data) -> UInt8 { hevc ? (n[n.startIndex] >> 1) & 0x3f : n[n.startIndex] & 0x1f }

    private func noteParam(_ n: Data) {
        guard !n.isEmpty else { return }
        let t = nalType(n)
        let isParam = hevc ? (32...34).contains(t) : (t == 7 || t == 8)
        guard isParam else { return }
        if params[t] == n { return }
        params[t] = n
        rebuildFormat()
    }

    private func rebuildFormat() {
        var sets: [Data] = []
        if hevc { guard let v = params[32], let s = params[33], let p = params[34] else { return }; sets = [v, s, p] }
        else { guard let s = params[7], let p = params[8] else { return }; sets = [s, p] }
        var out: CMFormatDescription?
        let st: OSStatus = withParamPointers(sets) { ptrs, sizes in
            hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
                 : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
        }
        guard st == noErr, let out else { return }
        fmt = out
        if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }
        let dims = CMVideoFormatDescriptionGetDimensions(out)
        stats.with { stats.dim = "\(dims.width)x\(dims.height)" }
    }

    private func withParamPointers(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> OSStatus) -> OSStatus {
        let owned = sets.map { Array($0) }
        var ptrs: [UnsafePointer<UInt8>] = []
        var st: OSStatus = -1
        func rec(_ i: Int) {
            if i == owned.count { st = body(ptrs, owned.map { $0.count }); return }
            owned[i].withUnsafeBufferPointer { bp in ptrs.append(bp.baseAddress!); rec(i + 1) }
        }
        rec(0)
        return st
    }

    private func handle(_ au: AccessUnit) {
        stats.with { stats.rxAU += 1; stats.lost = depack?.lostPackets ?? 0 }
        let wall = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        if let f = firstRTP { let off = wall - Double(au.rtpTimestamp &- f.ts) / 90000.0; stats.with { stats.arrivalOffsets.append(off - f.wall) } }
        var vcl: [Data] = []
        var key = false
        for n in au.nals {
            guard !n.isEmpty else { continue }
            let t = nalType(n)
            if hevc {
                if (32...34).contains(t) { noteParam(n); continue }
                if t == 35 || t == 39 || t == 40 { continue }       // AUD, SEI
                if (16...21).contains(t) { key = true }
            } else {
                if t == 7 || t == 8 { noteParam(n); continue }
                if t == 9 || t == 6 { continue }
                if t == 5 { key = true }
            }
            vcl.append(n)
        }
        guard !vcl.isEmpty, let fmt else { return }
        if !haveKey { if !key { return }; haveKey = true }
        var avcc = Data()
        for n in vcl { var l = UInt32(n.count).bigEndian; withUnsafeBytes(of: &l) { avcc.append(contentsOf: $0) }; avcc.append(n) }
        guard let sb = makeSample(avcc, fmt, au.rtpTimestamp, key) else { return }
        switch mode {
        case .layer: display(sb, au.completedAt)
        case .vtHW, .vtSW: decode(sb, fmt, au.completedAt)
        }
    }

    private func makeSample(_ data: Data, _ fmt: CMVideoFormatDescription, _ ts: UInt32, _ key: Bool) -> CMSampleBuffer? {
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &bb) == noErr, let bb else { return nil }
        guard data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count) }) == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(ts), timescale: 90000), decodeTimeStamp: .invalid)
        var size = data.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        markImmediate(sb, key)
        return sb
    }

    private func markImmediate(_ sb: CMSampleBuffer, _ key: Bool) {
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !key { CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()) }
        }
    }

    private func display(_ sb: CMSampleBuffer, _ completedAt: UInt64) {
        if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush(); haveKey = false; stats.with { stats.decodeErrors += 1 }; return }
        guard layer.sampleBufferRenderer.isReadyForMoreMediaData else { stats.with { stats.dropped += 1 }; return }
        layer.sampleBufferRenderer.enqueue(sb)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - completedAt) / 1e6
        stats.with { stats.decoded += 1; stats.displayed += 1; stats.pipelineMs.append(ms) }
        noteFirstFrame()
    }

    private func noteFirstFrame() {
        if !gotFrameSinceConnect {
            gotFrameSinceConnect = true; backoff = 0.25
            onEvent?("tile=\(id) frame epoch=\(Date().timeIntervalSince1970)")
        }
    }

    private func decode(_ sb: CMSampleBuffer, _ fmt: CMVideoFormatDescription, _ completedAt: UInt64) {
        if vt == nil {
            let spec: [CFString: Any] = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: mode == .vtHW,
            ]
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
            self.stats.lock.lock(); self.lastImage = image; self.stats.lock.unlock()
            if self.layer.sampleBufferRenderer.status == .failed { self.layer.sampleBufferRenderer.flush() }
            guard self.layer.sampleBufferRenderer.isReadyForMoreMediaData else { self.stats.with { self.stats.dropped += 1 }; return }
            self.layer.sampleBufferRenderer.enqueue(out)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - completedAt) / 1e6
            self.stats.with { self.stats.displayed += 1; self.stats.pipelineMs.append(ms) }
            self.queue.async { self.noteFirstFrame() }
        }
        if st != noErr { stats.with { stats.decodeErrors += 1 }; if let v = vt { VTDecompressionSessionInvalidate(v); vt = nil }; haveKey = false }
    }
}
