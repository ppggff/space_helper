// swift-tools-version: 6.0
import PackageDescription

// The embedded agent shares the desktop monitoring model, but links no
// application updater or window entry point. Build it in a separate invocation.
let indexerOnly = Context.environment["SPACE_HELPER_INDEXER_ONLY"] == "1"
let desktopTarget = indexerOnly ? "SpaceHelperIndexer" : "SpaceHelperApp"
let desktopProduct = indexerOnly ? "space-helper-indexer" : "space-helper-app"

let package = Package(
    name: "SpaceHelper",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SpaceHelperCore", targets: ["SpaceHelperCore"]),
        .executable(name: "space-helper", targets: ["space-helper"]),
        .executable(name: "space-helper-monitor", targets: ["SpaceHelperMonitor"]),
        .executable(name: "space-helper-privileged", targets: ["SpaceHelperPrivileged"]),
        .executable(name: "space-helper-pilot", targets: ["SpaceHelperPilot"]),
        .executable(name: desktopProduct, targets: [desktopTarget]),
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
            name: desktopTarget,
            dependencies: [.target(name: "SpaceHelperCore"), .target(name: "SpaceHelperProtocol"), .target(name: "SpaceHelperEngine")]
                + (indexerOnly ? [] : [.product(name: "Sparkle", package: "Sparkle")]),
            path: "Sources/SpaceHelperApp",
            exclude: indexerOnly ? ["SpaceHelperApp.swift", "AboutView.swift", "AppUpdates.swift", "MainWindowView.swift", "MonitoringTitleBar.swift", "SettingsView.swift"] : [],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)] + (indexerOnly ? [.define("SPACE_HELPER_INDEXER")] : [])
        ),
        .target(name: "SpaceHelperProtocol", dependencies: [],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "SpaceHelperEngine", dependencies: ["SpaceHelperCore", "SpaceHelperProtocol", "CSpaceHelper"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "SpaceHelperMonitor", dependencies: ["SpaceHelperEngine", "SpaceHelperProtocol"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "SpaceHelperPrivileged", dependencies: ["SpaceHelperCore", "SpaceHelperEngine", "SpaceHelperProtocol", "CSpaceHelper"],
                swiftSettings: [.swiftLanguageMode(.v5)] + (Context.environment["SPACE_HELPER_RESTRICTED_MONITOR"] == "1"
                    ? [.define("SPACE_HELPER_DAILY_PRIVILEGED")] : [])),
        .executableTarget(name: "SpaceHelperPilot", dependencies: ["SpaceHelperProtocol"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "SpaceHelperEngineTests", dependencies: ["SpaceHelperCore", "SpaceHelperEngine", "SpaceHelperProtocol"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(
            name: "SpaceHelperCoreTests",
            dependencies: ["SpaceHelperCore"],
            path: "Tests/SpaceHelperCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
