// swift-tools-version: 5.9
import PackageDescription

var targets: [Target] = [
    .target(name: "PassCore", path: "Core"),
    .testTarget(name: "PassCoreTests", dependencies: ["PassCore"], path: "CoreTests")
]
#if os(macOS)
targets += [
    .executableTarget(name: "Pass", dependencies: ["PassCore"], path: "Sources"),
    .testTarget(name: "PassTests", dependencies: ["Pass"], path: "Tests", exclude: ["PrivacyCheckTests.py"])
]
#endif

let package = Package(
    name: "Pass",
    platforms: [.macOS(.v13)],
    products: [.library(name: "PassCore", targets: ["PassCore"])],
    targets: targets
)
