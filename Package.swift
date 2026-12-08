// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "apple-intelligence-bridge",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "apple-intelligence-bridge",
            path: "Sources"
        )
    ]
)