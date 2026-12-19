// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScreenSwoop",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        // Direct distribution (Client + Full Host, Developer ID + Notarization)
        .executable(name: "ScreenSwoop", targets: ["ScreenSwoopDirect"]),
        // Store has no dependency on the local host implementation.
        .executable(name: "ScreenSwoopStore", targets: ["ScreenSwoopStore"]),
        .library(name: "ScreenSwoopCommon", targets: ["ScreenSwoopCommon"]),
        .library(name: "SwiftDesk", targets: ["SwiftDesk"])
    ],
    dependencies: [
        .package(path: "../Packages/SwiftDeskKit")
    ],
    targets: [
        // Shared localization, styling, distribution profile, and resources.
        // Zero dependency on SwiftDeskClient or SwiftDeskHostFull.
        .target(
            name: "ScreenSwoopCommon",
            dependencies: [
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopCommon",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Shared Client + Host UI library (used by Direct and Store).
        // Zero dependency on SwiftDeskHostFull!
        .target(
            name: "SwiftDesk",
            dependencies: [
                "ScreenSwoopCommon",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskClient", package: "SwiftDeskKit")
            ],
            path: "Sources/SwiftDesk",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ScreenSwoopHosting",
            dependencies: [
                "ScreenSwoopCommon",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostFull", package: "SwiftDeskKit")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ScreenSwoopUpdates",
            dependencies: ["ScreenSwoopCommon"],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "ScreenSwoopUpdatesTests",
            dependencies: ["ScreenSwoopUpdates"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Direct executable: Client + Full Host + WindowMover + updater
        .executableTarget(
            name: "ScreenSwoopDirect",
            dependencies: [
                "ScreenSwoopUpdates",
                "ScreenSwoopHosting",
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostFull", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopDirect",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Sandboxed client
        .executableTarget(
            name: "ScreenSwoopStore",
            dependencies: [
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopStore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SwiftDeskTests",
            dependencies: [
                "ScreenSwoopHosting",
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskClient", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit")
            ],
            path: "Tests/SwiftDeskTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
