// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Mini2SBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Mini2SBar", path: "Sources/Mini2SBar")
    ]
)
