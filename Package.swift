// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ScanToMac",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "ScanToMac",
            path: "Sources/ScanToMac"
        ),
        .testTarget(
            name: "ScanToMacTests",
            dependencies: ["ScanToMac"],
            path: "Tests/ScanToMacTests"
        ),
    ]
)
