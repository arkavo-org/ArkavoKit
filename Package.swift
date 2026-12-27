// swift-tools-version:6.4
import PackageDescription

// Every target builds warning-free: warnings are errors. CI's scripts/check-warnings.py also
// fails on the warnings the compiler keeps as warnings regardless.
let sharedSwiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
]

// Targets with deprecated calls kept on purpose (scripts/warning-allowlist.txt): deprecations
// stay warnings there so the build succeeds, and the allowlist pins each one.
let pinnedDeprecationSwiftSettings: [SwiftSetting] = sharedSwiftSettings + [
    .treatWarning("DeprecatedDeclaration", as: .warning),
]

let package = Package(
    name: "ArkavoKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v27)
    ],
    products: [
        .library(
            name: "ArkavoKit",
            targets: ["ArkavoKit"]
        ),
        // Identity and distribution without the recorder, streaming and A2A targets,
        // which reference camera, microphone and screen-capture APIs.
        .library(
            name: "ArkavoSocial",
            targets: ["ArkavoSocial"]
        ),
        .library(
            name: "ArkavoC2PA",
            targets: ["ArkavoC2PA"]
        ),
        // Verify-only C2PA product for viewers (e.g. arkavo-ios): zero third-party
        // dependencies and no signing client or token-handling code.
        .library(
            name: "ArkavoC2PAVerify",
            targets: ["ArkavoC2PAVerify"]
        ),
        .library(
            name: "ArkavoStore",
            targets: ["ArkavoStore"]
        ),
        // The creator catalog formats Creator writes and the viewer reads. No network and no keys; OpenTDFKit
        // only to read a ZTDF's manifest.
        .library(
            name: "ArkavoCatalog",
            targets: ["ArkavoCatalog"]
        ),
        // Protecting, publishing and listing a creator's recordings. Only an app that publishes links it: a viewer
        // needs ArkavoCatalog alone.
        .library(
            name: "ArkavoPublishing",
            targets: ["ArkavoPublishing"]
        ),
        .executable(
            name: "ntdf-test",
            targets: ["NTDFTestCLI"]
        ),
        .executable(
            name: "tdf-fetch",
            targets: ["TDFFetchCLI"]
        ),
        .executable(
            name: "c2pa-test",
            targets: ["C2PATestCLI"]
        ),
        .executable(
            name: "c2pa-sign",
            targets: ["C2PASignCLI"]
        ),
        .executable(
            name: "c2pa-verify",
            targets: ["C2PAVerifyCLI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/arkavo-org/OpenTDFKit", from: "7.0.0"),
        .package(url: "https://github.com/arkavo-org/iroh-swift", from: "0.10.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation", from: "0.9.21"),
        .package(url: "https://github.com/arkavo-org/ArkavoMediaKit", from: "0.8.0")
    ],
    targets: [
        .target(
            name: "ArkavoKit",
            dependencies: [
                "ArkavoA2A",
                "ArkavoSocial",
                "ArkavoContent",
                "ArkavoMedia",
                "ArkavoRecorder",
                "ArkavoStreaming"
            ],
            swiftSettings: sharedSwiftSettings
        ),
        // Named ArkavoA2A so the target does not collide with
        // arkavo-ai/arkavo-agent's ArkavoAgent module (Gemma inference).
        .target(
            name: "ArkavoA2A",
            dependencies: ["ArkavoSocial"],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoSocial",
            dependencies: [
                "OpenTDFKit",
                .product(name: "IrohSwift", package: "iroh-swift"),
                "ZIPFoundation",
                .product(name: "ArkavoMediaKit", package: "ArkavoMediaKit"),
            ],
            swiftSettings: pinnedDeprecationSwiftSettings
        ),
        .target(
            name: "ArkavoContent",
            dependencies: [],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoMedia",
            dependencies: [],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoRecorder",
            dependencies: ["ArkavoMedia", "ArkavoStreaming"],
            swiftSettings: pinnedDeprecationSwiftSettings
        ),
        .target(
            name: "ArkavoStreaming",
            dependencies: ["ArkavoMedia", "OpenTDFKit"],
            swiftSettings: pinnedDeprecationSwiftSettings
        ),
        .testTarget(
            name: "ArkavoKitTests",
            dependencies: [
                "ArkavoKit",
                "ArkavoA2A",
                "ArkavoRecorder",
                "ArkavoStreaming",
                "ArkavoMedia",
                "ArkavoSocial",
                "ArkavoCatalog",
                .product(name: "ArkavoMediaKit", package: "ArkavoMediaKit"),
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoC2PAVerify",
            dependencies: [],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoC2PA",
            dependencies: ["ArkavoC2PAVerify"],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ArkavoC2PATests",
            dependencies: ["ArkavoC2PA", "C2PAVerifyCLI"],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ArkavoC2PATestsVerifyOnly",
            dependencies: ["ArkavoC2PAVerify"],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoCatalog",
            dependencies: ["OpenTDFKit"],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ArkavoCatalogTests",
            dependencies: ["ArkavoCatalog", "OpenTDFKit", "ZIPFoundation"],
            // Read from the source tree, so the node's tests can read the same file.
            exclude: ["Vectors"],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoPublishing",
            dependencies: [
                "ArkavoCatalog",
                "OpenTDFKit",
                "ZIPFoundation",
                .product(name: "ArkavoMediaKit", package: "ArkavoMediaKit"),
                .product(name: "IrohSwift", package: "iroh-swift"),
            ],
            exclude: ["README.md"],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ArkavoPublishingTests",
            dependencies: [
                "ArkavoPublishing",
                "ArkavoCatalog",
                "OpenTDFKit",
                "ZIPFoundation",
                .product(name: "ArkavoMediaKit", package: "ArkavoMediaKit"),
                .product(name: "IrohSwift", package: "iroh-swift"),
            ],
            // Read from the source tree, as ArkavoCatalogTests reads its vectors.
            exclude: ["Golden"],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ArkavoStore",
            dependencies: [],
            exclude: ["StoreKitConfiguration.storekit"],
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "NTDFTestCLI",
            dependencies: ["ArkavoStreaming", "ArkavoMedia", "OpenTDFKit"],
            swiftSettings: pinnedDeprecationSwiftSettings
        ),
        .executableTarget(
            name: "TDFFetchCLI",
            dependencies: [
                "ArkavoSocial",
                .product(name: "IrohSwift", package: "iroh-swift"),
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "C2PATestCLI",
            dependencies: ["ArkavoC2PA"],
            swiftSettings: sharedSwiftSettings,
            linkerSettings: [
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .executableTarget(
            name: "C2PASignCLI",
            dependencies: ["ArkavoC2PA"],
            swiftSettings: sharedSwiftSettings
        ),
        .executableTarget(
            name: "C2PAVerifyCLI",
            dependencies: ["ArkavoC2PAVerify"],
            swiftSettings: sharedSwiftSettings
        ),
    ]
)
