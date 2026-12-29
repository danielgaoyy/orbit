// swift-tools-version: 6.0
import PackageDescription

#if os(macOS) || os(iOS)
let packageProducts: [Product] = [
    .library(name: "OrbitAppleLogic", targets: ["OrbitAppleLogic"]),
    .library(name: "OrbitCoreFFI", targets: ["OrbitCoreFFI"]),
    .library(name: "OrbitAppleDesign", targets: ["OrbitAppleDesign"]),
    .library(name: "OrbitAppleCore", targets: ["OrbitAppleCore"]),
]
#else
let packageProducts: [Product] = [
    .library(name: "OrbitAppleLogic", targets: ["OrbitAppleLogic"]),
]
#endif

var packageTargets: [Target] = [
    // Pure Swift domain logic, 2D/iPhone Duo layout engine, SidePanelScope model,
    // Keychain policy, and platform service contracts.
    // Compiler-verified under Swift 6 strict concurrency on both macOS and Linux.
    .target(
        name: "OrbitAppleLogic",
        path: "Sources/OrbitAppleLogic",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
    .testTarget(
        name: "OrbitAppleLogicTests",
        dependencies: ["OrbitAppleLogic"],
        path: "Tests/OrbitAppleLogicTests",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
]

#if os(macOS) || os(iOS)
packageTargets.append(contentsOf: [
    .target(
        name: "OrbitEngineCFFI",
        path: "Sources/OrbitEngineCFFI",
        publicHeadersPath: "include"
    ),
    .target(
        name: "orbit_ffi_uniffiFFI",
        path: "Sources/orbit_ffi_uniffiFFI",
        publicHeadersPath: "include"
    ),
    .target(
        name: "OrbitCoreFFI",
        dependencies: ["orbit_ffi_uniffiFFI", "OrbitEngineCFFI"],
        path: "Sources/OrbitCoreFFI",
        swiftSettings: [
            .swiftLanguageMode(.v5),
        ]
    ),
    .target(
        name: "OrbitAppleDesign",
        dependencies: ["OrbitAppleLogic"],
        path: "Sources/OrbitAppleDesign",
        resources: [
            .process("Resources"),
        ],
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
    .target(
        name: "OrbitAppleCore",
        dependencies: [
            "OrbitAppleLogic",
            "OrbitEngineCFFI",
            "OrbitCoreFFI",
            "OrbitAppleDesign",
        ],
        path: "Sources/OrbitAppleCore",
        swiftSettings: [
            .swiftLanguageMode(.v5),
            .enableUpcomingFeature("StrictConcurrency"),
        ]
    ),
    .testTarget(
        name: "OrbitAppleDesignTests",
        dependencies: ["OrbitAppleLogic", "OrbitAppleDesign"],
        path: "Tests/OrbitAppleDesignTests",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
])
#endif

let package = Package(
    name: "OrbitAppleKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: packageProducts,
    targets: packageTargets
)
