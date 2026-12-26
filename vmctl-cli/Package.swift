// swift-tools-version: 5.9
import PackageDescription

// What only one platform can build is in a folder named after it
#if os(macOS)
let kitExcludes: [String] = []
let cliExcludes = ["Linux"]
#else
let kitExcludes = ["Mac"]
let cliExcludes = ["Mac"]
#endif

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
        .target(name: "VMCtlKit", dependencies: ["Yams"], exclude: kitExcludes),
        .executableTarget(name: "vmctl-cli", dependencies: [
            "VMCtlKit",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ], exclude: cliExcludes),
        .testTarget(name: "VMCtlKitTests", dependencies: ["VMCtlKit"]),
    ]
)
