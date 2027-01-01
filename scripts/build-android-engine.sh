#!/usr/bin/env bash
# Builds the engine for Android React Native apps as one self-contained pure-C shared library per ABI
# (`<out>/<abi>/libchamois_engine.so`), without Foundation, bundled ICU data, `_StringProcessing`, or
# `libc++_shared.so`.
#
# usage: scripts/build-android-engine.sh <output folder> [--scratch <folder>] [--abis arm64-v8a,x86_64] [--api 24] [--sdk <swift-sdk-id>]
# @ref LLP 0006#start-without-foundation -- Android builds link no Foundation or bundled ICU data
# @ref LLP 0008#one-library-for-react-native -- prebuilt library with C interface only
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT=""
SCRATCH="$ROOT/.build/android-engine"
ABIS_CSV="arm64-v8a,x86_64"
API="${ANDROID_API_LEVEL:-24}"
SWIFT_SDK="${CHAMOIS_ANDROID_SWIFT_SDK:-swift-6.4.4-RELEASE_android}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scratch) SCRATCH="$2"; shift 2 ;;
    --abis) ABIS_CSV="$2"; shift 2 ;;
    --api) API="$2"; shift 2 ;;
    --sdk) SWIFT_SDK="$2"; shift 2 ;;
    -h|--help) sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "build-android-engine.sh: unknown option '$1'" >&2; exit 1 ;;
    *) OUT="$1"; shift ;;
  esac
done
[[ -n "$OUT" ]] || { sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 1; }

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

SWIFT_SDK_BUNDLE=""
for base in \
  "${XDG_DATA_HOME:-$HOME/.local/share}/swiftpm/swift-sdks" \
  "$HOME/.swiftpm/swift-sdks" \
  "$HOME/Library/org.swift.swiftpm/swift-sdks"; do
  if [[ -d "$base/${SWIFT_SDK}.artifactbundle" ]]; then
    SWIFT_SDK_BUNDLE="$base/${SWIFT_SDK}.artifactbundle"
    break
  fi
done
[[ -n "$SWIFT_SDK_BUNDLE" ]] || {
  echo "build-android-engine.sh: Swift Android SDK bundle '${SWIFT_SDK}.artifactbundle' not found" >&2
  exit 1
}

mkdir -p "$SCRATCH" "$OUT"

abi_info() {
  # Prints: <swift_triple> <ndk_clang_prefix> <swift_arch>
  case "$1" in
    arm64-v8a) echo "aarch64-unknown-linux-android${API} aarch64-linux-android${API} aarch64" ;;
    x86_64)    echo "x86_64-unknown-linux-android${API} x86_64-linux-android${API} x86_64" ;;
    *) echo "build-android-engine.sh: unsupported ABI '$1' (supported: arm64-v8a, x86_64)" >&2; exit 1 ;;
  esac
}

EXPORTED_SYMBOLS=(
  chamois_jsi_get_bridge_ops
  chamois_jsi_call_fast
  chamois_jsi_compile_bytecode
  chamois_jsi_make_promise_rejection_tracker
  chamois_jsi_inspector_connect
  chamois_jsi_inspector_disconnect
  chamois_jsi_inspector_dispatch
  chamois_jsi_inspector_drain
  chamois_jsi_inspector_export_state
  chamois_jsi_inspector_console
  chamois_android_set_java_vm
  chamois_android_get_java_vm
)

EXPORTS_MAP="$SCRATCH/libchamois_engine.map"
{
  echo "{"
  echo "  global:"
  for sym in "${EXPORTED_SYMBOLS[@]}"; do
    echo "    ${sym};"
  done
  echo "  local:"
  echo "    *;"
  echo "};"
} > "$EXPORTS_MAP"

# Swift emits small writable metadata sections named `.rodata` (SHF_WRITE), which otherwise cause
# lld to merge all read-only `.rodata.*` sections into the writable PT_LOAD segment (~966 KiB).
# Routing `.rodata.*` into a read-only output section keeps those pages in the R E segment.
RODATA_LD="$SCRATCH/rodata.ld"
cat > "$RODATA_LD" <<'EOF'
SECTIONS {
  .rodata.const : { *(.rodata.*) }
} INSERT BEFORE .eh_frame_hdr;
EOF

