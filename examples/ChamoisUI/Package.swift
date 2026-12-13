// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChamoisUI",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ChamoisUI", targets: ["ChamoisUI"])
    ],
    dependencies: [
        .package(name: "Chamois", path: "../..")
    ],
    targets: [
        .executableTarget(
            name: "ChamoisUI",
            dependencies: [
                .product(name: "Chamois", package: "Chamois")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
