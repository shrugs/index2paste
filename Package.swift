// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "index2paste",
  platforms: [.macOS("26.0")],
  dependencies: [.package(url: "https://github.com/BradleyFarquharson/cohere-metal", branch: "main")],
  targets: [
    .executableTarget(name: "index2paste", dependencies: [.product(name: "CohereMetal", package: "cohere-metal")]),
  ],
  swiftLanguageModes: [.v5]
)
