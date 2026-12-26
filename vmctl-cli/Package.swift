// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "vmctl",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "VMCtlKit", targets: ["VMCtlKit"]),
        .executable(name: "vmctl-cli", targets: ["vmctl-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.2.0"),
    ],
    targets: [
        .target(name: "VMCtlKit", dependencies: ["Yams"]),
        .executableTarget(name: "vmctl-cli", dependencies: [
            "VMCtlKit",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
    ]
)
