// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AviaryAccount",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "AviaryAccount", targets: ["AviaryAccount"])
    ],
    dependencies: [
        // One exact version: the library of Odin.
        .package(
            url: "https://github.com/iRavenIO/odin-swift.git",
            exact: "0.6.1")
    ],
    targets: [
        .target(
            name: "AviaryAccount", dependencies: [.product(name: "Odin", package: "odin-swift")],
            exclude: ["README.md"]),
        .testTarget(
            name: "AviaryAccountTests",
            dependencies: ["AviaryAccount", .product(name: "Odin", package: "odin-swift")]),
    ],
    swiftLanguageModes: [.v6]
)
