#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NPM_MAIN="$ROOT/npm/chamois"
NPM_ARM64="$ROOT/npm/chamois-darwin-arm64"

VERSION=""
BINARY_PATH=""
SMOKE_TEST=0
ARCHIVE_DIR=""
SYNC_VERSION=0

usage() {
  cat <<'EOF'
Usage: scripts/prepare-npm.sh [options]

Builds (or takes) the release `chamois` binary, strips and ad-hoc signs it,
stages the binary and C ABI headers into `npm/chamois-darwin-arm64/`, and
optionally packs, smoke-tests, and builds a release tarball.

Options:
  --version <ver>     Expected version (default: version in npm/chamois/package.json)
  --sync-version      Write --version into npm package.json files if they differ
  --binary <path>     Use an existing release `chamois` binary instead of running swift build
  --smoke-test        Pack both npm packages and verify isolated install + --aot + compile
  --archive <dir>     Also write chamois-v<ver>-darwin-arm64.tar.gz + SHA256SUMS.txt into <dir>
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --sync-version)
      SYNC_VERSION=1
      shift
      ;;
    --binary)
      BINARY_PATH="${2:-}"
      shift 2
      ;;
    --smoke-test)
      SMOKE_TEST=1
      shift
      ;;
    --archive)
      ARCHIVE_DIR="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "prepare-npm.sh: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "prepare-npm.sh: expected Apple Silicon macOS (darwin/arm64), got $(uname -s)/$(uname -m)" >&2
  exit 1
fi

PKG_VERSION="$(node -p "require('$NPM_MAIN/package.json').version")"
if [[ -z "$VERSION" ]]; then
  VERSION="$PKG_VERSION"
fi

if [[ "$SYNC_VERSION" -eq 1 ]]; then
  node - "$VERSION" "$NPM_MAIN/package.json" "$NPM_ARM64/package.json" <<'NODE'
const fs = require("node:fs");
const [ver, mainPath, arm64Path] = process.argv.slice(2);
const mainPkg = JSON.parse(fs.readFileSync(mainPath, "utf8"));
mainPkg.version = ver;
mainPkg.optionalDependencies["chamois-darwin-arm64"] = ver;
fs.writeFileSync(mainPath, JSON.stringify(mainPkg, null, 2) + "\n");

const arm64Pkg = JSON.parse(fs.readFileSync(arm64Path, "utf8"));
arm64Pkg.version = ver;
fs.writeFileSync(arm64Path, JSON.stringify(arm64Pkg, null, 2) + "\n");
NODE
  PKG_VERSION="$VERSION"
fi

