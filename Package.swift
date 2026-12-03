// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Chamois",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "Chamois", targets: ["Chamois"]),
        .library(name: "ChamoisRuntime", targets: ["ChamoisCore", "ChamoisVM", "ChamoisSeam"]),
        .library(name: "ChamoisCompile", targets: ["ChamoisCompile"]),
        .library(name: "ChamoisAOT", targets: ["ChamoisAOT"]),
        .executable(name: "chamois-bench", targets: ["ChamoisBench"]),
    ],
    targets: [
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
        .testTarget(
            name: "ChamoisTests",
            dependencies: ["Chamois"]
        ),
    ]
)
