// swift-tools-version: 6.0
import Foundation
import PackageDescription

let enableJSI = ProcessInfo.processInfo.environment["CHAMOIS_ENABLE_JSI"] == "1"
// Opt-in unsafe release flags (used by Chamois's own release CLI/benchmark builds).
// Kept off by default so downstream SwiftPM / Xcode packages can depend on Chamois by semver tag (`from: "0.3.0"`).
let enableFastBuild = ProcessInfo.processInfo.environment["CHAMOIS_FAST_BUILD"] == "1"
// Override with CHAMOIS_RN_JSI_PATH when building ChamoisJSI against a local React Native checkout.
let rnJsiPath = ProcessInfo.processInfo.environment["CHAMOIS_RN_JSI_PATH"]
    ?? "../react-native/packages/react-native/ReactCommon/jsi"

// Release CLI/benchmark builds (`CHAMOIS_FAST_BUILD=1`) skip Swift's dynamic exclusivity checks
// (`swift_beginAccess`). Debug builds, `swift test`, and default SwiftPM tag consumers keep
// standard safe flags with zero `unsafeFlags`.
// @ref LLP 0000#release-only-unchecked-exclusivity -- Release skips dynamic exclusivity checks under CHAMOIS_FAST_BUILD=1; Debug/tests and semver consumers stay unsafeFlags-free
let runtimeSwiftSettings: [SwiftSetting] = enableFastBuild
    ? [.unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release))]
    : []

let cAbiSettings: [CSetting] = [
    .define("_CRT_SECURE_NO_WARNINGS", .when(platforms: [.windows])),
    .define("NOMINMAX", .when(platforms: [.windows])),
    .define("CH_ENABLE_JIT", to: "1", .when(platforms: [.macOS, .linux])),
] + (enableFastBuild ? [
    // @ref LLP 0001#ieee-754-determinism -- DispatchABI.h already sets `#pragma STDC FP_CONTRACT OFF`; CHAMOIS_FAST_BUILD adds -O3 + explicit flags
    .unsafeFlags(["-O3", "-ffp-contract=off", "-fno-fast-math"]),
] : [])

let cliLinkerSettings: [LinkerSetting] = enableFastBuild
    ? [.unsafeFlags(["-Xlinker", "-headerpad", "-Xlinker", "0x400"], .when(platforms: [.macOS]))]
    : []

var products: [Product] = [
    .library(name: "Chamois", targets: ["Chamois"]),
    .library(name: "ChamoisRuntime", targets: ["ChamoisCore", "ChamoisVM", "ChamoisSeam"]),
    .library(name: "ChamoisWeb", targets: ["ChamoisWeb"]),
    .library(name: "ChamoisNode", targets: ["ChamoisNode"]),
    .library(name: "ChamoisCompile", targets: ["ChamoisCompile"]),
    .library(name: "ChamoisAOT", targets: ["ChamoisAOT"]),
    .library(name: "ChamoisInspector", targets: ["ChamoisInspector"]),
    .executable(name: "chamois", targets: ["ChamoisCLI"]),
    .executable(name: "chamois-bench", targets: ["ChamoisBench"]),
    .executable(name: "chamois-test262", targets: ["ChamoisTest262"]),
    .executable(name: "chamoisc", targets: ["ChamoisCompilerCLI"]),
]

var targets: [Target] = [
    .target(
        name: "CChamoisABI",
        publicHeadersPath: "include",
        cSettings: cAbiSettings,
        linkerSettings: [
            .linkedLibrary("m", .when(platforms: [.linux, .android])),
            .linkedLibrary("ws2_32", .when(platforms: [.windows])),
            .linkedLibrary("bcrypt", .when(platforms: [.windows])),
            .linkedLibrary("secur32", .when(platforms: [.windows])),
            .linkedLibrary("crypt32", .when(platforms: [.windows])),
            .linkedLibrary("ncrypt", .when(platforms: [.windows])),
        ]
    ),
    .target(
        name: "ChamoisCore",
        dependencies: ["CChamoisABI"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisVM",
        dependencies: ["CChamoisABI", "ChamoisCore"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisWeb",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisSeam",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisCompile",
        dependencies: ["ChamoisCore"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisAOT",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "Chamois",
        dependencies: ["ChamoisCore", "ChamoisVM", "ChamoisWeb", "ChamoisSeam", "ChamoisCompile", "ChamoisAOT"]
    ),
    .target(
        name: "ChamoisNode",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisWeb", "Chamois"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisInspector",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile"],
        swiftSettings: runtimeSwiftSettings
    ),
    .executableTarget(
        name: "ChamoisCLI",
        dependencies: ["CChamoisABI", "Chamois", "ChamoisNode", "ChamoisInspector"],
        swiftSettings: runtimeSwiftSettings,
        linkerSettings: cliLinkerSettings
    ),
    .executableTarget(
        name: "ChamoisBench",
        dependencies: ["CChamoisABI", "Chamois"]
    ),
    .executableTarget(
        name: "ChamoisTest262",
        dependencies: ["CChamoisABI", "Chamois"]
    ),
    .executableTarget(
        name: "ChamoisCompilerCLI",
        dependencies: ["ChamoisCore", "ChamoisCompile"],
        swiftSettings: runtimeSwiftSettings
    ),
    .testTarget(
        name: "ChamoisTests",
        dependencies: ["CChamoisABI", "Chamois", "ChamoisNode", "ChamoisInspector"]
    ),
    .testTarget(
        name: "ChamoisBenchmarks",
        dependencies: ["CChamoisABI", "Chamois"]
    ),
]

if enableJSI {
    products.append(contentsOf: [
        .library(name: "ChamoisJSI", targets: ["ChamoisJSI", "CChamoisJSI"]),
        .executable(name: "chamois-jsi-tests", targets: ["ChamoisJSITestRunner"]),
    ])
    targets.append(contentsOf: [
        .target(
            name: "ChamoisJSI",
            dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile", "ChamoisInspector"],
            swiftSettings: runtimeSwiftSettings
        ),
        .target(
            name: "CChamoisJSI",
            dependencies: ["CChamoisABI", "ChamoisJSI"],
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags(["-std=c++20", "-I\(rnJsiPath)"]),
            ]
        ),
        .executableTarget(
            name: "ChamoisJSITestRunner",
            dependencies: ["CChamoisJSI", "ChamoisJSI"],
            cxxSettings: [
                .headerSearchPath("gtest_shim"),
                .unsafeFlags([
                    "-std=c++20",
                    "-I\(rnJsiPath)",
                ]),
            ]
        ),
    ])
}

let package = Package(
    name: "Chamois",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: products,
    targets: targets
)