UNDEF_FLAGS=()
for sym in "${EXPORTED_SYMBOLS[@]}"; do
  UNDEF_FLAGS+=("-Wl,-u,${sym}")
done

IFS=',' read -ra ABIS <<< "$ABIS_CSV"
for abi in "${ABIS[@]}"; do
  abi="${abi// /}"
  [[ -z "$abi" ]] && continue
  read -r triple clang_prefix swift_arch <<< "$(abi_info "$abi")"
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

  swift_static="$SWIFT_SDK_BUNDLE/swift-android/swift-resources/usr/lib/swift_static-${swift_arch}/android"
  [[ -f "$swift_static/libswiftCore.a" && -f "$swift_static/${swift_arch}/swiftrt.o" ]] || {
    echo "build-android-engine.sh: missing Swift static runtime under $swift_static" >&2
    exit 1
  }

  # Link one self-contained pure-C shared library with static Swift runtime and static libc++,
  # hiding all internal symbols behind the version script so apps using any NDK (r27..r30) never
  # hit libc++_shared.so ABI mismatches and need no Swift toolchain at Gradle build time.
  # Packed Android relocations (`--pack-dyn-relocs=android`, API 23+) and `--icf=safe` shrink
  # `.rela.dyn` and binary size, and `RODATA_LD` keeps `.rodata.*` read-only.
  out_so="$OUT/$abi/libchamois_engine.so"
  "$LLVM_BIN/${clang_prefix}-clang++" -shared -fPIC -fuse-ld=lld \
    -Wl,-soname,libchamois_engine.so \
    -Wl,--version-script="$EXPORTS_MAP" \
    -Wl,-T,"$RODATA_LD" \
    -Wl,--gc-sections \
    -Wl,--icf=safe \
    -Wl,--pack-dyn-relocs=android \
    -Wl,-z,max-page-size=16384 \
    -Wl,--no-undefined \
    "${UNDEF_FLAGS[@]}" \
    -static-libstdc++ \
    "$swift_static/${swift_arch}/swiftrt.o" \
    -Wl,--start-group \
    "$archive" \
    "$swift_static/libswiftCore.a" \
    "$swift_static/libswiftAndroid.a" \
    "$swift_static/libswiftSynchronization.a" \
    -Wl,--end-group \
    -llog -lm -ldl \
    -o "$out_so"

  "$LLVM_BIN/llvm-strip" "$out_so"

  # Verify dynamic dependencies: only bionic system libraries (no libc++_shared, Swift, or Foundation).
  needed="$("$LLVM_BIN/llvm-readelf" -d "$out_so" | sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p')"
  if grep -qvE '^(liblog|libm|libdl|libc)\.so$' <<< "$needed"; then
    echo "build-android-engine.sh: unexpected NEEDED library in $out_so:" >&2
    echo "$needed" >&2
    exit 1
  fi

  # Verify 16 KB ELF LOAD alignment.
  if "$LLVM_BIN/llvm-readelf" -l "$out_so" | awk '/^\s*LOAD\s/ { if ($NF != "0x4000") exit 1 }'; then
    :
  else
    echo "build-android-engine.sh: $out_so is not 16 KB aligned" >&2
    "$LLVM_BIN/llvm-readelf" -l "$out_so" | grep LOAD >&2
    exit 1
  fi

  # Verify exact exported symbol set.
  exported="$("$LLVM_BIN/llvm-nm" -D --defined-only "$out_so" | awk '{print $3}' | sort)"
  expected="$(printf '%s\n' "${EXPORTED_SYMBOLS[@]}" | sort)"
  if [[ "$exported" != "$expected" ]]; then
    echo "build-android-engine.sh: exported symbols mismatch in $out_so" >&2
    diff -u <(echo "$expected") <(echo "$exported") >&2 || true
    exit 1
  fi

  bytes="$(wc -c < "$out_so" | tr -d ' ')"
  gz_bytes="$(gzip -9 -c "$out_so" | wc -c | tr -d ' ')"
  echo "    Staged $out_so ($bytes bytes, $gz_bytes bytes gzipped)"
done
