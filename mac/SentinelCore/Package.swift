// swift-tools-version: 6.0
// TEST SCAFFOLD written by the U-03 test-author. It declares ONLY the test target, so `swift test` fails with
// "no such module 'SentinelCore'" until the implementer replaces this file with the real package (U-03 owns
// Package.swift: library target SentinelCore with Sources/SentinelCore, macOS 26, Swift 6 language mode).
// `.macOS(.v26)` needs tools 6.2; under tools 6.0 spell it .macOS("26.0").
import PackageDescription

let package = Package(
    name: "SentinelCore",
    platforms: [.macOS("26.0")],
    targets: [
        .testTarget(
            name: "SentinelCoreTests",
            path: "Tests/SentinelCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
