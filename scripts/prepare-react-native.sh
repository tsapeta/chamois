#!/usr/bin/env bash
# Puts the engine (`ChamoisEngine.xcframework`) and the C++ sources for React Native into `npm/chamois-react-native/ios`.
# usage: scripts/prepare-react-native.sh [options of build-apple-engine.sh]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS="$ROOT/npm/chamois-react-native/ios"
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
cp "$ROOT/LICENSE" "$ROOT/npm/chamois-react-native/LICENSE"
"$ROOT/scripts/build-apple-engine.sh" "$IOS" "$@"
du -sh "$IOS/ChamoisEngine.xcframework"
