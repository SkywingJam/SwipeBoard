// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SwipeBoard",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "SwipeCore"),
        .executableTarget(name: "SwipeBoard", dependencies: ["SwipeCore"]),
        .executableTarget(name: "swipecheck", dependencies: ["SwipeCore"]),
    ]
)
