#!/usr/bin/env bash
# Builds the engine for Android React Native apps as one static library per ABI (`<out>/<abi>/libChamoisEngine.a`),
# without Foundation, bundled ICU data, or `_StringProcessing`.
#
# usage: scripts/build-android-engine.sh <output folder> [--scratch <folder>] [--abis arm64-v8a[,x86_64]] [--api 24] [--sdk <swift-sdk-id>]
# @ref LLP 0006#start-without-foundation -- Android builds link no Foundation or bundled ICU data
# @ref LLP 0008#one-library-for-react-native -- prebuilt static library with C interface only
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT=""
SCRATCH="$ROOT/.build/android-engine"
ABIS_CSV="arm64-v8a"
API="${ANDROID_API_LEVEL:-24}"
SWIFT_SDK="${CHAMOIS_ANDROID_SWIFT_SDK:-swift-6.4.4-RELEASE_android}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scratch) SCRATCH="$2"; shift 2 ;;
    --abis) ABIS_CSV="$2"; shift 2 ;;
    --api) API="$2"; shift 2 ;;
    --sdk) SWIFT_SDK="$2"; shift 2 ;;
    -h|--help) sed -n '2,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "build-android-engine.sh: unknown option '$1'" >&2; exit 1 ;;
    *) OUT="$1"; shift ;;
  esac
done
[[ -n "$OUT" ]] || { sed -n '2,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 1; }

if [[ -f "$HOME/.swiftly/env.sh" ]]; then
  # shellcheck disable=SC1091
  . "$HOME/.swiftly/env.sh"
fi

if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
  SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
  if [[ -d "$SDK_DIR/ndk" ]]; then
    ANDROID_NDK_HOME="$(find "$SDK_DIR/ndk" -mindepth 1 -maxdepth 1 -type d | sort -rV | head -n 1)"
    export ANDROID_NDK_HOME
  fi
fi
[[ -n "${ANDROID_NDK_HOME:-}" && -d "$ANDROID_NDK_HOME" ]] || {
  echo "build-android-engine.sh: ANDROID_NDK_HOME not found" >&2
  exit 1
}

LLVM_BIN=""
for tag in darwin-arm64 darwin-x86_64 linux-x86_64; do
  if [[ -x "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$tag/bin/llvm-nm" ]]; then
    LLVM_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$tag/bin"
    break
  fi
done
[[ -n "$LLVM_BIN" ]] || { echo "build-android-engine.sh: NDK llvm tools not found" >&2; exit 1; }

mkdir -p "$SCRATCH" "$OUT"

abi_to_triple() {
  case "$1" in
    arm64-v8a) echo "aarch64-unknown-linux-android${API}" ;;
    x86_64)    echo "x86_64-unknown-linux-android${API}" ;;
    *) echo "build-android-engine.sh: unsupported ABI '$1' (supported: arm64-v8a, x86_64)" >&2; exit 1 ;;
  esac
}

IFS=',' read -ra ABIS <<< "$ABIS_CSV"
for abi in "${ABIS[@]}"; do
  abi="${abi// /}"
  [[ -z "$abi" ]] && continue
  triple="$(abi_to_triple "$abi")"
  dir="$SCRATCH/$abi"
  mkdir -p "$dir" "$OUT/$abi"

  echo "==> Building ChamoisEngine for Android $abi ($triple)"
  build=(swift build -c release --package-path "$ROOT" --swift-sdk "$SWIFT_SDK" --triple "$triple" \
    --scratch-path "$dir/build" --product ChamoisEngine)
  export CHAMOIS_ANDROID_ENGINE=1 CHAMOIS_FAST_BUILD=1
  "${build[@]}"

  archive="$("${build[@]}" --show-bin-path 2>/dev/null)/libChamoisEngine.a"
  if [[ ! -f "$archive" ]]; then
    archive="$(find "$dir/build" -name libChamoisEngine.a | head -n 1)"
  fi
  [[ -f "$archive" ]] || { echo "build-android-engine.sh: libChamoisEngine.a not found for $abi" >&2; exit 1; }

  # Verify zero references to Foundation, bundled ICU, or _StringProcessing.
  if "$LLVM_BIN/llvm-nm" -u "$archive" 2>/dev/null | grep -qE "Foundation|_StringProcessing|lib_FoundationICU"; then
    echo "build-android-engine.sh: unexpected Foundation or _StringProcessing reference in $archive" >&2
    "$LLVM_BIN/llvm-nm" -u "$archive" 2>/dev/null | grep -E "Foundation|_StringProcessing|lib_FoundationICU" | head -n 20 >&2
    exit 1
  fi

  cp "$archive" "$OUT/$abi/libChamoisEngine.a"
  "$LLVM_BIN/llvm-strip" --strip-debug "$OUT/$abi/libChamoisEngine.a"
  echo "    Staged $OUT/$abi/libChamoisEngine.a ($(wc -c < "$OUT/$abi/libChamoisEngine.a" | tr -d ' ') bytes)"
done
