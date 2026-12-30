// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AmbulandoCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "RoutineStorage", targets: ["RoutineStorage"]),
        .library(name: "AmbulandoCore", targets: ["AmbulandoCore"]),
        .library(name: "AmbulandoSyncCrypto", targets: ["AmbulandoSyncCrypto"]),
    ],
    dependencies: [
        // Same pinned secp256k1 implementation as the shipped NoteToSelf app.
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1", exact: "0.23.2"),
        // NIP-49 needs scrypt and XChaCha20-Poly1305, which neither CryptoKit nor swift-secp256k1 has. swift-sodium's Clibsodium
        // xcframework is a SODIUM_LIBRARY_MINIMAL build without scrypt, so it cannot be used; CryptoSwift ships both primitives.
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift", exact: "1.9.0"),
    ],
    targets: [
        .target(name: "RoutineStorage"),
        .target(name: "AmbulandoMemo"),
        .target(
            name: "AmbulandoSyncCrypto",
            dependencies: [
                .product(name: "P256K", package: "swift-secp256k1"),
            ]
        ),
        .target(
            name: "AmbulandoCore",
            dependencies: [
                "AmbulandoSyncCrypto",
                "RoutineStorage",
                "AmbulandoMemo",
                .product(name: "P256K", package: "swift-secp256k1"),
                .product(name: "CryptoSwift", package: "CryptoSwift"),
            ],
            resources: [.copy("TypedInbox/Resources/ambulando-quick-data-v11.json"), .copy("TypedInbox/Resources/ambulando-local-routines-v10.json"), .copy("TypedInbox/Resources/ambulando-remote-agents-v9.json"), .copy("TypedInbox/Resources/ambulando-routine-step-data-v8.json"), .copy("TypedInbox/Resources/ambulando-routines-v6.json"), .copy("AgentDefinitions/Resources/ambulando-agents-v7.json"), .copy("FreshCore/Resources/ambulando-core-v1.json"), .copy("FreshCore/Resources/ambulando-core-v1-60.json"), .copy("TypedInbox/Resources/ambulando-typed-inbox-v1.json"), .copy("TypedInbox/Resources/inbox-channel-defaults.md"), .copy("TypedInbox/ChiefOfStaff/Resources/ambulando-typed-chief-of-staff-v1.json")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "AmbulandoSyncCryptoTests", dependencies: ["AmbulandoSyncCrypto"]),
        .testTarget(name: "AmbulandoCoreTests", dependencies: ["AmbulandoCore", "AmbulandoSyncCrypto"], exclude: ["Fixtures"]),
    ]
)
