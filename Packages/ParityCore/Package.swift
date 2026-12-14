// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ParityCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ParityCore", targets: ["ParityCore"]),
        .executable(name: "parity-bench", targets: ["ParityBench"]),
    ],
    targets: [
        .target(name: "CParityHash"),
        // Zero external dependencies: CR3 parsing, xxHash64, matching, repair, SQLite index.
        .target(
            name: "ParityCore",
            dependencies: ["CParityHash"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "ParityBench",
            dependencies: ["ParityCore"]
        ),
        .testTarget(name: "ParityCoreTests", dependencies: ["ParityCore"]),
    ]
)
