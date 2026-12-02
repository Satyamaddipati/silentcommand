// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SilentCommand",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SilentCommand"),
        .testTarget(name: "SilentCommandTests", dependencies: ["SilentCommand"])
    ]
)
