// swift-tools-version: 6.0
import PackageDescription

// React Native opens this package through a link at `<app>/ios/build/generated/autolinking/libs/ChamoisReactNative`.
// SwiftPM reads the paths of the other packages from the place of that link.
// @ref LLP 0008#one-library-for-react-native -- why the engine is a prebuilt library and the C++ code is not
let package = Package(
  name: "ChamoisReactNative",
  platforms: [.iOS("16.4")],
  products: [
    .library(name: "ChamoisReactNative", targets: ["ChamoisReactNative"]),
  ],
  dependencies: [
    .package(name: "ReactNative", path: "../../../../xcframeworks"),
    .package(name: "React-GeneratedCode", path: "../../../ios"),
  ],
  targets: [
    // The engine: a prebuilt static library with a C interface.
    .binaryTarget(name: "ChamoisEngine", path: "ios/ChamoisEngine.xcframework"),
    // The C++ code that needs the JSI and React Native headers of the app.
    .target(
      name: "ChamoisReactNative",
      dependencies: [
        "ChamoisEngine",
        .product(name: "ReactHeaders", package: "ReactNative"),
        .product(name: "ReactNativeHeaders", package: "ReactNative"),
        .product(name: "ReactNativeDependenciesHeaders", package: "ReactNative"),
        .product(name: "ReactAppHeaders", package: "React-GeneratedCode"),
      ],
      path: "ios",
      exclude: ["ChamoisEngine.xcframework"],
      publicHeadersPath: "include",
      cxxSettings: [
        .define("RCT_NEW_ARCH_ENABLED", to: "1"),
        // The classes of React Native have a different layout in a release build.
        .define("DEBUG", .when(configuration: .debug)),
        .define("NDEBUG", .when(configuration: .release)),
      ],
      linkerSettings: [
        .linkedLibrary("c++"),
        .linkedLibrary("compression"),
        .linkedLibrary("icucore"),
      ]
    ),
  ],
  cxxLanguageStandard: .cxx20
)
