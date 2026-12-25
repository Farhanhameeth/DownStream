// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Downstream",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DownstreamCore"),
        .executableTarget(name: "Downstream", dependencies: ["DownstreamCore"]),
        .testTarget(name: "DownstreamCoreTests", dependencies: ["DownstreamCore"]),
    ]
)
