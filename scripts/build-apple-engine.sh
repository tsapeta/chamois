#!/usr/bin/env bash
# Builds the engine for React Native apps as one static library with a C interface, for the iPhone and the
# simulator, and writes `ChamoisEngine.xcframework`. The C++ code that needs the headers of React Native
# (`Sources/CChamoisJSI`, `ReactNative`) is not in it: each app compiles that code itself.
#
# usage: scripts/build-apple-engine.sh <output folder> [--scratch <folder>] [--device-only|--simulator-only] [--no-x86_64]
# @ref LLP 0008#one-library-for-react-native -- why the library is prebuilt and which symbols it shows
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT=""
SCRATCH="$ROOT/.build/apple-engine"
SLICES=(iphoneos-arm64 iphonesimulator-arm64 iphonesimulator-x86_64)
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scratch) SCRATCH="$2"; shift 2 ;;
    --device-only) SLICES=(iphoneos-arm64); shift ;;
    --simulator-only) SLICES=(iphonesimulator-arm64); shift ;;
    --no-x86_64) SLICES=(iphoneos-arm64 iphonesimulator-arm64); shift ;;
    -*) echo "build-apple-engine.sh: unknown option '$1'" >&2; exit 1 ;;
    *) OUT="$1"; shift ;;
  esac
done
[[ -n "$OUT" ]] || { sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 1; }

IOS_VERSION=16.4 # The same as in Package.swift and in ChamoisReactNative.podspec.
MODULES=(CChamoisABI ChamoisCore ChamoisVM ChamoisCompile ChamoisInspector ChamoisJSI)
mkdir -p "$SCRATCH" "$OUT"

build_slice() {
  local sdk="${1%-*}" arch="${1##*-}" dir="$SCRATCH/$1" triple platform
  if [[ "$sdk" == iphoneos ]]; then
    triple="$arch-apple-ios$IOS_VERSION"; platform=ios
  else
    triple="$arch-apple-ios$IOS_VERSION-simulator"; platform=ios-simulator
  fi
  local sdkPath sdkVersion
  sdkPath="$(xcrun --sdk "$sdk" --show-sdk-path)"
  sdkVersion="$(xcrun --sdk "$sdk" --show-sdk-version)"
  local build=(swift build -c release --package-path "$ROOT" --scratch-path "$dir/build" --triple "$triple" --sdk "$sdkPath" --product ChamoisEngine)
  export CHAMOIS_APPLE_ENGINE=1 CHAMOIS_FAST_BUILD=1
  "${build[@]}" > "$dir.log" 2>&1 || { echo "== $1" >&2; grep -E "error" "$dir.log" >&2 || tail -20 "$dir.log" >&2; return 1; }

  # Only the C interface stays visible, so the engine cannot collide with other Swift code of the app.
  local archive objects=()
  archive="$("${build[@]}" --show-bin-path 2> /dev/null)/libChamoisEngine.a"
  rm -rf "$dir/objects"; mkdir -p "$dir/objects"
  (cd "$dir/objects" && ar x "$archive" && chmod u+rw ./*)
  for module in "${MODULES[@]}"; do
    [[ -f "$dir/objects/$module.o" ]] || { echo "build-apple-engine.sh: no $module.o in $archive" >&2; return 1; }
    objects+=("$dir/objects/$module.o")
  done
  xcrun --sdk "$sdk" ld -r -arch "$arch" -platform_version "$platform" "$IOS_VERSION" "$sdkVersion" -syslibroot "$sdkPath" \
    -exported_symbol '_ch_*' -exported_symbol '_chamois_*' -o "$dir/ChamoisEngine.o" "${objects[@]}"
  xcrun strip -S "$dir/ChamoisEngine.o"
  rm -f "$dir/libChamoisEngine.a"
  xcrun libtool -static -o "$dir/libChamoisEngine.a" "$dir/ChamoisEngine.o"
}

pids=()
for slice in "${SLICES[@]}"; do
  mkdir -p "$SCRATCH/$slice"
  build_slice "$slice" &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done

libraries=()
simulator=()
for slice in "${SLICES[@]}"; do
  if [[ "$slice" == iphoneos-* ]]; then
    libraries+=(-library "$SCRATCH/$slice/libChamoisEngine.a")
  else
    simulator+=("$SCRATCH/$slice/libChamoisEngine.a")
  fi
done
if [[ ${#simulator[@]} -gt 0 ]]; then
  mkdir -p "$SCRATCH/simulator"
  xcrun lipo -create "${simulator[@]}" -output "$SCRATCH/simulator/libChamoisEngine.a"
  libraries+=(-library "$SCRATCH/simulator/libChamoisEngine.a")
fi
rm -rf "$OUT/ChamoisEngine.xcframework"
xcodebuild -create-xcframework "${libraries[@]}" -output "$OUT/ChamoisEngine.xcframework" | grep -v "^$"
