// swift-tools-version: 6.0
//
// Build the app with scripts/build-app.sh, not with `swift build` alone.
// The script compiles each CPU architecture separately, merges them with
// lipo and puts the .app bundle together by hand.

import PackageDescription

let package = Package(
    name: "UnmountBar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "UnmountBar", targets: ["UnmountBar"]),
    ],
    targets: [
        // Disks, the processes that hold them, ejecting, terminating.
        // No UI code lives here.
        .target(
            name: "UnmountBarCore",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
            ]
        ),
        // The menu bar agent.
        .executableTarget(
            name: "UnmountBar",
            dependencies: ["UnmountBarCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "UnmountBarCoreTests",
            dependencies: ["UnmountBarCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "UnmountBarTests",
            dependencies: ["UnmountBar", "UnmountBarCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
