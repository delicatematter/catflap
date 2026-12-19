// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Catflap",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CatflapCore", targets: ["CatflapCore"]),
        .executable(name: "catflap", targets: ["catflap"]),
        .executable(name: "catflap-vmhost", targets: ["catflap-vmhost"]),
    ],
    targets: [
        .target(name: "CatflapCore"),
        .target(name: "CatflapMenu", dependencies: ["CatflapCore"]),
        .executableTarget(name: "catflap", dependencies: ["CatflapCore", "CatflapMenu"]),
        .executableTarget(name: "catflap-vmhost", dependencies: ["CatflapCore"]),
        .testTarget(name: "CatflapCoreTests", dependencies: ["CatflapCore"]),
    ]
)
