#!/usr/bin/env bash
# Links the engine for React Native apps and its JSI adapter for the iPhone, in the same way as the release build of an
# app, and fails when the code that stays in the app is larger than the limit.
#
# usage: CHAMOIS_RN_JSI_PATH=<ReactCommon/jsi> scripts/check-engine-size.sh <ChamoisEngine.xcframework> [limit in bytes]
# @ref LLP 0008#size-of-the-library -- what makes the library small, and what makes it large again
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCHIVE="$1/ios-arm64/libChamoisEngine.a"
LIMIT="${2:-0}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
directory="$(mktemp -d)"
trap 'rm -r "$directory"' EXIT

# What ChamoisRuntimeFactory.cpp uses in a release build.
cat > "$directory/app.cpp" <<'CPP'
#include <ChamoisJSIRuntime.h>
extern "C" __attribute__((visibility("default"))) facebook::jsi::Runtime *app_make_runtime() {
  auto runtime = chamois::jsi::makeChamoisJSIRuntime();
  if (auto tracker = chamois::jsi::makePromiseRejectionTracker(*runtime)) {
    runtime->global().setProperty(*runtime, "tracker", std::move(*tracker));
  }
  return runtime.release();
}
CPP

# React Native has the code of `jsi.cpp`, so these symbols stay undefined.
xcrun --sdk iphoneos clang++ -std=c++20 -Os -DNDEBUG -target arm64-apple-ios16.4 -isysroot "$SDK" \
  -I "$CHAMOIS_RN_JSI_PATH" -I "$ROOT/Sources/CChamoisJSI/include" -I "$ROOT/Sources/CChamoisABI/include" \
  -dynamiclib -undefined dynamic_lookup -Wl,-dead_strip -Wl,-exported_symbol,_app_make_runtime -Wl,-w \
  "$directory/app.cpp" "$ROOT/Sources/CChamoisJSI/ChamoisJSIRuntime.cpp" "$ARCHIVE" \
  -L "$(dirname "$(dirname "$(xcrun --find swiftc)")")/lib/swift/iphoneos" -L "$SDK/usr/lib/swift" -o "$directory/app.dylib"
xcrun strip -x -S "$directory/app.dylib" 2> /dev/null

size="$(stat -f %z "$directory/app.dylib")"
echo "check-engine-size.sh: the engine adds $size bytes to an app ($(gzip -9 -c "$directory/app.dylib" | wc -c | tr -d ' ') bytes with gzip)"
if (( LIMIT > 0 && size > LIMIT )); then
  echo "check-engine-size.sh: the limit is $LIMIT bytes" >&2
  exit 1
fi
