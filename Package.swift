// swift-tools-version: 6.0
import Foundation
import PackageDescription

let enableJSI = ProcessInfo.processInfo.environment["CHAMOIS_ENABLE_JSI"] == "1"
// Override with CHAMOIS_RN_JSI_PATH when building ChamoisJSI against a local React Native checkout.
let rnJsiPath = ProcessInfo.processInfo.environment["CHAMOIS_RN_JSI_PATH"]
    ?? "../react-native/packages/react-native/ReactCommon/jsi"

// Release builds skip Swift's dynamic exclusivity checks (`swift_beginAccess`). Every C slow path,
// native builtin call, and JSI call reads many `JSVM` / `HeapCage` class properties, and these
// checks took 40% to 60% of the time of a builtin call such as `Math.floor` or `Array.prototype.push`.
// Debug builds (and plain `swift test`) keep the checks, so tests still catch access conflicts.
// @ref LLP 0000#release-only-unchecked-exclusivity -- Release skips dynamic exclusivity checks; Debug/tests keep them
let runtimeSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release)),
]

var products: [Product] = [
    .library(name: "Chamois", targets: ["Chamois"]),
    .library(name: "ChamoisRuntime", targets: ["ChamoisCore", "ChamoisVM", "ChamoisSeam"]),
    .library(name: "ChamoisCompile", targets: ["ChamoisCompile"]),
    .library(name: "ChamoisAOT", targets: ["ChamoisAOT"]),
    .executable(name: "chamois", targets: ["ChamoisCLI"]),
    .executable(name: "chamois-bench", targets: ["ChamoisBench"]),
    .executable(name: "chamois-test262", targets: ["ChamoisTest262"]),
    .executable(name: "chamoisc", targets: ["ChamoisCompilerCLI"]),
]

var targets: [Target] = [
    .target(
        name: "CChamoisABI",
        publicHeadersPath: "include",
        cSettings: [
            // @ref LLP 0001#ieee-754-determinism -- Disable FMA contraction and fast-math for bit-identical IEEE-754
            .unsafeFlags(["-O3", "-ffp-contract=off", "-fno-fast-math"]),
            .define("_CRT_SECURE_NO_WARNINGS", .when(platforms: [.windows])),
            .define("NOMINMAX", .when(platforms: [.windows])),
        ],
        linkerSettings: [
            .linkedLibrary("m", .when(platforms: [.linux])),
            .linkedLibrary("ws2_32", .when(platforms: [.windows])),
            .linkedLibrary("bcrypt", .when(platforms: [.windows])),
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
        dependencies: ["ChamoisCore", "ChamoisVM", "ChamoisSeam", "ChamoisCompile", "ChamoisAOT"]
    ),
    .executableTarget(
        name: "ChamoisCLI",
        dependencies: ["CChamoisABI", "Chamois"],
        swiftSettings: runtimeSwiftSettings,
        linkerSettings: [
            .unsafeFlags(["-Xlinker", "-headerpad", "-Xlinker", "0x400"], .when(platforms: [.macOS])),
        ]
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
        dependencies: ["CChamoisABI", "Chamois"]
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
            dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile"],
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
