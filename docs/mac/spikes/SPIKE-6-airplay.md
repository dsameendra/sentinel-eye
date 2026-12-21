# Spike 6: AirPlay discovery spike (U-94, D-19)

Branch `mac/u94-airplay-spike`. Throw-away probe: [probe.swift](../../../mac/spikes/airplay/probe.swift).
Answers the five questions of **AC-946** (`docs/mac/SPEC.md` section 6.12) covering **M-043**, **M-044**, **NA-016**, and **D-19**.
No real footage was used and no off-LAN network requests were made.

## Environment

```text
ProductName:		macOS
ProductVersion:		27.3
BuildVersion:		26C62
Xcode 27.3
Build version 27C47
SDK: /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.3.sdk
swift-driver version: 1.168.6 Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)
Target: arm64-apple-macosx27.3.0
```

> **Note on host vs CI:** This host runs macOS 27.3 / Xcode 27.3 (Swift 6.4.4). CI `macos-26` runs Xcode 26.6 (Swift 6.3.3) with the macOS 26 SDK. The probe was compiled with `-target arm64-apple-macosx26.0 -swift-version 6 -strict-concurrency=complete` to stay strictly within macOS 26 / Swift 6 APIs.

## Summary of AC-946 Answers

| # | Question | Answer |
|---|---|---|
| Q1 | Does `AVSampleBufferDisplayLayer` / `AVSampleBufferVideoRenderer` routed through `AVRoutePickerView` plus `AVSampleBufferRenderSynchronizer` reach an AirPlay receiver on macOS 26? | **NO** |
| Q2 | Does an AirPlay extended display appear as an `NSScreen` that M-030 can target? | **not testable here (needs a receiver)** |
| Q3 | Local Network prompt and `NSBonjourServices` requirements on macOS 26. | **not testable here (needs a receiver)** |
| Q4 | Latency and HDCP behavior for surveillance streams (and synthetic footage). | **not testable here (needs a receiver)** |
| Q5 | Any native Google Cast path on macOS 26 without a third-party SDK? | **NO** |

## Fail-Closed Default for U-95

Because **Q1 is NO** (there is no macOS public API to route `AVSampleBufferDisplayLayer` / `AVSampleBufferVideoRenderer` / `AVSampleBufferRenderSynchronizer` through `AVRoutePickerView`), **U-95 MUST use the fail-closed default** specified in `docs/mac/DECISIONS.md` (D-19) and `docs/mac/PLAN.md` (U-94):

> Full-screen presentation on an **AirPlay extended display** using the existing **M-030** ("full screen on chosen display"), plus a toolbar button that opens the display / Screen Mirroring picker.

- The app renders its normal native Live wall / Focus / Playback views (preserving `ENHANCED` provenance labels per AC-703 / AC-943 and role/secret rules per AC-944) into a borderless full-screen window on the target `NSScreen`.
- The Mac remains the master clock (AC-403 / AC-942); display latency never alters frame choice.
- Real-receiver verification (AirPlay extended display appearing in `NSScreen.screens`, Local Network prompt on a signed `.app`, and end-to-end latency) remains a manual check (**MR**) in `MANUAL_TEST.md` (U-76).

---

## Probe Build and Run

```sh
swiftc -parse-as-library \
  -target arm64-apple-macosx26.0 \
  -swift-version 6 \
  -strict-concurrency=complete \
  -framework AppKit \
  -framework AVFoundation \
  -framework AVKit \
  -framework CoreGraphics \
  -framework CoreMedia \
  mac/spikes/airplay/probe.swift \
  -o mac/spikes/airplay/probe && \
./mac/spikes/airplay/probe
```

Output (exit code 0, zero warnings):

