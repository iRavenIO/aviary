// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AviaryAccount",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "AviaryAccount", targets: ["AviaryAccount"])
    ],
    dependencies: [
        // Pinned by revision: the library of Odin.
        .package(
            url: "https://github.com/iRavenIO/odin-swift.git",
            revision: "0d6b1c4ce7e6bd6c8b3425d79eb8b8bee5b490a1")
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
