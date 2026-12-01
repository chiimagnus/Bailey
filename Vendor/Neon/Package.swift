// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "Neon",
    platforms: [.macOS("14.0")],
    products: [.library(name: "TreeSitterClient", targets: ["TreeSitterClient"])],
    dependencies: [
        .package(path: "../SwiftTreeSitter"),
        .package(url: "https://github.com/tree-sitter/tree-sitter", .upToNextMinor(from: "0.25.0")),
        .package(url: "https://github.com/ChimeHQ/Rearrange", from: "1.6.0"),
    ],
    targets: [
        .target(name: "TreeSitterClient", dependencies: [
            "Rearrange", "SwiftTreeSitter", .product(name: "TreeSitter", package: "tree-sitter"),
        ]),
    ]
)