```text
macOS runtime: Version 27.3 (Build 26C62)
Q1 AVRoutePickerView created: AVRoutePickerView, player is nil: true
Q1 AVRoutePickerView.player type: Optional<AVPlayer> (no AVSampleBuffer* routing property on macOS)
Q1 AVSampleBufferDisplayLayer.sampleBufferRenderer attached to AVSampleBufferRenderSynchronizer: true
Q1 AVSampleBufferRenderSynchronizer.rate: 0.0
Q2 NSScreen.screens count: 2
Q2 screen[0]: name="Built-in Retina Display" displayID=1 builtin=true online=true frame=0,0 1800x1169 scale=2.0
Q2 screen[1]: name="DELL P2723DE" displayID=2 builtin=false online=true frame=-380,1169 2560x1440 scale=2.0
Q3 AVRouteDetector created: AVRouteDetector, default isRouteDetectionEnabled=false
Q3 AVRouteDetector multipleRoutesDetected (immediate snapshot, no wait): true
Q4 AVSampleBufferDisplayLayer.isOutputObscuredDueToInsufficientExternalProtection (unprotected): false
Q5 native Cast classes found at runtime: none
```

---

## Detailed Findings

### Q1 — `AVSampleBufferDisplayLayer` / `AVSampleBufferVideoRenderer` + `AVRoutePickerView` + `AVSampleBufferRenderSynchronizer`

**Answer: NO**

Evidence from `$SDK/System/Library/Frameworks/AVKit.framework/Headers/AVRoutePickerView.h`:

```objc
/**
 @class			AVRoutePickerView
 @abstract		AVRoutePickerView is a view subclass that displays controls for picking playback routes.
 @discussion	Media from an AVPlayer, or from an AVSampleBufferAudioRenderer on iOS and tvOS, can be routed to compatible AirPlay destinations.
 */
@interface AVRoutePickerView : AVKitPlatformViewClass
@property (nonatomic, nullable, weak) id<AVRoutePickerViewDelegate> delegate;
@property (nonatomic, strong, nullable) AVPlayer *player API_AVAILABLE(macos(10.15)) API_UNAVAILABLE(ios, tvos, watchos, visionos);
@property (nonatomic) BOOL prioritizesVideoDevices API_AVAILABLE(ios(13.0), tvos(13.0)) API_UNAVAILABLE(macos, visionos) API_UNAVAILABLE(watchos);
@property (nonatomic, retain, nullable) AVCustomRoutingController *customRoutingController API_AVAILABLE(ios(16.0)) API_UNAVAILABLE(macos, tvos, watchos, visionos);
```

Additional SDK header checks:

- `AVOutputContext` / `AVOutputDevice`: not present in public macOS `AVFoundation.framework` headers:
  ```text
  No AVOutputContext/AVOutputDevice in public macOS AVFoundation headers
  ```
- `AVSampleBufferRenderSynchronizer.h`: synchronizes attached renderers to an `AVSampleBufferAudioRenderer` clock or host time (`CACurrentMediaTime`); it has no AirPlay/routing output target.
- `AVSampleBufferAudioRenderer.h`: exposes `audioOutputDeviceUniqueID` (`API_AVAILABLE(macos(10.13))`) for Core Audio device selection only, not video routing.
- `AVPlayer.h`: `allowsExternalPlayback` and `isExternalPlaybackActive` exist on `AVPlayer`, not on `AVSampleBufferDisplayLayer` or `AVSampleBufferVideoRenderer`.

Because Sentinel Eye's native Live and Playback pipelines use `VTDecompressionSession` -> `AVSampleBufferDisplayLayer` (not `AVPlayer`), direct AirPlay routing via `AVRoutePickerView` is unavailable on macOS 26.

---

### Q2 — AirPlay extended display as `NSScreen` for M-030

**Answer: not testable here (needs a receiver)**

Reason: No AirPlay receiver is connected during this automated spike run, so observing a real AirPlay extended display appear in `NSScreen.screens` cannot be verified here (**MR**).

API verification shows `NSScreen.screens` enumerates both built-in and non-built-in external displays with `localizedName`, `frame`, `backingScaleFactor`, and `deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]` (`CGDirectDisplayID`), which is the exact API M-030 targets:

```text
Q2 NSScreen.screens count: 2
Q2 screen[0]: name="Built-in Retina Display" displayID=1 builtin=true online=true frame=0,0 1800x1169 scale=2.0
Q2 screen[1]: name="DELL P2723DE" displayID=2 builtin=false online=true frame=-380,1169 2560x1440 scale=2.0
```

