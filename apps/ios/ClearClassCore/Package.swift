// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ClearClassCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ClearClassCore", targets: ["ClearClassCore"])
    ],
    targets: [
        .target(name: "ClearClassCore", path: "Sources/ClearClassCore"),
        .testTarget(name: "ClearClassCoreTests", dependencies: ["ClearClassCore"])
    ]
)
