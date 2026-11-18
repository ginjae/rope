// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Rope",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Rope", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "RopeTests", dependencies: ["Rope"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
