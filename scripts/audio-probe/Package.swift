// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AudioProbe",
    platforms: [.macOS(.v13)],
    dependencies: [.package(path: "../../ios/Packages/JellyampCore")],
    targets: [
        .executableTarget(name: "AudioProbe", dependencies: ["JellyampCore"]),
    ]
)
