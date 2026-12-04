// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "CoreXLSXData",
  platforms: [.macOS(.v13)],
  products: [.library(name: "CoreXLSXData", targets: ["CoreXLSXData"])],
  dependencies: [.package(url: "https://github.com/maxdesiatov/XMLCoder.git", exact: "0.18.2")],
  targets: [.target(name: "CoreXLSXData", dependencies: [.product(name: "XMLCoder", package: "XMLCoder")])]
)
