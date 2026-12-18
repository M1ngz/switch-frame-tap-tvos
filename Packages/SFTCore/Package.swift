// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SFTCore",
    platforms: [
        .tvOS(.v16),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "SFTCore",
            targets: ["SFTCore"]
        ),
    ],
    targets: [
        .target(
            name: "SFTCore"
        ),
        .testTarget(
            name: "SFTCoreTests",
            dependencies: ["SFTCore"]
        ),
    ]
)
