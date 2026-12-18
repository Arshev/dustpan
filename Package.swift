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
            // The app icon goes into dustpan.app's own Resources (scripts/bundle-app.sh), not the module bundle.
            exclude: ["Resources/AppIcon.icns"],
            resources: [.process("Resources")]
        ),
        // The launchd helper (low disk space warning): dustpan.app runs it hourly from Contents/Library/LaunchAgents.
        .executableTarget(
            name: "SpaceWatch",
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
