// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpaceHelper",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SpaceHelperCore", targets: ["SpaceHelperCore"]),
        .executable(name: "space-helper", targets: ["space-helper"]),
        .executable(name: "space-helper-app", targets: ["SpaceHelperApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(
            name: "CSpaceHelper",
            path: "Sources/CSpaceHelper",
            sources: ["CSpaceHelper.c"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "SpaceHelperCore",
            dependencies: ["CSpaceHelper"],
            path: "Sources/SpaceHelperCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "space-helper",
            dependencies: ["SpaceHelperCore"],
            path: "Sources/space-helper",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SpaceHelperApp",
            dependencies: ["SpaceHelperCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/SpaceHelperApp",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SpaceHelperCoreTests",
            dependencies: ["SpaceHelperCore"],
            path: "Tests/SpaceHelperCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
