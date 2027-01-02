// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Aviary",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "AviaryKit", targets: ["AviaryKit"]),
        .library(name: "AviaryConfig", targets: ["AviaryConfig"]),
        .library(name: "AviaryStorage", targets: ["AviaryStorage"]),
        .library(name: "AviaryDesignSystem", targets: ["AviaryDesignSystem"]),
        .library(name: "AviaryAppCore", targets: ["AviaryAppCore"]),
        .library(name: "AviaryTelemetry", targets: ["AviaryTelemetry"]),
        .library(name: "AviaryGateway", targets: ["AviaryGateway"]),
        .library(name: "AviaryVM", targets: ["AviaryVM"]),
        .library(name: "AviaryImages", targets: ["AviaryImages"]),
        .library(name: "AviaryWorkspace", targets: ["AviaryWorkspace"]),
        .library(name: "AviaryChanges", targets: ["AviaryChanges"]),
        .library(name: "AviaryRuns", targets: ["AviaryRuns"]),
        .library(name: "AviaryRemote", targets: ["AviaryRemote"]),
        .library(name: "AviaryTrace", targets: ["AviaryTrace"]),
        .executable(name: "aviary", targets: ["aviary"]),
        .executable(name: "aviaryd", targets: ["aviaryd"]),
        .executable(name: "aviary-integration", targets: ["aviary-integration"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams", exact: "5.4.0"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.8.2"),
    ],
    targets: [
        .target(
            name: "AviaryKit",
            path: "shared/AviaryKit/Sources/AviaryKit"
        ),
        .testTarget(
            name: "AviaryKitTests",
            dependencies: ["AviaryKit", "AviaryTestSupport"],
            path: "shared/AviaryKit/Tests/AviaryKitTests",
            exclude: ["Fixtures"]
        ),
        .target(
            name: "AviaryConfig",
            dependencies: ["AviaryKit", .product(name: "Yams", package: "Yams")],
            path: "daemon/aviaryd/Config",
            exclude: ["Tests", "TestSupport"]
        ),
        .testTarget(
            name: "AviaryConfigTests",
            dependencies: ["AviaryConfig", "AviaryTestSupport"],
            path: "daemon/aviaryd/Config/Tests"
        ),
        .target(
            name: "AviaryStorage",
            dependencies: ["AviaryKit", .product(name: "GRDB", package: "GRDB.swift")],
            path: "daemon/aviaryd/Storage",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryStorageTests",
            dependencies: ["AviaryStorage", "AviaryTestSupport"],
            path: "daemon/aviaryd/Storage/Tests"
        ),
        .target(
            name: "AviaryTelemetry",
            dependencies: ["AviaryKit"],
            path: "daemon/aviaryd/Telemetry",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryTelemetryTests",
            dependencies: ["AviaryTelemetry", "AviaryTestSupport"],
            path: "daemon/aviaryd/Telemetry/Tests"
        ),
        .target(
            name: "AviaryGateway",
            dependencies: [
                "AviaryKit", "AviaryCredentials", "AviaryStorage",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "daemon/aviaryd/Gateway",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryGatewayTests",
            dependencies: [
                "AviaryGateway", "AviaryStorage", "AviaryKit",
                .product(name: "GRDB", package: "GRDB.swift"), "AviaryTestSupport",
            ],
            path: "daemon/aviaryd/Gateway/Tests"
        ),
        .target(
            name: "AviaryCredentials",
            dependencies: [
                "AviaryConfig", "AviaryKit", "AviaryStorage",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "daemon/aviaryd/Credentials",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryCredentialsTests",
            dependencies: [
                "AviaryCredentials", "AviaryStorage", "AviaryKit",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "daemon/aviaryd/Credentials/Tests"
        ),
        .target(
            name: "AviaryVM",
            dependencies: ["AviaryKit", "AviaryStorage", "AviaryTelemetry", "AviaryGateway"],
            path: "daemon/aviaryd/VM",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryVMTests",
            dependencies: ["AviaryVM"],
            path: "daemon/aviaryd/VM/Tests"
        ),
        .target(
            name: "AviaryImages",
            dependencies: [
                "AviaryKit", "AviaryConfig", "AviaryStorage", "AviaryVM", "AviaryGateway",
            ],
            path: "daemon/aviaryd/Images",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryImagesTests",
            dependencies: ["AviaryImages", "AviaryTestSupport"],
            path: "daemon/aviaryd/Images/Tests"
        ),
        .target(
            name: "AviaryTrace",
            dependencies: ["AviaryKit"],
            path: "daemon/aviaryd/Trace",
            exclude: ["Tests", "README.md"]
        ),
        .testTarget(
            name: "AviaryTraceTests",
            dependencies: ["AviaryTrace", "AviaryKit"],
            path: "daemon/aviaryd/Trace/Tests"
        ),
        .target(
            name: "AviaryRemote",
            dependencies: ["AviaryKit", "AviaryGateway"],
            path: "daemon/aviaryd/Remote",
            exclude: ["Tests", "TestSupport", "README.md"]
        ),
        .target(
            name: "AviaryRemoteTestSupport",
            dependencies: ["AviaryRemote", "AviaryKit"],
            path: "daemon/aviaryd/Remote/TestSupport"
        ),
        .testTarget(
            name: "AviaryRemoteTests",
            dependencies: ["AviaryRemote", "AviaryRemoteTestSupport"],
            path: "daemon/aviaryd/Remote/Tests"
        ),
        .target(
            name: "AviaryWorkspace",
            dependencies: ["AviaryKit", "AviaryConfig", "AviaryStorage"],
            path: "daemon/aviaryd/Workspace",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryWorkspaceTests",
            dependencies: ["AviaryWorkspace"],
            path: "daemon/aviaryd/Workspace/Tests"
        ),
        .target(
            name: "AviaryChanges",
            dependencies: ["AviaryKit", "AviaryStorage", "AviaryWorkspace"],
            path: "daemon/aviaryd/Changes",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryChangesTests",
            dependencies: ["AviaryChanges", "AviaryTestSupport"],
            path: "daemon/aviaryd/Changes/Tests"
        ),
        .target(
            name: "AviaryRuns",
            dependencies: [
                "AviaryKit", "AviaryConfig", "AviaryStorage", "AviaryTelemetry", "AviaryVM",
                "AviaryImages", "AviaryWorkspace", "AviaryGateway", "AviaryCredentials",
                "AviaryChanges",
            ],
            path: "daemon/aviaryd/Runs",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryRunsTests",
            dependencies: ["AviaryRuns", "AviaryTestSupport"],
            path: "daemon/aviaryd/Runs/Tests"
        ),
        .executableTarget(
            name: "aviaryd",
            dependencies: [
                "AviaryRuns", "AviaryChanges", "AviaryWorkspace", "AviaryVM", "AviaryTelemetry",
                "AviaryImages", "AviaryGateway", "AviaryCredentials", "AviaryConfig",
                "AviaryRemote", "AviaryStorage", "AviaryTrace",
                "AviaryKit",
            ],
            path: "daemon/aviaryd/Daemon",
            exclude: ["Tests"]
        ),
        // The daemon's tests reach its code with `@testable import aviaryd`.
        .testTarget(
            name: "AviarydTests",
            dependencies: [
                "aviaryd", "AviaryRemote", "AviaryRemoteTestSupport", "AviaryTestSupport",
                "AviaryRuns", "AviaryWorkspace", "AviaryVM",
                "AviaryTelemetry", "AviaryImages", "AviaryConfig", "AviaryStorage", "AviaryTrace",
                "AviaryKit",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "daemon/aviaryd/Daemon/Tests"
        ),
        .executableTarget(
            name: "aviary-integration",
            dependencies: [
                "AviaryImages", "AviaryVM", "AviaryTelemetry", "AviaryConfig", "AviaryStorage",
                "AviaryKit",
            ],
            path: "tests/integration/runner",
            exclude: ["Tests"]
        ),
        // The runner's self-test checks as tests. None boots a VM.
        .testTarget(
            name: "AviaryIntegrationRunnerTests",
            dependencies: ["aviary-integration"],
            path: "tests/integration/runner/Tests"
        ),
        // Sandboxes and product paths that the CLI and aviaryd tests share. Only tests use it.
        .target(
            name: "AviaryTestSupport",
            path: "tests/support"
        ),
        .target(
            name: "AviaryAppCore",
            dependencies: ["AviaryKit"],
            path: "apps/Aviary/Core/Sources"
        ),
        .testTarget(
            name: "AviaryAppCoreTests",
            dependencies: ["AviaryAppCore"],
            path: "apps/Aviary/Core/Tests"
        ),
        .target(
            name: "AviaryDesignSystem",
            path: "apps/Aviary/DesignSystem",
            exclude: ["Tests"],
            resources: [.process("Colors.xcassets"), .copy("Fonts")]
        ),
        .testTarget(
            name: "AviaryDesignSystemTests",
            dependencies: ["AviaryDesignSystem"],
            path: "apps/Aviary/DesignSystem/Tests"
        ),
        .executableTarget(
            name: "aviary",
            dependencies: [
                "AviaryConfig", "AviaryKit", "AviaryStorage", "AviaryImages",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "cli/aviary",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryCLITests",
            dependencies: [
                "aviary", "AviaryTestSupport", "AviaryConfig", "AviaryKit", "AviaryStorage",
                "AviaryImages",
            ],
            path: "cli/aviary/Tests"
        ),
        .executableTarget(
            name: "aviary-schemagen",
            path: "tools/schemagen"
        ),
        .executableTarget(
            name: "aviary-tokengen",
            dependencies: ["AviaryDesignSystem"],
            path: "tools/tokengen"
        ),
    ],
    swiftLanguageModes: [.v6]
)
