// swift-tools-version:5.10
// cua-stream — Skydive-style streaming computer use over cua (SPEC.md v1.0).
import PackageDescription

let package = Package(
    name: "cua-stream",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CUAStreamDaemon", targets: ["CUAStreamDaemon"]),
        .executable(name: "cuastream", targets: ["cuastream"]),
        .library(name: "CUAStreamCore", targets: ["CUAStreamCore"]),
    ],
    targets: [
        .target(name: "CUAStreamCore"),
        .executableTarget(name: "CUAStreamDaemon", dependencies: ["CUAStreamCore"]),
        .executableTarget(name: "cuastream", dependencies: ["CUAStreamCore"]),
        .testTarget(name: "CUAStreamCoreTests", dependencies: ["CUAStreamCore"]),
    ]
)
