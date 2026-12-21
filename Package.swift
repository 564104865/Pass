// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Pass",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Pass", path: "Sources"),
        .testTarget(name: "PassTests", dependencies: ["Pass"], path: "Tests", exclude: ["PrivacyCheckTests.py"])
    ]
)
