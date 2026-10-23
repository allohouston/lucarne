// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Engine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Engine", targets: ["Engine"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/MongoKitten.git", from: "7.16.3"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
    ],
    targets: [
        .target(
            name: "Engine",
            dependencies: [
                .product(name: "MongoKitten", package: "MongoKitten"),
                .product(name: "Citadel", package: "Citadel"),
            ]
        ),
        .testTarget(name: "EngineTests", dependencies: ["Engine"]),
    ]
)