ARM64_VERSION="$(node -p "require('$NPM_ARM64/package.json').version")"
OPT_VERSION="$(node -p "require('$NPM_MAIN/package.json').optionalDependencies['chamois-darwin-arm64']")"
CLI_VERSION="$(sed -n 's/^let chamoisVersion = "\([^"]*\)"/\1/p' "$ROOT/Sources/ChamoisCLI/main.swift" | head -n 1)"

if [[ "$PKG_VERSION" != "$VERSION" || "$ARM64_VERSION" != "$VERSION" || "$OPT_VERSION" != "$VERSION" ]]; then
  echo "prepare-npm.sh: version mismatch:" >&2
  echo "  expected:                 $VERSION" >&2
  echo "  npm/chamois:              $PKG_VERSION" >&2
  echo "  npm/chamois-darwin-arm64: $ARM64_VERSION" >&2
  echo "  optionalDependencies:     $OPT_VERSION" >&2
  echo "Pass --sync-version to update npm package manifests." >&2
  exit 1
fi

if [[ "$CLI_VERSION" != "$VERSION" ]]; then
  echo "prepare-npm.sh: Sources/ChamoisCLI/main.swift chamoisVersion ($CLI_VERSION) != $VERSION" >&2
  exit 1
fi

if [[ -z "$BINARY_PATH" ]]; then
  echo "==> Building release chamois binary..."
  CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois --package-path "$ROOT"
  BIN_DIR="$(CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois --package-path "$ROOT" --show-bin-path)"
  BINARY_PATH="$BIN_DIR/chamois"
fi

if [[ ! -f "$BINARY_PATH" ]]; then
  echo "prepare-npm.sh: binary not found at $BINARY_PATH" >&2
  exit 1
fi

echo "==> Staging binary and C ABI headers into npm/chamois-darwin-arm64..."
mkdir -p "$NPM_ARM64/bin" "$NPM_ARM64/include"
cp "$BINARY_PATH" "$NPM_ARM64/bin/chamois"
strip -x "$NPM_ARM64/bin/chamois"
codesign --force --sign - "$NPM_ARM64/bin/chamois"
codesign --verify --strict "$NPM_ARM64/bin/chamois"
chmod 755 "$NPM_ARM64/bin/chamois"
chmod 755 "$NPM_MAIN/bin/chamois.js" "$NPM_MAIN/bin/chamoisc.js"

rm -f "$NPM_ARM64/include"/*.h
cp "$ROOT/Sources/CChamoisABI/include"/*.h "$NPM_ARM64/include/"

cp "$ROOT/LICENSE" "$NPM_MAIN/LICENSE"
cp "$ROOT/LICENSE" "$NPM_ARM64/LICENSE"

BIN_SIZE="$(stat -f%z "$NPM_ARM64/bin/chamois")"
echo "    Staged bin/chamois ($BIN_SIZE bytes, ad-hoc signed)"
echo "    Staged headers: $(ls "$NPM_ARM64/include"/*.h | xargs -n1 basename | tr '\n' ' ')"

if [[ -n "$ARCHIVE_DIR" ]]; then
  echo "==> Creating GitHub Release tarball in $ARCHIVE_DIR..."
  mkdir -p "$ARCHIVE_DIR"
  STAGE_TMP="$(mktemp -d)"
  trap 'rm -rf "$STAGE_TMP"' EXIT
  BUNDLE_NAME="chamois-v${VERSION}-darwin-arm64"
  BUNDLE_DIR="$STAGE_TMP/$BUNDLE_NAME"
  mkdir -p "$BUNDLE_DIR/bin" "$BUNDLE_DIR/include"
  cp "$NPM_ARM64/bin/chamois" "$BUNDLE_DIR/bin/chamois"
  cp "$NPM_ARM64/include"/*.h "$BUNDLE_DIR/include/"
  cp "$ROOT/LICENSE" "$BUNDLE_DIR/LICENSE"
  cp "$NPM_MAIN/README.md" "$BUNDLE_DIR/README.md"
  tar -czf "$ARCHIVE_DIR/${BUNDLE_NAME}.tar.gz" -C "$STAGE_TMP" "$BUNDLE_NAME"
  (
    cd "$ARCHIVE_DIR"
    shasum -a 256 "${BUNDLE_NAME}.tar.gz" > SHA256SUMS.txt
  )
  rm -rf "$STAGE_TMP"
  trap - EXIT
  echo "    Created $ARCHIVE_DIR/${BUNDLE_NAME}.tar.gz"
fi

if [[ "$SMOKE_TEST" -eq 1 ]]; then
  echo "==> Packing and smoke-testing npm packages in isolated temp directory..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  ARM64_TGZ="$TMP_DIR/$(cd "$NPM_ARM64" && npm pack --silent --pack-destination "$TMP_DIR" | tail -n 1)"
  MAIN_TGZ="$TMP_DIR/$(cd "$NPM_MAIN" && npm pack --silent --pack-destination "$TMP_DIR" | tail -n 1)"

  echo "    Packed $(basename "$ARM64_TGZ") ($(stat -f%z "$ARM64_TGZ") bytes)"
  echo "    Packed $(basename "$MAIN_TGZ") ($(stat -f%z "$MAIN_TGZ") bytes)"

  # Verify tarball contents include binary + DispatchABI.h and exclude .gitkeep
  ARM64_FILES="$(tar -tzf "$ARM64_TGZ")"
  grep -qx 'package/bin/chamois' <<< "$ARM64_FILES"
  grep -qx 'package/include/DispatchABI.h' <<< "$ARM64_FILES"
  if grep -q '\.gitkeep' <<< "$ARM64_FILES"; then
    echo "prepare-npm.sh: unexpected .gitkeep in $(basename "$ARM64_TGZ")" >&2
    exit 1
  fi

  TEST_DIR="$TMP_DIR/consumer"
  mkdir -p "$TEST_DIR"
  (
    cd "$TEST_DIR"
    npm init -y >/dev/null 2>&1
    npm install --offline --no-audit --no-fund "$ARM64_TGZ" "$MAIN_TGZ" >/dev/null 2>&1

    VER_OUT="$(./node_modules/.bin/chamois --version)"
    [[ "$VER_OUT" == "chamois $VERSION" ]] || { echo "Unexpected version: $VER_OUT" >&2; exit 1; }

    EVAL_OUT="$(./node_modules/.bin/chamois -p 'const xs: number[] = [1, 2, 3, 4]; xs.reduce((a, b) => a + b, 0)' --ts)"
    [[ "$EVAL_OUT" == "10" ]] || { echo "Unexpected eval output: $EVAL_OUT" >&2; exit 1; }

    AOT_OUT="$(./node_modules/.bin/chamois -p 'function sum(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; return s; } sum(100)' --ts --aot)"
    [[ "$AOT_OUT" == "4950" ]] || { echo "Unexpected AOT output: $AOT_OUT" >&2; exit 1; }

    cat > app.ts <<'TS'
function square(x: number): number { return x * x; }
console.log(square(7));
TS
    ./node_modules/.bin/chamois compile app.ts -o app.chbc
    CHBC_OUT="$(./node_modules/.bin/chamois app.chbc)"
    [[ "$CHBC_OUT" == "49" ]] || { echo "Unexpected .chbc output: $CHBC_OUT" >&2; exit 1; }

    ./node_modules/.bin/chamoisc app.ts -o app2.chbc
    CHBC2_OUT="$(./node_modules/.bin/chamois app2.chbc)"
    [[ "$CHBC2_OUT" == "49" ]] || { echo "Unexpected chamoisc output: $CHBC2_OUT" >&2; exit 1; }

    ./node_modules/.bin/chamois emit-c app.ts | grep -q '#include "DispatchABI.h"'

    INTL_OUT="$(./node_modules/.bin/chamois -p 'new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" }).format(1234.5)')"
    [[ "$INTL_OUT" == '$1,234.50' ]] || { echo "Unexpected Intl output: $INTL_OUT" >&2; exit 1; }

    ./node_modules/.bin/chamois --profile-out app.cpuprofile -e 'function work(n){let s=0;for(let i=0;i<n;i++)s+=i;return s;} work(50000);'
    [[ -s app.cpuprofile ]] || { echo "Expected non-empty app.cpuprofile" >&2; exit 1; }

    ./node_modules/.bin/chamois build app.ts -o ./app-bin
    codesign --verify --strict ./app-bin
    BIN_OUT="$(./app-bin)"
    [[ "$BIN_OUT" == "49" ]] || { echo "Unexpected standalone binary output: $BIN_OUT" >&2; exit 1; }

    node - <<'NODE'
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const chamois = require("chamois");

assert.ok(fs.existsSync(chamois.binPath()), "binPath should exist");
const inc = chamois.includePath();
assert.ok(inc && fs.existsSync(path.join(inc, "DispatchABI.h")), "includePath should contain DispatchABI.h");
assert.equal(chamois.exec(["-p", "6 * 7"]).trim(), "42");
chamois.compile("app.ts", "app3.chbc", { typescript: true });
assert.equal(chamois.exec(["app3.chbc"]).trim(), "49");
chamois.build("app.ts", "app-bin-api", { typescript: true });
assert.equal(execFileSync("./app-bin-api", [], { encoding: "utf8" }).trim(), "49");
const prof = JSON.parse(fs.readFileSync("app.cpuprofile", "utf8"));
assert.ok(Array.isArray(prof.nodes) && prof.nodes.length >= 2, "cpuprofile should have nodes");
assert.equal(prof.samples.length, prof.timeDeltas.length, "samples and timeDeltas should match");
NODE
  )

  rm -rf "$TMP_DIR"
  trap - EXIT
  echo "==> Smoke test passed!"
fi
