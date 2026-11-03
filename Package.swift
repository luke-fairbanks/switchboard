// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Switchboard",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Switchboard", path: "Sources/Switchboard"),
        .testTarget(name: "SwitchboardTests", dependencies: ["Switchboard"], path: "Tests/SwitchboardTests"),
    ]
)
