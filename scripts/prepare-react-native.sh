#!/usr/bin/env bash
# Puts the prebuilt engine and C++ sources for React Native into `npm/chamois-react-native/ios` (default)
# and/or `npm/chamois-react-native/android` (`--with-android` or `--android-only`).
# usage: scripts/prepare-react-native.sh [--archive <folder>] [--with-android|--android-only] [--abis arm64-v8a,x86_64] [options of build-apple-engine.sh]
#   --archive <folder>  Also write chamois-v<version>-react-native.tar.gz, which scripts/publish-npm.sh takes for a release
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS="$ROOT/npm/chamois-react-native/ios"
ANDROID="$ROOT/npm/chamois-react-native/android"
ARCHIVE=""
BUILD_IOS=1
BUILD_ANDROID=0
ANDROID_ABIS="arm64-v8a,x86_64"
APPLE_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive) ARCHIVE="$2"; shift 2 ;;
    --with-android) BUILD_ANDROID=1; shift ;;
    --android-only) BUILD_IOS=0; BUILD_ANDROID=1; shift ;;
    --abis) ANDROID_ABIS="$2"; shift 2 ;;
    *) APPLE_ARGS+=("$1"); shift ;;
  esac
done

cp "$ROOT/LICENSE" "$ROOT/npm/chamois-react-native/LICENSE"

if [[ "$BUILD_IOS" -eq 1 ]]; then
  mkdir -p "$IOS/include"
  rm -f "$IOS"/*.{h,cpp} "$IOS/include"/*.h
  cp "$ROOT/Sources/CChamoisJSI/ChamoisJSIRuntime.cpp" "$ROOT/ReactNative/ChamoisRuntimeFactory.cpp" "$IOS/"
  cp "$ROOT/Sources/CChamoisJSI/include/ChamoisJSIRuntime.h" "$ROOT/ReactNative/ChamoisRuntimeFactory.h" \
    "$ROOT/Sources/CChamoisABI/include"/{ChamoisJSIBridge,DispatchABI}.h "$IOS/include/"
  # The Swift code of an app needs only the runtime factory. The other headers are for C++ code. CocoaPods makes its own module map.
  cat > "$IOS/include/module.modulemap" <<'MAP'
module ChamoisReactNative {
  header "ChamoisRuntimeFactory.h"
  export *
}
MAP
  "$ROOT/scripts/build-apple-engine.sh" "$IOS" "${APPLE_ARGS[@]}"
  du -sh "$IOS/ChamoisEngine.xcframework"
fi

if [[ "$BUILD_ANDROID" -eq 1 ]]; then
  VENDOR="$ANDROID/src/main/cpp/vendor"
  mkdir -p "$VENDOR/include" "$ANDROID/src/main/jniLibs"
  rm -f "$VENDOR"/*.{h,cpp} "$VENDOR/include"/*.h
  cp "$ROOT/Sources/CChamoisJSI/ChamoisJSIRuntime.cpp" "$ROOT/ReactNative/ChamoisRuntimeFactory.cpp" "$VENDOR/"
  cp "$ROOT/Sources/CChamoisJSI/include/ChamoisJSIRuntime.h" "$ROOT/ReactNative/ChamoisRuntimeFactory.h" \
    "$ROOT/Sources/CChamoisABI/include"/{ChamoisJSIBridge,DispatchABI,ChamoisAndroid}.h "$VENDOR/include/"
  "$ROOT/scripts/build-android-engine.sh" "$ANDROID/src/main/jniLibs" --abis "$ANDROID_ABIS"
  du -sh "$ANDROID/src/main/jniLibs"
fi

if [[ -n "$ARCHIVE" ]]; then
  NAME="chamois-v$(sed -n 's/^  "version": "\(.*\)",$/\1/p' "$ROOT/npm/chamois-react-native/package.json")-react-native"
  mkdir -p "$ARCHIVE"
  STAGE="$(mktemp -d)"
  mkdir "$STAGE/$NAME"
  cp "$ROOT/LICENSE" "$STAGE/$NAME/"
  if [[ "$BUILD_IOS" -eq 1 ]]; then
    cp -R "$IOS" "$STAGE/$NAME/"
  fi
  if [[ "$BUILD_ANDROID" -eq 1 ]]; then
    mkdir -p "$STAGE/$NAME/android/src/main/cpp"
    cp -R "$ANDROID/src/main/jniLibs" "$STAGE/$NAME/android/src/main/"
    cp -R "$ANDROID/src/main/cpp/vendor" "$STAGE/$NAME/android/src/main/cpp/"
  fi
  tar -czf "$ARCHIVE/$NAME.tar.gz" -C "$STAGE" "$NAME"
  rm -rf "$STAGE"
  ls -l "$ARCHIVE/$NAME.tar.gz"
fi
