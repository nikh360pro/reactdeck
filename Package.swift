// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ReactDeck",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ReactCore"),
        .executableTarget(name: "ReactDeck", dependencies: ["ReactCore"]),
        .executableTarget(name: "samplegen", dependencies: ["ReactCore"]),
        .testTarget(name: "ReactCoreTests", dependencies: ["ReactCore"]),
    ]
)
