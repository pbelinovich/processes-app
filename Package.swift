// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ProcessesMenu",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "ProcessesMenu",
            // Offscreen fixtures and test hooks exist only in debug builds; release builds never contain them.
            swiftSettings: [.define("PROCESS_UI_CHECKS", .when(configuration: .debug))]),
        .testTarget(
            name: "ProcessesMenuTests",
            dependencies: ["ProcessesMenu"])
    ]
)
