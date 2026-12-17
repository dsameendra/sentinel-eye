// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LiveSpike",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "LiveSpike",
            path: "Sources/LiveSpike",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
