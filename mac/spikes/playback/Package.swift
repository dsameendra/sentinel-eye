// swift-tools-version: 6.2
// Spike 2: frame-locked 4-camera playback over the existing /api/playback/ws, decoded with VideoToolbox.
import PackageDescription

let package = Package(
    name: "PlaybackSpike",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "PlaybackSpike", targets: ["PlaybackSpike"])],
    targets: [
        // Pure logic (master clock, frame choice, feed regulation, protocol and Annex-B parsing): Foundation only.
        .target(name: "PlaybackCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "PlaybackSpike", dependencies: ["PlaybackCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "PlaybackCoreTests", dependencies: ["PlaybackCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
