// swift-tools-version:6.3
import PackageDescription

let package = Package(
    name: "NexaWalRates",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "NexaWalRates", targets: ["NexaWalRates"])],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
        // Already present transitively in Package.resolved; now used directly for bounded streaming.
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.36.2"),
    ],
    targets: [
        .target(
            name: "RatesCore",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
            ]
        ),
        .executableTarget(
            name: "NexaWalRates",
            dependencies: ["RatesCore", .product(name: "Vapor", package: "vapor")]
        ),
        .testTarget(name: "RatesCoreTests", dependencies: [
            "RatesCore", .product(name: "AsyncHTTPClient", package: "async-http-client"),
        ]),
    ]
)
