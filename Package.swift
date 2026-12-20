// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RedmiBudsBar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "RedmiBudsBar", targets: ["RedmiBudsLauncher"]),
        .executable(name: "RedmiBudsBarWatcher", targets: ["RedmiBudsWatcher"]),
        .executable(name: "RedmiBudsBarUI", targets: ["RedmiBudsBarUI"]),
        .executable(name: "budsctl", targets: ["BudsCLI"]),
    ],
    targets: [
        .target(
            name: "BudsCore",
            linkerSettings: [.linkedFramework("IOBluetooth")]
        ),
        .target(name: "MediaCore"),
        .executableTarget(
            name: "RedmiBudsLauncher",
            path: "Sources/RedmiBudsLauncher",
            cSettings: [.unsafeFlags(["-Os"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"])]
        ),
        .executableTarget(
            name: "RedmiBudsWatcher",
            path: "Sources/RedmiBudsWatcher",
            cSettings: [.unsafeFlags(["-fobjc-arc", "-Oz"])],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("IOBluetooth"),
                .unsafeFlags(["-Xlinker", "-dead_strip"]),
            ]
        ),
        .executableTarget(
            name: "RedmiBudsBarUI",
            dependencies: ["BudsCore", "MediaCore"],
            path: "Sources/RedmiBudsBarUI",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"])]
        ),
        .executableTarget(
            name: "BudsCLI",
            dependencies: ["BudsCore"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"])]
        ),
        .testTarget(name: "BudsCoreTests", dependencies: ["BudsCore"]),
        .testTarget(name: "MediaCoreTests", dependencies: ["MediaCore"]),
        .testTarget(name: "RedmiBudsBarUITests", dependencies: ["RedmiBudsBarUI", "BudsCore", "MediaCore"]),
    ],
    swiftLanguageModes: [.v5]
)
