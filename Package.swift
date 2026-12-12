// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Cadence",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "FlowCore", targets: ["FlowCore"]),
        .library(name: "FlowRuntime", targets: ["FlowRuntime"]),
        .library(name: "FlowMac", targets: ["FlowMac"]),
        .executable(name: "Cadence", targets: ["FlowApp"]),
        .executable(name: "cadencectl", targets: ["cadencectl"])
    ],
    targets: [
        .target(
            name: "FlowCore",
            path: "Sources/FlowCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("NaturalLanguage")
            ]
        ),
        .target(
            name: "FlowRuntime",
            dependencies: ["FlowCore"],
            path: "Sources/FlowRuntime",
            linkerSettings: [
                .linkedFramework("CoreML")
            ]
        ),
        .target(
            name: "FlowMac",
            dependencies: ["FlowCore"],
            path: "Sources/FlowMac",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("IOKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .executableTarget(
            name: "FlowApp",
            dependencies: ["FlowCore", "FlowRuntime", "FlowMac"],
            path: "Sources/FlowApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "cadencectl",
            dependencies: ["FlowCore", "FlowRuntime", "FlowMac"],
            path: "Sources/cadencectl",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .testTarget(
            name: "CadenceTests",
            dependencies: ["FlowCore", "FlowRuntime", "FlowMac"],
            path: "Tests/CadenceTests"
        )
    ]
)
