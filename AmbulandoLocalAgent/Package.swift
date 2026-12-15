// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AmbulandoLocalAgent",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "AmbulandoFxHelper", targets: ["AmbulandoFxHelper"]),
        .library(name: "AmbulandoLocalAgent", targets: ["AmbulandoLocalAgent"]),
        .executable(name: "AmbulandoAgentHost", targets: ["AmbulandoAgentHost"]),
    ],
    dependencies: [
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1", exact: "0.23.2"),
    ],
    targets: [
        .target(name: "FxProtocol"),
        .executableTarget(name: "AmbulandoFxHelper", dependencies: ["FxProtocol"]),
        .target(
            name: "AmbulandoLocalAgent",
            dependencies: [
                "FxProtocol",
                .product(name: "P256K", package: "swift-secp256k1"),
            ],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "AmbulandoAgentHost",
            dependencies: ["AmbulandoLocalAgent"]
        ),
        .testTarget(
            name: "AmbulandoLocalAgentTests",
            dependencies: ["AmbulandoLocalAgent"]
        ),
    ]
)
