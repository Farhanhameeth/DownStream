// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Downstream",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")],
    targets: [
        .target(name: "DownstreamCore"),
        .executableTarget(name: "Downstream", dependencies: ["DownstreamCore", .product(name: "Sparkle", package: "Sparkle")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "DownstreamCoreTests", dependencies: ["DownstreamCore"]),
    ]
)
