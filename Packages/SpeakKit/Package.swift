// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "SpeakKit",
  platforms: [.macOS(.v26)],
  products: [.library(name: "SpeakKit", targets: ["SpeakKit"])],
  targets: [
    .target(name: "SpeakKit"),
    .testTarget(name: "SpeakKitTests", dependencies: ["SpeakKit"]),
  ]
)
