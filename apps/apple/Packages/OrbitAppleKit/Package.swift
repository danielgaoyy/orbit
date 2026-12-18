// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OrbitAppleKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "OrbitAppleLogic", targets: ["OrbitAppleLogic"]),
        .library(name: "OrbitCoreFFI", targets: ["OrbitCoreFFI"]),
        .library(name: "OrbitAppleDesign", targets: ["OrbitAppleDesign"]),
        .library(name: "OrbitAppleCore", targets: ["OrbitAppleCore"]),
    ],
    targets: [
        // Pure Swift domain logic, 2D/iPhone Duo layout engine, SidePanelScope model,
        // Keychain policy, and platform service contracts.
        // Zero UIKit/AppKit/SwiftUI/FFI dependency so `swift test` runs on fresh clones
        // without compiling Rust.
        .target(
            name: "OrbitAppleLogic",
            path: "Sources/OrbitAppleLogic",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),

        // Pure C header module for Mozilla UniFFI scaffolding.
        // Static library slices are linked at the app target level via
        // `apps/apple/Frameworks/OrbitCoreFFI.xcframework` (headerless) so fresh clones
        // resolve and test `OrbitAppleLogic`/`OrbitAppleDesign` without Rust builds and
        // Xcode never hits duplicate modulemap definitions.
        .target(
            name: "orbit_ffi_uniffiFFI",
            path: "Sources/orbit_ffi_uniffiFFI",
            publicHeadersPath: "include"
        ),

        .target(
            name: "OrbitCoreFFI",
            dependencies: ["orbit_ffi_uniffiFFI"],
            path: "Sources/OrbitCoreFFI",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),

        // Cross-platform SwiftUI + CoreGraphics design system, Bundle.module localization,
        // and pure-CGImage vector rasterizers (zero UIKit dependency, zero FFI dependency).
        .target(
            name: "OrbitAppleDesign",
            dependencies: ["OrbitAppleLogic"],
            path: "Sources/OrbitAppleDesign",
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),

        // Shared reactive core runtime: fixed-concurrency OrbitCoreExecutor, non-blocking
        // OrbitCoreEventBridge, desktop open helpers, and FFI design bridges.
        .target(
            name: "OrbitAppleCore",
            dependencies: [
                "OrbitAppleLogic",
                "OrbitCoreFFI",
                "OrbitAppleDesign",
            ],
            path: "Sources/OrbitAppleCore",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),

        .testTarget(
            name: "OrbitAppleLogicTests",
            dependencies: ["OrbitAppleLogic"],
            path: "Tests/OrbitAppleLogicTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),

        .testTarget(
            name: "OrbitAppleDesignTests",
            dependencies: ["OrbitAppleLogic", "OrbitAppleDesign"],
            path: "Tests/OrbitAppleDesignTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
