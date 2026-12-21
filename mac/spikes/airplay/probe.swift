// Throw-away U-94 AirPlay discovery probe (D-19, AC-946).
// Probes public macOS 26 APIs for AirPlay routing, sample-buffer rendering,
// HDCP/protection state, route detection, and NSScreen enumeration.
// Uses no real footage and makes no off-LAN network requests.

import AppKit
import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import Foundation

@main
struct AirPlayProbe {
    @MainActor
    static func main() {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        print("macOS runtime: \(osVersion)")

        // Q1: AVRoutePickerView + AVSampleBufferDisplayLayer / AVSampleBufferRenderSynchronizer
        let picker = AVRoutePickerView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        let displayLayer = AVSampleBufferDisplayLayer()
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let videoRenderer = displayLayer.sampleBufferRenderer
        synchronizer.addRenderer(videoRenderer)

        print("Q1 AVRoutePickerView created: \(type(of: picker)), player is nil: \(picker.player == nil)")
        print("Q1 AVRoutePickerView.player type: \(AVPlayer?.self) (no AVSampleBuffer* routing property on macOS)")
        print("Q1 AVSampleBufferDisplayLayer.sampleBufferRenderer attached to AVSampleBufferRenderSynchronizer: true")
        print("Q1 AVSampleBufferRenderSynchronizer.rate: \(synchronizer.rate)")

        // Q2: NSScreen enumeration (API used by M-030 to target an extended display)
        let screens = NSScreen.screens
        print("Q2 NSScreen.screens count: \(screens.count)")
        for (index, screen) in screens.enumerated() {
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            let isBuiltin = num != 0 ? CGDisplayIsBuiltin(num) != 0 : false
            let isOnline = num != 0 ? CGDisplayIsOnline(num) != 0 : false
            let frame = screen.frame
            print(
                "Q2 screen[\(index)]: name=\"\(screen.localizedName)\" "
                + "displayID=\(num) builtin=\(isBuiltin) online=\(isOnline) "
                + "frame=\(Int(frame.origin.x)),\(Int(frame.origin.y)) \(Int(frame.width))x\(Int(frame.height)) "
                + "scale=\(screen.backingScaleFactor)"
            )
        }

        // Q3: AVRouteDetector availability (system-mediated AirPlay route detection)
        let detector = AVRouteDetector()
        print("Q3 AVRouteDetector created: \(type(of: detector)), default isRouteDetectionEnabled=\(detector.isRouteDetectionEnabled)")
        detector.isRouteDetectionEnabled = true
        print("Q3 AVRouteDetector multipleRoutesDetected (immediate snapshot, no wait): \(detector.multipleRoutesDetected)")
        detector.isRouteDetectionEnabled = false

        // Q4: HDCP / external protection state for non-protected synthetic sample-buffer layer
        let obscured = displayLayer.isOutputObscuredDueToInsufficientExternalProtection
        print("Q4 AVSampleBufferDisplayLayer.isOutputObscuredDueToInsufficientExternalProtection (unprotected): \(obscured)")

        // Q5: Check runtime presence of any Google Cast class
        let castClasses = [
            "GCKCastContext",
            "GCKDeviceManager",
            "GCKSessionManager",
            "CastContext",
        ]
        let foundCast = castClasses.filter { NSClassFromString($0) != nil }
        print("Q5 native Cast classes found at runtime: \(foundCast.isEmpty ? "none" : foundCast.joined(separator: ", "))")

        synchronizer.removeRenderer(videoRenderer, at: .invalid, completionHandler: nil)
    }
}
