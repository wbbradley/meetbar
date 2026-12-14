// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MeetBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MeetBar", path: "Sources/MeetBar")
    ]
)
