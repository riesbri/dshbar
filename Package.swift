// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DshBar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DshBar", targets: ["DshBar"]),
        .executable(name: "dshbar-cli", targets: ["DshBarCLI"]),
        .executable(name: "dshbar-status-writer", targets: ["DshBarStatusWriter"]),
        .executable(name: "DshBarWidget", targets: ["DshBarWidget"]),
    ],
    targets: [
        .target(name: "DshBarCore"),
        .executableTarget(name: "DshBar", dependencies: ["DshBarCore"]),
        .executableTarget(name: "DshBarCLI", dependencies: ["DshBarCore"]),
        .executableTarget(name: "DshBarStatusWriter", dependencies: ["DshBarCore"]),
        .executableTarget(name: "DshBarWidget", dependencies: ["DshBarCore"]),
        .testTarget(name: "DshBarCoreTests", dependencies: ["DshBarCore"]),
    ],
    swiftLanguageModes: [.v5]
)
