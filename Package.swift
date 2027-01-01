// swift-tools-version: 6.0
import Foundation
import PackageDescription

let enableJSI = ProcessInfo.processInfo.environment["CHAMOIS_ENABLE_JSI"] == "1"
// Opt-in unsafe release flags (used by Chamois's own release CLI/benchmark builds).
// Kept off by default so downstream SwiftPM / Xcode packages can depend on Chamois by semver tag (`from: "0.3.0"`).
let enableFastBuild = ProcessInfo.processInfo.environment["CHAMOIS_FAST_BUILD"] == "1"
// The engine for React Native apps as one static library with a C interface (`scripts/build-apple-engine.sh`,
// `scripts/build-android-engine.sh`).
let buildsAppleEngine = ProcessInfo.processInfo.environment["CHAMOIS_APPLE_ENGINE"] == "1"
let buildsAndroidEngine = ProcessInfo.processInfo.environment["CHAMOIS_ANDROID_ENGINE"] == "1"
let buildsEngine = buildsAppleEngine || buildsAndroidEngine
// Override with CHAMOIS_RN_JSI_PATH when building ChamoisJSI against a local React Native checkout.
let rnJsiPath = ProcessInfo.processInfo.environment["CHAMOIS_RN_JSI_PATH"]
    ?? "../react-native/packages/react-native/ReactCommon/jsi"

// Android never links Foundation or bundled ICU data (`LLP 0006#start-without-foundation`).
// Defining this with `.define` uses no `unsafeFlags`, so semver SwiftPM consumers stay unaffected.
let platformSwiftSettings: [SwiftSetting] = [
    .define("CHAMOIS_NO_FOUNDATION_API", .when(platforms: [.android])),
]

// Release CLI/benchmark builds (`CHAMOIS_FAST_BUILD=1`) skip Swift's dynamic exclusivity checks
// (`swift_beginAccess`). Debug builds, `swift test`, and default SwiftPM tag consumers keep
// standard safe flags with zero `unsafeFlags`.
// @ref LLP 0000#release-only-unchecked-exclusivity -- Release skips dynamic exclusivity checks under CHAMOIS_FAST_BUILD=1; Debug/tests and semver consumers stay unsafeFlags-free
let runtimeSwiftSettings: [SwiftSetting] = platformSwiftSettings + (enableFastBuild
    ? [
        .unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release)),
        // @ref LLP 0006#program-start -- Programs of these builds start without Foundation, so the public API with its types is not there
        .define("CHAMOIS_NO_FOUNDATION_API", .when(platforms: [.macOS], configuration: .release)),
        // The linker can remove public Swift symbols that the program does not use.
        .unsafeFlags(
            ["-Xfrontend", "-internalize-at-link", "-Xfrontend", "-disable-force-load-symbols"],
            .when(platforms: [.macOS, .android], configuration: .release)),
        // ELF linkers need per-function sections so `--gc-sections` dead-strips unused Swift functions.
        .unsafeFlags(
            ["-Xfrontend", "-function-sections"],
            .when(platforms: [.android], configuration: .release)),
    ]
    : [])

// The engine library shows only its C interface, and the linker of the app removes the code that the app does not use.
// Without `-internalize-at-link`, each public Swift symbol has the mark "no dead strip" and stays in the app with all code
// that it calls. The library has no metadata for reflection, so each value that the engine prints needs a `description`.
// @ref LLP 0008#size-of-the-library -- what these flags save, and why each error type has a description
let engineSwiftSettings: [SwiftSetting] = buildsEngine
    ? [
        .define("CHAMOIS_NO_FOUNDATION_API"),
        .unsafeFlags(
            ["-internalize-at-link", "-disable-force-load-symbols", "-disable-reflection-metadata", "-mergeable-traps"]
                .flatMap { ["-Xfrontend", $0] }),
        .unsafeFlags(["-Xfrontend", "-function-sections"], .when(platforms: [.android])),
    ] + (buildsAndroidEngine ? [.define("CHAMOIS_ENGINE_NO_CONCURRENCY")] : [])
    : []

// The parts of the engine library that are not in the hot paths of an app: smaller code in place of faster code.
let coldSwiftSettings: [SwiftSetting] =
    runtimeSwiftSettings + engineSwiftSettings + (buildsEngine ? [.unsafeFlags(["-Osize"])] : [])
// On Android, compiling ChamoisVM at `-O` instead of `-Osize` avoids outlined stubs in cold startup paths
// (property creation, shape transitions, JSI lookups) for +221 KB stripped (+30 KB gzipped). Apple keeps `-Osize`.
let vmSwiftSettings: [SwiftSetting] =
    buildsAndroidEngine ? (runtimeSwiftSettings + engineSwiftSettings) : coldSwiftSettings

