// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "Vela",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "Vela", targets: ["Vela"]),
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
        .library(name: "Brain", targets: ["Brain"]),
        .library(name: "Tools", targets: ["Tools"]),
        .library(name: "ScreenContext", targets: ["ScreenContext"]),
        .library(name: "AgentCore", targets: ["AgentCore"]),
    ],
    dependencies: [
        // 全局热键 + 录制控件(Carbon 注册,无需权限;工单 18 / ADR-0012)
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "3.1.0"),
    ],
    targets: [
        .executableTarget(name: "Vela", dependencies: [
            "HotkeyCenter", "AudioIn", "Transcriber", "TextInjector",
            "StatusSurface", "Permissions", "Session",
            "Speaker", "UsageStats", "ShortcutsBridge",
            "Brain", "Tools", "ScreenContext", "AgentCore",
        ]),
        .target(name: "HotkeyCenter", dependencies: ["KeyboardShortcuts"]),
        .target(name: "AudioIn"),
        .target(name: "Transcriber", dependencies: ["AudioIn"]),
        .target(name: "TextInjector"),
        .target(name: "StatusSurface"),
        .target(name: "Permissions"),
        .target(name: "Session", dependencies: [
            "Transcriber", "TextInjector", "StatusSurface",
            "Speaker", "UsageStats", "ScreenContext", "AgentCore",
        ]),
        .target(name: "Speaker"),
        .target(name: "UsageStats"),
        .target(name: "ShortcutsBridge"),
        .target(name: "Brain", dependencies: ["AgentCore"]),
        .target(name: "Tools", dependencies: ["AgentCore", "ShortcutsBridge", "ScreenContext"]),
        .target(name: "ScreenContext"),
        .target(name: "AgentCore"),
        .testTarget(name: "HotkeyCenterTests", dependencies: [
            "HotkeyCenter", .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
        ]),
        .testTarget(name: "AudioInTests", dependencies: ["AudioIn"]),
        .testTarget(name: "TranscriberTests", dependencies: ["Transcriber"]),
        .testTarget(name: "TextInjectorTests", dependencies: ["TextInjector"]),
        .testTarget(name: "StatusSurfaceTests", dependencies: ["StatusSurface"]),
        .testTarget(name: "PermissionsTests", dependencies: ["Permissions"]),
        .testTarget(name: "SessionTests", dependencies: ["Session", "ScreenContext", "AgentCore"]),
        .testTarget(name: "SpeakerTests", dependencies: ["Speaker"]),
        .testTarget(name: "UsageStatsTests", dependencies: ["UsageStats"]),
        .testTarget(name: "ShortcutsBridgeTests", dependencies: ["ShortcutsBridge"]),
        .testTarget(name: "BrainTests", dependencies: ["Brain", "AgentCore"]),
        .testTarget(name: "ToolsTests", dependencies: ["Tools", "ScreenContext", "AgentCore"]),
        .testTarget(name: "ScreenContextTests", dependencies: ["ScreenContext"]),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore"]),
    ]
)
