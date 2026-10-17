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
        .library(name: "Speaker", targets: ["Speaker"]),
        .library(name: "UsageStats", targets: ["UsageStats"]),
        .library(name: "ShortcutsBridge", targets: ["ShortcutsBridge"]),
    ],
    targets: [
        .executableTarget(name: "VoiceOS", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber", "TextInjector",
            "StatusSurface", "Permissions", "Session",
            "Speaker", "UsageStats", "ShortcutsBridge",
        ]),
        .target(name: "HotkeyCenter"),
        .target(name: "AudioIn"),
        .target(name: "Transcriber", dependencies: ["AudioIn"]),
        .target(name: "TextInjector"),
        .target(name: "StatusSurface"),
        .target(name: "Permissions"),
        .target(name: "Session", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber", "TextInjector",
            "StatusSurface", "Permissions", "Speaker", "UsageStats",
        ]),
        .target(name: "Speaker"),
        .target(name: "UsageStats"),
        .target(name: "ShortcutsBridge"),
        .testTarget(name: "HotkeyCenterTests", dependencies: ["HotkeyCenter"]),
        .testTarget(name: "AudioInTests", dependencies: ["AudioIn"]),
        .testTarget(name: "TranscriberTests", dependencies: ["Transcriber"]),
        .testTarget(name: "TextInjectorTests", dependencies: ["TextInjector"]),
        .testTarget(name: "StatusSurfaceTests", dependencies: ["StatusSurface"]),
        .testTarget(name: "PermissionsTests", dependencies: ["Permissions"]),
        .testTarget(name: "SessionTests", dependencies: ["Session"]),
        .testTarget(name: "SpeakerTests", dependencies: ["Speaker"]),
        .testTarget(name: "UsageStatsTests", dependencies: ["UsageStats"]),
        .testTarget(name: "ShortcutsBridgeTests", dependencies: ["ShortcutsBridge"]),
    ]
)
