// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ThreadUpdater",
    platforms: [.macOS("15.4")],
    targets: [
        // Logique pure (firmware, en-tête OTA, calculs BDX, suivi des mises à jour) : testable sans objet.
        .target(
            name: "ThreadUpdaterCore",
            path: "Sources/ThreadUpdaterCore"
        ),
        .executableTarget(
            name: "ThreadUpdater",
            dependencies: ["ThreadUpdaterCore"],
            path: "Sources/ThreadUpdater",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("Matter")]
        ),
        .testTarget(
            name: "ThreadUpdaterCoreTests",
            dependencies: ["ThreadUpdaterCore"],
            path: "Tests/ThreadUpdaterCoreTests"
        ),
    ]
)
