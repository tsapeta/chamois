// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChamoisStudio",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(name: "Chamois", path: "../.."),
    ],
    targets: [
        .executableTarget(
            name: "ChamoisStudio",
            dependencies: [
                .product(name: "Chamois", package: "Chamois"),
            ]
        ),
    ]
)
