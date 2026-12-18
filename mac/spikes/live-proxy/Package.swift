// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LiveProxy",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "LiveProxy",
            path: "Sources/LiveProxy",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
