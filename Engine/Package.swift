// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Engine",
    defaultLocalization: "fr",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Engine", targets: ["Engine"]),
        // The stdio relay of the MCP server, for clients that only launch a process (Claude Desktop).
        .executable(name: "lucarne-mcp", targets: ["LucarneMCPRelay"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/MongoKitten.git", from: "7.16.3"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", from: "0.12.1"),
        .package(url: "https://github.com/orlandos-nl/BSON.git", from: "8.0.9"),
        .package(url: "https://github.com/orlandos-nl/DNSClient.git", from: "2.7.0"),
        // BoringSSL, already used by Citadel: reads PEM keys and signs with RSA.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3"),
        // Already resolved through MongoKitten: the HTTP server of the MCP endpoint.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.104.0"),
    ],
    targets: [
        .target(
            name: "Engine",
            dependencies: [
                .product(name: "MongoKitten", package: "MongoKitten"),
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "BSON", package: "BSON"),
                .product(name: "DNSClient", package: "DNSClient"),
                // Brings CCryptoBoringSSL, its C module, as Citadel does: swift-crypto does not export it as a product.
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "LucarneMCPRelay"),
        .testTarget(name: "EngineTests", dependencies: ["Engine"]),
    ]
)
