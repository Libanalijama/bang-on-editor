// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BangOnEditor",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BangOnEditor", targets: ["BangOnEditor"]),
        .executable(name: "boe", targets: ["boe"]),
        .library(name: "CutEngine", targets: ["CutEngine"]),
    ],
    targets: [
        .target(name: "CutEngine"),
        .executableTarget(name: "boe", dependencies: ["CutEngine"]),
        .executableTarget(name: "BangOnEditor", dependencies: ["CutEngine"]),
        .testTarget(name: "CutEngineTests", dependencies: ["CutEngine"]),
    ]
)
