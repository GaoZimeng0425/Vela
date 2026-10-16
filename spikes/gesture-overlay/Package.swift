// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "gesture-overlay-spike",
    platforms: [.macOS(.v13)],
    products: [.library(name: "GestureCore", targets: ["GestureCore"])],
    targets: [
        .target(name: "GestureCore"),
        .executableTarget(name: "gesture-overlay", dependencies: ["GestureCore"]),
        .testTarget(name: "GestureCoreTests", dependencies: ["GestureCore"]),
    ]
)
