// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "CodexUsageBar",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "CodexUsageBar",
            path: "Sources/CodexUsageBar"
        )
    ]
)
