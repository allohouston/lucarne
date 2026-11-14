// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Engine",
    defaultLocalization: "fr",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Engine", targets: ["Engine"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/MongoKitten.git", from: "7.16.3"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
        .package(url: "https://github.com/orlandos-nl/BSON.git", from: "8.0.9"),
        .package(url: "https://github.com/orlandos-nl/DNSClient.git", from: "2.7.0"),
    ],
    targets: [
        .target(
            name: "Engine",
            dependencies: [
                .product(name: "MongoKitten", package: "MongoKitten"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "BSON", package: "BSON"),
                .product(name: "DNSClient", package: "DNSClient"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "EngineTests", dependencies: ["Engine"]),
    ]
)
