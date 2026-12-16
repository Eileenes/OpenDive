// swift-tools-version: 6.0
// OpenDive 原生 macOS 实时 Computer-Use 工程定义

import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "OpenDive", targets: ["OpenDive"]),
        .executable(name: "OpenDiveHelper", targets: ["OpenDiveHelper"])
    ],
    targets: [
        .executableTarget(
            name: "OpenDive",
            path: "Sources/OpenDive",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "OpenDiveHelper",
            path: "Sources/OpenDiveHelper",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("Foundation")
            ]
        )
    ]
)
