// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LocalScribe",
    platforms: [.macOS("14.2")],
    products: [
        .executable(name: "LocalScribe", targets: ["LocalScribe"]),
        .library(name: "TranscriptCore", targets: ["TranscriptCore"])
    ],
    targets: [
        .target(name: "TranscriptCore"),
        .executableTarget(
            name: "LocalScribe",
            dependencies: ["TranscriptCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMedia")
            ]
        ),
        .testTarget(name: "TranscriptCoreTests", dependencies: ["TranscriptCore"]),
        .testTarget(name: "LocalScribeTests", dependencies: ["LocalScribe"])
    ],
    swiftLanguageVersions: [.v5]
)
