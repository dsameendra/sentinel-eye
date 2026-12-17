// Presenting decoded pictures: an AVSampleBufferDisplayLayer per pane, fed with `DisplayImmediately` buffers so the
// layer never chooses what is on screen: the master clock does, one enqueue per change of frame. The 2x2 SwiftUI
// grid just hosts the four layers.
import AVFoundation
import AppKit
import CoreImage
import CoreVideo
import PlaybackCore
import SwiftUI

final class PaneDisplay {
    let layer = AVSampleBufferDisplayLayer()
    private var desc: CMVideoFormatDescription?
    private(set) var lastPB: CVPixelBuffer?
    private(set) var enqueued = 0

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func show(_ pb: CVPixelBuffer) {
        lastPB = pb
        if desc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(desc!, imageBuffer: pb) {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &desc)
        }
        guard let desc else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let sb else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let r = layer.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(sb)
        enqueued += 1
    }
}

final class LayerHostView: NSView {
    let host: CALayer
    init(layer l: CALayer) {
        host = l
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(l)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); host.frame = bounds }
}

struct PaneLayerView: NSViewRepresentable {
    let display: PaneDisplay
    func makeNSView(context: Context) -> LayerHostView { LayerHostView(layer: display.layer) }
    func updateNSView(_ v: LayerHostView, context: Context) {}
}

struct ContentView: View {
    @ObservedObject var model: PlaybackModel
    var body: some View {
        VStack(spacing: 4) {
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                ForEach(0..<2, id: \.self) { r in
                    GridRow {
                        ForEach(0..<2, id: \.self) { c in
                            let i = r * 2 + c
                            ZStack(alignment: .topLeading) {
                                PaneLayerView(display: model.displays[i])
                                Text(model.hud[i]).font(.system(.caption, design: .monospaced)).padding(4)
                                    .background(.black.opacity(0.6)).foregroundStyle(.white)
                            }.aspectRatio(16.0 / 9.0, contentMode: .fit)
                        }
                    }
                }
            }
            HStack {
                Button(model.playing ? "Pause" : "Play") { model.togglePlay() }
                Button("-10 s") { model.seekTo(model.clock.time() - 10) }
                Button("+10 s") { model.seekTo(model.clock.time() + 10) }
                Button("Step -") { Task { await model.stepFrame(-1) } }
                Button("Step +") { Task { await model.stepFrame(1) } }
                // The web's eight speeds; those above maxSpeedFor(panes) are disabled (the recorder's budget of 16 streams).
                Menu("Speed \(model.speedLabel)x") {
                    ForEach(niceSpeeds, id: \.self) { sp in
                        Button("\(sp)x") { model.setSpeed(sp) }.disabled(Double(sp)! > Double(maxSpeedFor(4))!)
                    }
                }.frame(width: 140)
                Text(model.status).font(.system(.body, design: .monospaced))
                Spacer()
            }.padding(6)
        }.padding(4).frame(minWidth: 960, minHeight: 600)
    }
}

/// Composite of the four pictures actually on screen (the last buffer each pane presented) with a caption per
/// pane: the "screenshot" that does not depend on Screen Recording permission.
func compositeSnapshot(displays: [PaneDisplay], captions: [String], to path: String) {
    let w = 960, h = 540
    let ctx = CIContext()
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w * 2, pixelsHigh: h * 2, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.black.setFill(); NSRect(x: 0, y: 0, width: w * 2, height: h * 2).fill()
    for (i, d) in displays.enumerated() {
        let x = (i % 2) * w, y = (1 - i / 2) * h
        if let pb = d.lastPB, let cg = ctx.createCGImage(CIImage(cvPixelBuffer: pb), from: CIImage(cvPixelBuffer: pb).extent) {
            NSImage(cgImage: cg, size: NSSize(width: w, height: h)).draw(in: NSRect(x: x, y: y, width: w, height: h))
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 22, weight: .bold), .foregroundColor: NSColor.yellow, .backgroundColor: NSColor.black]
        NSString(string: captions[i]).draw(at: NSPoint(x: x + 8, y: y + h - 34), withAttributes: attrs)
    }
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
