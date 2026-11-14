// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QCDocker",
    platforms: [.iOS("18.1"), .macOS(.v14)],
    products: [
        .library(name: "QCCore", targets: ["QCCore"]),
        .library(name: "SynologyKit", targets: ["SynologyKit"]),
        .library(name: "FnOSKit", targets: ["FnOSKit"]),
        .executable(name: "nas-probe", targets: ["NASProbe"])
    ],
    targets: [
        .target(name: "QCCore"),
        .target(name: "SynologyKit", dependencies: ["QCCore"]),
        .target(name: "FnOSKit", dependencies: ["QCCore"]),
        .executableTarget(name: "NASProbe", dependencies: ["QCCore", "SynologyKit", "FnOSKit"]),
        .testTarget(name: "SynologyKitTests", dependencies: ["SynologyKit"]),
        .testTarget(name: "NASProbeTests", dependencies: ["NASProbe"]),
        .testTarget(name: "FnOSKitTests", dependencies: ["FnOSKit"])
    ]
)
