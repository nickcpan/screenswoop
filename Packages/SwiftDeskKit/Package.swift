// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftDeskKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        // Pure public core: protocol, crypto, QUIC/Relay transport, codecs, Metal renderer, capabilities.
        .library(
            name: "SwiftDeskCore",
            targets: ["SwiftDeskCore"]
        ),
        // Client session engine (macOS Direct, macOS Store, iOS/iPadOS Mobile). Zero Host dependencies.
        .library(
            name: "SwiftDeskClient",
            targets: ["SwiftDeskClient"]
        ),
        // Runtime-agnostic host session server and HostRuntime protocols. Zero private APIs.
        .library(
            name: "SwiftDeskHostCore",
            targets: ["SwiftDeskHostCore"]
        ),
        // Full macOS host (CGVirtualDisplay, CGSConfigureDisplayEnabled, WindowRelocator, InputInjector,
        // LockScreenController). Compiled into Direct.
        .library(
            name: "SwiftDeskHostFull",
            targets: ["SwiftDeskHostFull"]
        ),
        // Backward-compatible umbrella (Core + Client + HostCore ONLY — never includes HostFull).
        .library(
            name: "SwiftDeskKit",
            targets: ["SwiftDeskKit"]
        )
    ],
    targets: [
        .target(
            name: "SwiftDeskCore",
            path: "Sources/SwiftDeskCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "SwiftDeskClient",
            dependencies: ["SwiftDeskCore"],
            path: "Sources/SwiftDeskClient",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "SwiftDeskHostCore",
            dependencies: ["SwiftDeskCore"],
            path: "Sources/SwiftDeskHostCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "SwiftDeskHostFull",
            dependencies: ["SwiftDeskCore", "SwiftDeskHostCore"],
            path: "Sources/SwiftDeskHostFull",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "SwiftDeskKit",
            dependencies: ["SwiftDeskCore", "SwiftDeskClient", "SwiftDeskHostCore"],
            path: "Sources/SwiftDeskKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SwiftDeskKitTests",
            dependencies: [
                "SwiftDeskKit",
                "SwiftDeskCore",
                "SwiftDeskClient",
                "SwiftDeskHostCore",
                "SwiftDeskHostFull"
            ],
            path: "Tests/SwiftDeskKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
