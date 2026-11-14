// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Aviary",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AviaryKit", targets: ["AviaryKit"]),
        .library(name: "AviaryConfig", targets: ["AviaryConfig"]),
        .library(name: "AviaryStorage", targets: ["AviaryStorage"]),
        .library(name: "AviaryDesignSystem", targets: ["AviaryDesignSystem"]),
        .executable(name: "aviary", targets: ["aviary"]),
    ],
    targets: [
        .target(
            name: "AviaryKit",
            path: "shared/AviaryKit/Sources/AviaryKit"
        ),
        .testTarget(
            name: "AviaryKitTests",
            dependencies: ["AviaryKit"],
            path: "shared/AviaryKit/Tests/AviaryKitTests"
        ),
        .target(
            name: "AviaryConfig",
            dependencies: ["AviaryKit"],
            path: "daemon/aviaryd/Config",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryConfigTests",
            dependencies: ["AviaryConfig"],
            path: "daemon/aviaryd/Config/Tests"
        ),
        .target(
            name: "AviaryStorage",
            dependencies: ["AviaryKit"],
            path: "daemon/aviaryd/Storage",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryStorageTests",
            dependencies: ["AviaryStorage"],
            path: "daemon/aviaryd/Storage/Tests"
        ),
        .target(
            name: "AviaryDesignSystem",
            path: "apps/Aviary/DesignSystem",
            exclude: ["Tests"],
            resources: [.process("Colors.xcassets")]
        ),
        .testTarget(
            name: "AviaryDesignSystemTests",
            dependencies: ["AviaryDesignSystem"],
            path: "apps/Aviary/DesignSystem/Tests"
        ),
        .executableTarget(
            name: "aviary",
            path: "cli/aviary",
            exclude: ["Tests"]
        ),
        .testTarget(
            name: "AviaryCLITests",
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
