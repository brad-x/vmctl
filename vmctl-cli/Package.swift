// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "vmctl",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "VMCtlKit", targets: ["VMCtlKit"]),
        .executable(name: "vmctl-cli", targets: ["vmctl-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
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
