#!/usr/bin/env bash
# Puts the engine (`ChamoisEngine.xcframework`) and the C++ sources for React Native into `npm/chamois-react-native/ios`.
# usage: scripts/prepare-react-native.sh [--archive <folder>] [options of build-apple-engine.sh]
#   --archive <folder>  Also write chamois-v<version>-react-native.tar.gz, which scripts/publish-npm.sh takes for a release
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS="$ROOT/npm/chamois-react-native/ios"
ARCHIVE=""
if [[ "${1:-}" == --archive ]]; then
  ARCHIVE="$2"
  shift 2
fi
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
if [[ -n "$ARCHIVE" ]]; then
  NAME="chamois-v$(sed -n 's/^  "version": "\(.*\)",$/\1/p' "$ROOT/npm/chamois-react-native/package.json")-react-native"
  mkdir -p "$ARCHIVE"
  STAGE="$(mktemp -d)"
  mkdir "$STAGE/$NAME"
  cp -R "$IOS" "$ROOT/LICENSE" "$STAGE/$NAME/"
  tar -czf "$ARCHIVE/$NAME.tar.gz" -C "$STAGE" "$NAME"
  rm -rf "$STAGE"
  ls -l "$ARCHIVE/$NAME.tar.gz"
fi
