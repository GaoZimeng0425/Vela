// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "gesture-capture-spike",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../gesture-overlay")],
    targets: [
        .executableTarget(
            name: "gesture-capture",
            dependencies: [.product(name: "GestureCore", package: "gesture-overlay")]
        )
    ]
)
