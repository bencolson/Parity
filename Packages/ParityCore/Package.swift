// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ParityCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ParityCore", targets: ["ParityCore"]),
    ],
    targets: [
        // Zero external dependencies: CR3 parsing, xxHash64, matching, repair, SQLite index.
        .target(name: "ParityCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "ParityCoreTests", dependencies: ["ParityCore"]),
    ]
)
