// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Catflap",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CatflapCore", targets: ["CatflapCore"]),
        .executable(name: "catflap", targets: ["catflap"]),
    ],
    targets: [
        .target(name: "CatflapCore"),
        .executableTarget(name: "catflap", dependencies: ["CatflapCore"]),
        .testTarget(name: "CatflapCoreTests", dependencies: ["CatflapCore"]),
    ]
)
