// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Debrief",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Debrief", path: "Sources/Debrief")
    ]
)