let cAbiSettings: [CSetting] = [
    .define("_CRT_SECURE_NO_WARNINGS", .when(platforms: [.windows])),
    .define("NOMINMAX", .when(platforms: [.windows])),
    .define("CH_ENABLE_JIT", to: "1", .when(platforms: [.macOS, .linux])),
] + (enableFastBuild ? [
    // @ref LLP 0001#ieee-754-determinism -- DispatchABI.h already sets `#pragma STDC FP_CONTRACT OFF`; CHAMOIS_FAST_BUILD adds -O3 + explicit flags
    .unsafeFlags(["-O3", "-ffp-contract=off", "-fno-fast-math"]),
    .unsafeFlags(["-ffunction-sections", "-fdata-sections"], .when(platforms: [.android], configuration: .release)),
] : [])

let cliLinkerSettings: [LinkerSetting] = enableFastBuild
    ? [
        .unsafeFlags(["-Xlinker", "-headerpad", "-Xlinker", "0x400"], .when(platforms: [.macOS])),
        // The program links only these libraries. Without `-ignore_auto_link`, each imported module adds its libraries, and
        // one library that needs CoreFoundation makes the start 1 ms longer. A use of Foundation is an error of the linker.
        // The compiler driver links Foundation together with the Objective-C runtime.
        .unsafeFlags(
            ["-no-link-objc-runtime"] + ["-dead_strip", "-dead_strip_dylibs", "-ignore_auto_link"].flatMap { ["-Xlinker", $0] }
                + ["swiftCore", "swift_Concurrency", "swift_StringProcessing", "swiftSynchronization", "swiftDispatch", "swiftDarwin",
                   "swiftObjectiveC", "objc"].map { "-l\($0)" },
            .when(platforms: [.macOS], configuration: .release)),
    ]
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
            .linkedLibrary("dl", .when(platforms: [.android])),
            // RegExpICU.c and Domain.c.
            .linkedLibrary("icucore", .when(platforms: [.macOS, .macCatalyst, .iOS, .tvOS, .watchOS, .visionOS])),
            // Brotli.c.
            .linkedLibrary("compression", .when(platforms: [.macOS, .macCatalyst, .iOS, .tvOS, .watchOS, .visionOS])),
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
        swiftSettings: runtimeSwiftSettings + engineSwiftSettings
    ),
    .target(
        name: "ChamoisVM",
        dependencies: ["CChamoisABI", "ChamoisCore"],
        swiftSettings: vmSwiftSettings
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
        swiftSettings: coldSwiftSettings
    ),
    .target(
        name: "ChamoisAOT",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "Chamois",
        dependencies: ["ChamoisCore", "ChamoisVM", "ChamoisWeb", "ChamoisSeam", "ChamoisCompile", "ChamoisAOT"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisNode",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisWeb", "Chamois"],
        swiftSettings: runtimeSwiftSettings
    ),
    .target(
        name: "ChamoisInspector",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile"],
        swiftSettings: coldSwiftSettings
    ),
    .executableTarget(
        name: "ChamoisCLI",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisAOT", "Chamois", "ChamoisNode", "ChamoisInspector"],
        swiftSettings: runtimeSwiftSettings,
        linkerSettings: cliLinkerSettings
    ),
    .executableTarget(
        name: "ChamoisBench",
        dependencies: ["CChamoisABI", "Chamois"]
    ),
    .executableTarget(
        name: "ChamoisTest262",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "Chamois"],
        swiftSettings: runtimeSwiftSettings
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

if buildsEngine {
    products.append(.library(name: "ChamoisEngine", type: .static, targets: ["ChamoisJSI"]))
}
if enableJSI || buildsEngine {
    targets.append(
        .target(
            name: "ChamoisJSI",
            dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile", "ChamoisInspector"],
            swiftSettings: runtimeSwiftSettings + engineSwiftSettings
        ))
}
if enableJSI {
    products.append(contentsOf: [
        .library(name: "ChamoisJSI", targets: ["ChamoisJSI", "CChamoisJSI"]),
        .executable(name: "chamois-jsi-tests", targets: ["ChamoisJSITestRunner"]),
    ])
    targets.append(contentsOf: [
        .target(
            name: "CChamoisJSI",
            dependencies: ["CChamoisABI", "ChamoisJSI"],
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags(["-std=c++20", "-I\(rnJsiPath)"]),
                .unsafeFlags(["-fno-cxx-modules"], .when(platforms: [.android])),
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
                .unsafeFlags(["-fno-cxx-modules"], .when(platforms: [.android])),
            ]
        ),
    ])
}

let package = Package(
    name: "Chamois",
    platforms: [
        .macOS(.v14),
        // The deployment target of React Native and Expo apps.
        buildsAppleEngine ? .iOS("16.4") : .iOS(.v17),
    ],
    products: products,
    targets: targets
)
