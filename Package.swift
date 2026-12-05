// swift-tools-version: 6.0
import Foundation
import PackageDescription

let enableJSI = ProcessInfo.processInfo.environment["CHAMOIS_ENABLE_JSI"] == "1"
let rnJsiPath = ProcessInfo.processInfo.environment["CHAMOIS_RN_JSI_PATH"]
    ?? "/Users/agent/dev/react-native/packages/react-native/ReactCommon/jsi"

var products: [Product] = [
    .library(name: "Chamois", targets: ["Chamois"]),
    .library(name: "ChamoisRuntime", targets: ["ChamoisCore", "ChamoisVM", "ChamoisSeam"]),
    .library(name: "ChamoisCompile", targets: ["ChamoisCompile"]),
    .library(name: "ChamoisAOT", targets: ["ChamoisAOT"]),
    .executable(name: "chamois-bench", targets: ["ChamoisBench"]),
    .executable(name: "chamois-test262", targets: ["ChamoisTest262"]),
]

var targets: [Target] = [
    .target(
        name: "CChamoisABI",
        publicHeadersPath: "include",
        cSettings: [
            .unsafeFlags(["-O3", "-ffp-contract=off", "-fno-fast-math"]),
        ]
    ),
    .target(
        name: "ChamoisCore",
        dependencies: ["CChamoisABI"]
    ),
    .target(
        name: "ChamoisVM",
        dependencies: ["CChamoisABI", "ChamoisCore"]
    ),
    .target(
        name: "ChamoisSeam",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"]
    ),
    .target(
        name: "ChamoisCompile",
        dependencies: ["ChamoisCore"]
    ),
    .target(
        name: "ChamoisAOT",
        dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM"]
    ),
    .target(
        name: "Chamois",
        dependencies: ["ChamoisCore", "ChamoisVM", "ChamoisSeam", "ChamoisCompile", "ChamoisAOT"]
    ),
    .executableTarget(
        name: "ChamoisBench",
        dependencies: ["CChamoisABI", "Chamois"]
    ),
    .executableTarget(
        name: "ChamoisTest262",
        dependencies: ["Chamois"]
    ),
    .testTarget(
        name: "ChamoisTests",
        dependencies: ["Chamois"]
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
            dependencies: ["CChamoisABI", "ChamoisCore", "ChamoisVM", "ChamoisCompile"]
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
