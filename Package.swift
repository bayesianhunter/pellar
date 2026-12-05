// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Pellar",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "pellar", targets: ["pellar"]),
    ],
    dependencies: [
        // CommandCatalog adapts ArgumentParser's versioned help metadata.
        // Pin the already-resolved version so upgrades exercise that adapter.
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.0"),
    ],
    targets: [
        // Contract + recoverability layer: envelope/error/output contract,
        // immutable plan, append-only journal, and adapter-driven execution engine.
        .target(name: "PellarCore", exclude: ["Resources"]),

        // ASC layer: ES256 JWT signing, URLSession transport, typed API
        // client, credential discovery, and the shared doctor pipeline.
        .target(name: "PellarASC", dependencies: ["PellarCore"]),

        // Execution layer: the only target allowed to import swift-subprocess.
        // All public command types remain Core-owned types.
        .target(
            name: "PellarExecution",
            dependencies: [
                "PellarCore",
                "PellarASC",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ]
        ),

        // CLI adapters over the shared catalog, clients and execution services.
        .target(
            name: "PellarCLI",
            dependencies: [
                "PellarCore",
                "PellarASC",
                "PellarExecution",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        .executableTarget(name: "pellar", dependencies: ["PellarCLI"]),

        .target(name: "PellarDevelopment", path: "Tools/PellarDevelopment"),
        .executableTarget(name: "pellar-dev", dependencies: ["PellarDevelopment"], path: "Tools/pellar-dev"),
        .testTarget(name: "PellarDevelopmentTests", dependencies: ["PellarDevelopment"]),

        .testTarget(
            name: "PellarCoreTests",
            dependencies: ["PellarCore", "PellarASC"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "PellarASCTests",
            dependencies: ["PellarASC"]
        ),
        .testTarget(
            name: "PellarExecutionTests",
            dependencies: ["PellarExecution", "PellarCLI"]
        ),
        .testTarget(
            name: "PellarCLITests",
            dependencies: [
                "PellarCLI", "PellarASC", "PellarExecution",
            ]
        ),
    ]
)
