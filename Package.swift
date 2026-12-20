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
        // What crosses between the app and the VM host. The two sides never
        // depend on each other: `catflap check` reads each binary for that.
        .target(name: "CatflapShared"),
        .target(name: "CatflapCore", dependencies: ["CatflapShared"]),
        .target(name: "CatflapHost", dependencies: ["CatflapShared"]),
        .target(name: "CatflapMenu", dependencies: ["CatflapCore"]),
        .target(name: "CatflapMenuUI", dependencies: ["CatflapCore", "CatflapMenu"]),
        .executableTarget(name: "catflap", dependencies: ["CatflapCore", "CatflapMenuUI"]),
        .executableTarget(name: "catflap-vmhost", dependencies: ["CatflapHost"]),
        .testTarget(name: "CatflapCoreTests", dependencies: ["CatflapShared", "CatflapCore", "CatflapHost", "CatflapMenu"]),
        .testTarget(name: "CatflapMenuUITests", dependencies: ["CatflapShared", "CatflapCore", "CatflapMenuUI"]),
    ]
)
