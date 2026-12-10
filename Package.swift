// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Unspool",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Unspool", targets: ["Unspool"]),
        .executable(name: "unspool-cli", targets: ["unspool-cli"]),
        .library(name: "UnspoolCore", targets: ["UnspoolCore"]),
    ],
    targets: [
        .target(name: "UnspoolCore"),
        .executableTarget(name: "Unspool", dependencies: ["UnspoolCore"]),
        .executableTarget(name: "unspool-cli", dependencies: ["UnspoolCore"]),
        .testTarget(name: "UnspoolCoreTests", dependencies: ["UnspoolCore"], resources: [.copy("Fixtures")]),
    ]
)
