// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "VoiceOS",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "VoiceOS", targets: ["VoiceOS"]),
        .library(name: "HotkeyCenter", targets: ["HotkeyCenter"]),
        .library(name: "AudioIn", targets: ["AudioIn"]),
        .library(name: "Transcriber", targets: ["Transcriber"]),
        .library(name: "TextInjector", targets: ["TextInjector"]),
        .library(name: "StatusSurface", targets: ["StatusSurface"]),
        .library(name: "Permissions", targets: ["Permissions"]),
        .library(name: "Session", targets: ["Session"]),
    ],
    targets: [
        .executableTarget(name: "VoiceOS", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber", "TextInjector",
            "StatusSurface", "Permissions", "Session",
        ]),
        .target(name: "HotkeyCenter"),
        .target(name: "AudioIn"),
        .target(name: "Transcriber", dependencies: ["AudioIn"]),
        .target(name: "TextInjector"),
        .target(name: "StatusSurface"),
        .target(name: "Permissions"),
        .target(name: "Session", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber", "TextInjector",
            "StatusSurface", "Permissions",
        ]),
        .testTarget(name: "HotkeyCenterTests", dependencies: ["HotkeyCenter"]),
        .testTarget(name: "AudioInTests", dependencies: ["AudioIn"]),
        .testTarget(name: "TranscriberTests", dependencies: ["Transcriber"]),
        .testTarget(name: "TextInjectorTests", dependencies: ["TextInjector"]),
        .testTarget(name: "StatusSurfaceTests", dependencies: ["StatusSurface"]),
        .testTarget(name: "PermissionsTests", dependencies: ["Permissions"]),
        .testTarget(name: "SessionTests", dependencies: ["Session"]),
    ]
)