---

### Q3 — Local Network prompt and `NSBonjourServices` requirements on macOS 26

**Answer: not testable here (needs a receiver)**

Reason: Observing whether macOS 26 displays the interactive Local Network permission prompt requires launching a signed `.app` bundle with a receiver on the LAN (**MR**).

SDK and probe evidence:

- `AVRouteDetector` is available on macOS (`API_AVAILABLE(macos(10.13))`), with `detectsCustomRoutes` marked `API_UNAVAILABLE(macos)`.
  In the CLI probe, setting `detector.isRouteDetectionEnabled = true` immediately returned `multipleRoutesDetected = true` without requiring `NSBonjourServices`.
- `$SDK/System/Library/Frameworks/Foundation.framework/Headers/NSNetServices.h` (line 42):
  ```objc
  /// Missing required configuration for local network access.
  ///
  /// `NSBonjourServices` and `NSLocalNetworkUsageDescription` are required in Info.plist.
  NSNetServicesMissingRequiredConfigurationError API_AVAILABLE(macos(11.0), ios(14.0), tvos(14.0)) API_UNAVAILABLE(watchos) = -72008L,
  ```
- Under the fail-closed default (M-030 extended display via system Screen Mirroring / Displays), AirPlay discovery is performed by macOS (`ControlCenter` / `WindowServer`), not by the app process itself, so the app needs no `NSBonjourServices` entry. If direct Bonjour browsing via `NSNetServiceBrowser` or `Network.framework` were ever added, both `NSBonjourServices` and `NSLocalNetworkUsageDescription` would be required in `Info.plist`.

---

### Q4 — Latency and HDCP behavior for surveillance streams (and synthetic footage)

**Answer: not testable here (needs a receiver)**

Reason: End-to-end glass-to-glass AirPlay latency cannot be measured without a real AirPlay TV receiver (**MR**).

SDK and probe evidence for HDCP / protected-content rules:

- `$SDK/System/Library/Frameworks/AVFoundation.framework/Headers/AVSampleBufferDisplayLayer.h` (lines 225–237):
  ```objc
  /// Note that the value of this property is dependent on the external protection requirements of the
  /// media being displayed by the layer. These requirements are inherent to the content itself and cannot
  /// be externally specified. If the content does not require external protection, the value of this
  /// property will be NO.
  @property (nonatomic, readonly) BOOL outputObscuredDueToInsufficientExternalProtection API_AVAILABLE(macos(11.3), ios(14.5), tvos(14.5), visionos(1.0)) API_UNAVAILABLE(watchos);
  ```
- Probe output for an unprotected sample-buffer layer:
  ```text
  Q4 AVSampleBufferDisplayLayer.isOutputObscuredDueToInsufficientExternalProtection (unprotected): false
  ```
- Because surveillance streams (after `hikrelay` decryption) and synthetic test footage carry no DRM / FairPlay content-protection metadata, HDCP obscuring does not block rendering.

---

### Q5 — Native Google Cast path on macOS 26 without a third-party SDK

**Answer: NO**

Evidence:

```sh
find "$SDK/System/Library/Frameworks" -maxdepth 1 -iname "*cast*" -o -iname "*chromecast*"
grep -rli "chromecast\|google cast\|googlecast" \
  "$SDK/System/Library/Frameworks/AVFoundation.framework/Headers" \
  "$SDK/System/Library/Frameworks/AVKit.framework/Headers" \
  "$SDK/System/Library/Frameworks/AVRouting.framework/Headers" \
  "$SDK/System/Library/Frameworks/MediaPlayer.framework/Headers"
```

Result:
```text
No matches for Google Cast / Chromecast
```

Runtime probe:
```text
Q5 native Cast classes found at runtime: none
```

`AVCustomRoutingController` in `AVRouting.framework` is marked `API_UNAVAILABLE(macos)`. **NA-016** stands: no Cast SDK or Cast button in `mac/`.
