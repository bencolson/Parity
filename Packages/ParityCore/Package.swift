// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ParityCore",
    // iOS is for ParityCompanionProtocol only; ParityCore itself needs macOS (IOKit, FSEvents).
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ParityCore", targets: ["ParityCore"]),
        .library(name: "ParityCompanionProtocol", targets: ["ParityCompanionProtocol"]),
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
        // Shared by the Mac app and Parity for iOS: snapshot, alert and command types, pairing and
        // end-to-end encryption. Foundation and CryptoKit only.
        .target(name: "ParityCompanionProtocol"),
        .executableTarget(
            name: "ParityBench",
            dependencies: ["ParityCore"]
        ),
        .testTarget(name: "ParityCoreTests", dependencies: ["ParityCore"]),
        .testTarget(name: "ParityCompanionProtocolTests", dependencies: ["ParityCompanionProtocol"]),
    ]
)
