// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "dustpan",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DustpanCore"),
        .executableTarget(
            name: "Dustpan",
            dependencies: ["DustpanCore"],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "DustpanCoreTests", dependencies: ["DustpanCore"]),
        .testTarget(
            name: "DustpanTests", dependencies: ["Dustpan", "DustpanCore"],
            // Reference screenshots, read from the source tree by path.
            exclude: ["__Snapshots__"]),
    ]
)
