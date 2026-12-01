// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SwiftTreeSitter",
    platforms: [.macOS(.v10_13)],
    products: [.library(name: "SwiftTreeSitter", targets: ["SwiftTreeSitter"])],
    dependencies: [
        .package(url: "https://github.com/tree-sitter/tree-sitter", .upToNextMinor(from: "0.25.0"))
    ],
    targets: [
        .target(
            name: "SwiftTreeSitter",
            dependencies: [.product(name: "TreeSitter", package: "tree-sitter")],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        )
    ]
)
