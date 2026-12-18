// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PullList",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PullListCore", targets: ["PullListCore"]),
        .executable(name: "PullList", targets: ["PullList"]),
    ],
    targets: [
        .target(name: "PullListCore"),
        .executableTarget(name: "PullList", dependencies: ["PullListCore"]),
        .testTarget(name: "PullListCoreTests", dependencies: ["PullListCore"]),
    ]
)
