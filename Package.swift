// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BarX",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "BarXCore"),
        .target(name: "MenuBarPrivate"),
        .executableTarget(name: "BarX", dependencies: ["BarXCore", "MenuBarPrivate"]),
        .executableTarget(name: "BarXCLI", dependencies: ["BarXCore"], path: "Sources/BarXCLI"),
        .testTarget(name: "BarXCoreTests", dependencies: ["BarXCore"]),
    ]
)
