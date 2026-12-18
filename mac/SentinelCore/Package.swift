// swift-tools-version: 6.0
// SentinelCore: the native app's logic library (no UI, no dependencies). U-03 owns this manifest and adds the
// playback client; later units add their own files under Sources/SentinelCore. `.macOS(.v26)` needs tools 6.2, so under
// tools 6.0 the platform is spelled .macOS("26.0").
import PackageDescription

let package = Package(
    name: "SentinelCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "SentinelCore", targets: ["SentinelCore"]),
    ],
    targets: [
        .target(
            name: "SentinelCore",
            path: "Sources/SentinelCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SentinelCoreTests",
            dependencies: ["SentinelCore"],
            path: "Tests/SentinelCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
