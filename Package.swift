// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PureReaderCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(name: "PureReaderCore", targets: ["PureReaderCore"])
    ],
    targets: [
        .target(
            name: "PureReaderCore",
            path: "PureReader/Core"
        ),
        .testTarget(
            name: "PureReaderCoreTests",
            dependencies: ["PureReaderCore"],
            path: "Tests/PureReaderCoreTests"
        )
    ]
)
