// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MaxgusMprisClient",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "MaxgusMprisClient", targets: ["MaxgusMprisClient"]),
    ],
    targets: [
        .executableTarget(
            name: "MaxgusMprisClient",
            path: "Sources"
        ),
        .testTarget(
            name: "MaxgusMprisClientTests",
            dependencies: ["MaxgusMprisClient"],
            path: "Tests/MaxgusMprisClientTests"
        ),
    ]
)
