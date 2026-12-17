// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ProjectCoordinator",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "project-coordinator",
            targets: ["project-coordinator"]
        ),
        .executable(
            name: "dpc",
            targets: ["dpc"]
        ),
        .library(
            name: "ProjectCoordinator",
            targets: ["ProjectCoordinator"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMinor(from: "0.12.1")),
    ],
    targets: [
        .target(
            name: "ProjectCoordinator",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/ProjectCoordinator",
            resources: [
                .process("Resources")
            ]
        ),
        .executableTarget(
            name: "project-coordinator",
            dependencies: [
                "ProjectCoordinator",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/project-coordinator"
        ),
        .executableTarget(
            name: "dpc",
            dependencies: [
                "ProjectCoordinator",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/dpc"
        ),
        .testTarget(
            name: "ProjectCoordinatorTests",
            dependencies: [
                "ProjectCoordinator",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Tests/ProjectCoordinatorTests"
        ),
    ]
)
