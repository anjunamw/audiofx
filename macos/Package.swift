// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "audiofx",
    platforms: [
        .macOS(.v15)
    ],
    targets: [
        .target(
            name: "CAudioFXDenormal",
            path: "Sources/CAudioFXDenormal"
        ),
        .executableTarget(
            name: "audiofx",
            dependencies: ["CAudioFXDenormal"],
            path: "Sources/audiofx",
            resources: [
                .copy("Resources/AppIcon.png")
            ],
            linkerSettings: [
                .linkedFramework("AVFAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "audiofxTests",
            dependencies: ["audiofx"],
            path: "Tests/audiofxTests"
        ),
    ]
)
