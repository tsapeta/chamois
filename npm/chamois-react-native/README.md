# @chamois/react-native

Runs the main JavaScript of a React Native or Expo app for iOS and Android on [Chamois](https://github.com/tsapeta/chamois) in place of Hermes.

> **Experimental.** Requires iOS 16.4+ and Android API 24+ (64-bit ABIs `arm64-v8a` and `x86_64` only).

## Expo apps

```sh
npx expo install @chamois/react-native
```

```json
{
  "expo": {
    "plugins": ["@chamois/react-native"],
    "runtimeVersion": { "policy": "fingerprint" }
  }
}
```

To enable only one platform, pass plugin options:

```json
{
  "expo": {
    "plugins": [["@chamois/react-native", { "ios": true, "android": false }]]
  }
}
```

Then make a new native build (`npx expo prebuild --clean` and `npx expo run:ios` or `npx expo run:android`, or EAS Build). iOS works with CocoaPods and with Swift packages (`"ios": { "useCocoaPods": false }`). Android links a self-contained prebuilt `libchamois_engine.so` (no Swift toolchain needed in Gradle or EAS Build) and compiles only the thin JSI/JNI glue against the app's React Native headers.

To see which engine runs, read `Error.prototype.jsEngine`. It is `"chamois"` or `"hermes"`.

### Updates

An update has bytecode for one engine. An app with a different engine cannot run it. The `fingerprint` policy gives each engine its own runtime version, so the plugin stops with an error when the app uses another policy or a fixed version. An app without `runtimeVersion` needs no change.

`expo export` and EAS Update make Chamois bytecode for every enabled platform and Hermes bytecode for any disabled platform.

## Apps without Expo

### iOS

The library links automatically. Three changes by hand are necessary:

1. In `ios/Podfile`, set `platform :ios, '16.4'`.
2. In the class that is the delegate of `RCTReactNativeFactory` (`SceneDelegate.swift` or `AppDelegate.swift`), return the Chamois runtime:

   ```swift
   import ChamoisReactNative

   override func createJSRuntimeFactory() -> JSRuntimeFactoryRef {
     jsrt_create_chamois_factory()
   }
   ```

3. At the end of `ios/.xcode.env`, set the bytecode compiler:

   ```sh
   export HERMES_CLI_PATH="$("$NODE_BINARY" --print "require('path').dirname(require.resolve('@chamois/react-native/package.json')) + '/bin/hermesc'")"
   ```

### Android

The Gradle library (`com.chamois.reactnative`) autolinks automatically. Three changes by hand are necessary:

1. In `android/gradle.properties`, build 64-bit ABIs only:

   ```properties
   reactNativeArchitectures=arm64-v8a,x86_64
   ```

2. In `MainApplication.kt`, pass `ChamoisInstance()` as the runtime factory:

   ```kotlin
   import com.chamois.reactnative.ChamoisInstance

   override val reactHost: ReactHost by lazy {
     getDefaultReactHost(
       context = applicationContext,
       packageList = PackageList(this).packages,
       jsRuntimeFactory = ChamoisInstance(),
     )
   }
   ```

3. In `android/app/build.gradle` inside `react { ... }`, set the bytecode compiler:

   ```groovy
   hermesCommand = new File(["node", "--print", "require.resolve('@chamois/react-native/package.json')"].execute(null, rootDir).text.trim()).getParentFile().getAbsolutePath() + "/bin/hermesc-android"
   ```

## Stack traces

With a source map (`SOURCEMAP_FILE` in Xcode, Android Gradle release builds, `expo export --source-maps`, EAS Update), the bytecode has no source positions, as with Hermes. Keep the source map of each release: stack traces need it. Without a source map, the bytecode keeps the positions, and stack traces have the lines of the JavaScript bundle.

`metro-symbolicate` needs `--input-column-start 1`.

## Known differences

- The app contains both engines, because React Native and some libraries still link to Hermes. So the app is larger than before: Chamois adds about 4.7 MB on iOS (about 2.3 MB compressed) and about 12.2 MB per 64-bit ABI on Android (about 5.0 MB compressed, including the static Swift runtime; zero Foundation or bundled ICU).
- Android requires API 24+ and 64-bit ABIs (`arm64-v8a`, `x86_64`). `Intl`, ICU `RegExp`, IDNA, and `fetch` use Android's system `android.icu.*` and `java.*` APIs via JNI.
- React Native DevTools works only in debug builds, as with Hermes. To have the debugger in a release build, define `CHAMOIS_ENABLE_DEBUGGER=1` for the C++ code of this package.
- Worklets of Reanimated run on Hermes.
- The performance trace of React Native DevTools has no JavaScript samples. The CPU profiler, breakpoints, and the console work.

## Back to Hermes

Remove the plugin (or the changes by hand) and the package, and make a new native build. An update cannot change the engine.
