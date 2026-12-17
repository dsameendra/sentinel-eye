// The synthetic footage's index (written by tools/gen_footage.py): the ground truth the run is judged against.
// `oracle(ch, T)` is what a correct frame-locked pane must show at master time T, computed from the file and
// shared with nothing the client decoded; `barcode` reads the label burnt into the picture itself.
import CoreVideo
import Foundation
import PlaybackCore

let LABEL_EPOCH = 1_792_000_000.0

struct Footage {
    struct Chan { var name: String; var fps: Double; var codec: String; var labels: [Double]; var keys: [Double] }
    var chans: [String: Chan] = [:]

    init(dir: String) throws {
        for n in 1...4 {
            let name = "ch\(n)"
            let d = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(name).json"))
            let o = try JSONSerialization.jsonObject(with: d) as! [String: Any]
            let frames = o["frames"] as! [[Any]]
            let labels = frames.map { ($0[3] as! NSNumber).doubleValue }
            let keys = frames.filter { ($0[2] as? Bool) == true || ($0[2] as? NSNumber)?.boolValue == true }.map { ($0[3] as! NSNumber).doubleValue }
            chans[name] = Chan(name: name, fps: (o["fps"] as! NSNumber).doubleValue, codec: o["codec"] as! String, labels: labels, keys: keys)
        }
    }

    /// The label a pane must show at T (the web rule: newest <= T, else a first frame within GAP_S after T).
    func oracle(_ ch: String, _ T: Double) -> Double? {
        guard let c = chans[ch] else { return nil }
        let i = shownIndex(c.labels, T)
        return i >= 0 ? c.labels[i] : nil
    }
    /// The real spacing from the frame labelled `label` to the next one (label jitter makes it differ from 1/fps).
    func gapAfter(_ ch: String, _ label: Double) -> Double? {
        guard let c = chans[ch] else { return nil }
        let i = frameAt(c.labels, label)
        return i >= 0 && i + 1 < c.labels.count ? c.labels[i + 1] - c.labels[i] : nil
    }
    /// The largest real spacing between consecutive labels of a channel (nominal 1/fps plus label jitter).
    func maxGap(_ ch: String) -> Double {
        guard let l = chans[ch]?.labels, l.count > 1 else { return 0 }
        return (1..<l.count).map { l[$0] - l[$0 - 1] }.max()!
    }
    /// First and last instant every channel has footage.
    var common: (Double, Double) {
        (chans.values.map { $0.labels.first! }.max()!, chans.values.map { $0.labels.last! }.min()!)
    }
}

/// Reads the barcode burnt into a decoded 1080p picture: 2 bits channel, 32 bits ms since LABEL_EPOCH, white = 1.
/// Returns the label it carries, or nil when the strip isn't there (wrong size, unreadable).
func readBarcode(_ pb: CVPixelBuffer) -> (channel: Int, label: Double)? {
    guard CVPixelBufferGetWidth(pb) == 1920, CVPixelBufferGetHeight(pb) == 1080 else { return nil }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let row = base.advanced(by: 1020 * stride).assumingMemoryBound(to: UInt8.self)
    var bits: [Int] = []
    for k in 0..<34 {
        // average a few samples in the block's middle: a lone noisy pixel must not flip a bit
        var s = 0
        for dx in [-8, 0, 8] { s += Int(row[20 + k * 54 + 25 + dx]) }
        bits.append(s / 3 > 125 ? 1 : 0)
    }
    let chan = (bits[0] << 1 | bits[1]) + 1
    var ms: UInt64 = 0
    for b in bits[2...] { ms = (ms << 1) | UInt64(b) }
    return (chan, LABEL_EPOCH + Double(ms) / 1000)
}
