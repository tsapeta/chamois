#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ALL_PLATFORMS=(darwin-arm64 linux-x64 linux-arm64 win32-x64 win32-arm64)

VERSION=""
BUMP_VERSION=""
ARCHIVES_DIR=""
GH_RELEASE_TAG=""
USE_GH_RELEASE=0
PLATFORMS_CSV=""
INCLUDE_ROOT=1
INCLUDE_RN=1
STAGE_ONLY=0
SMOKE_TEST=0
DRY_RUN=0
DIST_TAG="latest"
PROVENANCE="auto"
OTP=""

usage() {
  cat <<'EOF'
Usage: scripts/publish-npm.sh [options]

Stages, verifies, smoke-tests, and publishes the cross-platform Chamois npm packages:
  - @chamois/darwin-arm64
  - @chamois/linux-x64
  - @chamois/linux-arm64
  - @chamois/win32-x64
  - @chamois/win32-arm64
  - chamois (meta-package with optionalDependencies, published after the platforms)
  - @chamois/react-native (needs `chamois`, published last)

npm accepts Trusted Publishing only for packages that exist, so CI skips a package that npm does not
know yet. Publish its first version from a computer after `npm login`:
  ./scripts/publish-npm.sh --from-github-release

Options:
  --bump <ver>                 Bump version across Swift CLI and all 7 npm manifests
  --version <ver>              Release version (default: version in npm/chamois/package.json)
  --from-archives <dir>        Stage binaries and headers from release archives in <dir>
  --from-github-release [tag]  Download release archives via `gh release download` (default tag: v<ver>)
  --platforms <csv>            Comma-separated subset of platforms
                               (default: darwin-arm64,linux-x64,linux-arm64,win32-x64,win32-arm64)
  --no-root                    Skip packing and publishing the root `chamois` package
  --no-react-native            Skip packing and publishing `@chamois/react-native`
  --stage-only                 Stage and verify packages without running `npm publish`
  --smoke-test                 Pack tarballs, check contents, and test installing the host platform
  --dry-run                    Run all checks and `npm publish --dry-run` without uploading
  --tag <dist-tag>             npm dist-tag (default: latest)
  --provenance                 Pass `--provenance` to `npm publish` (default on GitHub Actions)
  --no-provenance              Do not pass `--provenance` to `npm publish` (default locally)
  --otp <code>                 One-time password for local 2FA `npm publish`
  -h, --help                   Show this help

Examples:
  # Bump all manifests and the CLI version to 0.4.0
  ./scripts/publish-npm.sh --bump 0.4.0

  # Dry-run and smoke-test all 6 packages from an existing GitHub Release
  ./scripts/publish-npm.sh --from-github-release v0.3.0 --smoke-test --dry-run

  # Bootstrap the 4 new Linux/Windows packages from the v0.3.0 GitHub Release
  ./scripts/publish-npm.sh --from-github-release v0.3.0 \
    --platforms linux-x64,linux-arm64,win32-x64,win32-arm64 --no-root --smoke-test

  # Publish all 6 packages in CI from downloaded workflow artifacts
  ./scripts/publish-npm.sh --version 0.4.0 --from-archives release-assets --smoke-test --provenance
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bump)
      BUMP_VERSION="${2:-}"
      shift 2
      ;;
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --from-archives)
      ARCHIVES_DIR="${2:-}"
      shift 2
      ;;
    --from-github-release)
      USE_GH_RELEASE=1
      if [[ $# -ge 2 && "${2:-}" != -* ]]; then
        GH_RELEASE_TAG="$2"
        shift 2
      else
        shift
      fi
      ;;
    --platforms)
      PLATFORMS_CSV="${2:-}"
      shift 2
      ;;
    --no-root)
      INCLUDE_ROOT=0
      shift
      ;;
    --no-react-native)
      INCLUDE_RN=0
      shift
      ;;
    --stage-only)
      STAGE_ONLY=1
      shift
      ;;
    --smoke-test)
      SMOKE_TEST=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --tag)
      DIST_TAG="${2:-}"
      shift 2
      ;;
    --provenance)
      PROVENANCE="1"
      shift
      ;;
    --no-provenance)
      PROVENANCE="0"
      shift
      ;;
    --otp)
      OTP="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "publish-npm.sh: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -n "$ARCHIVES_DIR" && "$USE_GH_RELEASE" -eq 1 ]]; then
  echo "publish-npm.sh: pass either --from-archives or --from-github-release, not both" >&2
  exit 1
fi

# Bump versions across Swift CLI and all npm manifests.
if [[ -n "$BUMP_VERSION" ]]; then
  if [[ ! "$BUMP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    echo "publish-npm.sh: invalid semver version '$BUMP_VERSION'" >&2
    exit 1
  fi
  echo "==> Bumping Chamois version to $BUMP_VERSION..."
  node - "$ROOT" "$BUMP_VERSION" "${ALL_PLATFORMS[@]}" <<'NODE'
const fs = require("node:fs");
const path = require("node:path");

const [root, ver, ...platforms] = process.argv.slice(2);

const cliPath = path.join(root, "Sources", "ChamoisCLI", "main.swift");
const cliSrc = fs.readFileSync(cliPath, "utf8");
const cliNext = cliSrc.replace(
  /^let chamoisVersion = "[^"]*"/m,
  `let chamoisVersion = "${ver}"`
);
if (cliNext === cliSrc && !cliSrc.includes(`let chamoisVersion = "${ver}"`)) {
  throw new Error(`Could not find chamoisVersion in ${cliPath}`);
}
fs.writeFileSync(cliPath, cliNext);

// The podspec reads its version from this file.
const rnPath = path.join(root, "npm", "chamois-react-native", "package.json");
const rnPkg = JSON.parse(fs.readFileSync(rnPath, "utf8"));
rnPkg.version = ver;
rnPkg.dependencies.chamois = ver;
fs.writeFileSync(rnPath, JSON.stringify(rnPkg, null, 2) + "\n");

const mainPath = path.join(root, "npm", "chamois", "package.json");
const mainPkg = JSON.parse(fs.readFileSync(mainPath, "utf8"));
mainPkg.version = ver;
mainPkg.optionalDependencies = mainPkg.optionalDependencies || {};
for (const p of platforms) {
  delete mainPkg.optionalDependencies[`chamois-${p}`];
  mainPkg.optionalDependencies[`@chamois/${p}`] = ver;
}
fs.writeFileSync(mainPath, JSON.stringify(mainPkg, null, 2) + "\n");

for (const p of platforms) {
  const pkgPath = path.join(root, "npm", `chamois-${p}`, "package.json");
  const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
  pkg.version = ver;
  fs.writeFileSync(pkgPath, JSON.stringify(pkg, null, 2) + "\n");
}
NODE
  echo "    Updated Sources/ChamoisCLI/main.swift"
  echo "    Updated npm/chamois-react-native/package.json"
  echo "    Updated npm/chamois/package.json and all ${#ALL_PLATFORMS[@]} platform manifests"
  if [[ -z "$VERSION" ]]; then
    VERSION="$BUMP_VERSION"
  fi
  if [[ -z "$ARCHIVES_DIR" && "$USE_GH_RELEASE" -eq 0 && "$SMOKE_TEST" -eq 0 && "$STAGE_ONLY" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
    exit 0
  fi
fi

if [[ -z "$VERSION" ]]; then
  VERSION="$(node -p "require('$ROOT/npm/chamois/package.json').version")"
fi

SELECTED_PLATFORMS=()
if [[ -n "$PLATFORMS_CSV" ]]; then
  IFS=',' read -r -a SELECTED_PLATFORMS <<< "$PLATFORMS_CSV"
  for p in "${SELECTED_PLATFORMS[@]}"; do
    valid=0
    for ap in "${ALL_PLATFORMS[@]}"; do
      if [[ "$p" == "$ap" ]]; then
        valid=1
        break
      fi
    done
    if [[ "$valid" -ne 1 ]]; then
      echo "publish-npm.sh: unsupported platform '$p' (expected one of: ${ALL_PLATFORMS[*]})" >&2
      exit 1
    fi
  done
else
  SELECTED_PLATFORMS=("${ALL_PLATFORMS[@]}")
fi

# Verify all versions in the repository match $VERSION before staging or publishing.
echo "==> Verifying version consistency for $VERSION..."
node - "$ROOT" "$VERSION" "${ALL_PLATFORMS[@]}" <<'NODE'
const fs = require("node:fs");
const path = require("node:path");

const [root, expected, ...platforms] = process.argv.slice(2);
const errors = [];

const cliPath = path.join(root, "Sources", "ChamoisCLI", "main.swift");
const cliMatch = fs.readFileSync(cliPath, "utf8").match(/^let chamoisVersion = "([^"]*)"/m);
const cliVer = cliMatch ? cliMatch[1] : "<missing>";
if (cliVer !== expected) {
  errors.push(`Sources/ChamoisCLI/main.swift: ${cliVer} (expected ${expected})`);
}

const rnPkg = JSON.parse(fs.readFileSync(path.join(root, "npm", "chamois-react-native", "package.json"), "utf8"));
if (rnPkg.version !== expected || rnPkg.dependencies.chamois !== expected) {
  errors.push(`npm/chamois-react-native/package.json: ${rnPkg.version}, needs chamois ${rnPkg.dependencies.chamois} (expected ${expected})`);
}

const mainPkg = JSON.parse(
  fs.readFileSync(path.join(root, "npm", "chamois", "package.json"), "utf8")
);
if (mainPkg.version !== expected) {
  errors.push(`npm/chamois/package.json: ${mainPkg.version} (expected ${expected})`);
}

for (const p of platforms) {
  const pkgName = `@chamois/${p}`;
  const dirName = `chamois-${p}`;
  const optVer = (mainPkg.optionalDependencies || {})[pkgName] || "<missing>";
  if (optVer !== expected) {
    errors.push(`npm/chamois optionalDependencies[${pkgName}]: ${optVer} (expected ${expected})`);
  }
  const platPkg = JSON.parse(
    fs.readFileSync(path.join(root, "npm", dirName, "package.json"), "utf8")
  );
  if (platPkg.name !== pkgName) {
    errors.push(`npm/${dirName}/package.json name: ${platPkg.name} (expected ${pkgName})`);
  }
  if (platPkg.version !== expected) {
    errors.push(`npm/${dirName}/package.json: ${platPkg.version} (expected ${expected})`);
  }
}

if (errors.length > 0) {
  console.error("publish-npm.sh: version mismatch detected:");
  for (const e of errors) console.error(`  - ${e}`);
  console.error(`Run './scripts/publish-npm.sh --bump ${expected}' to align all versions.`);
  process.exit(1);
}
NODE

WORK_TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$WORK_TMP"
}
trap cleanup EXIT

if [[ "$USE_GH_RELEASE" -eq 1 ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "publish-npm.sh: GitHub CLI 'gh' is required for --from-github-release" >&2
    exit 1
  fi
  if [[ -z "$GH_RELEASE_TAG" ]]; then
    GH_RELEASE_TAG="v${VERSION}"
  fi
  ARCHIVES_DIR="$WORK_TMP/gh-assets"
  mkdir -p "$ARCHIVES_DIR"
  echo "==> Downloading release archives for $GH_RELEASE_TAG via gh..."
  DL_ARGS=()
  for p in "${SELECTED_PLATFORMS[@]}"; do
    if [[ "$p" == win32-* ]]; then
      DL_ARGS+=(-p "chamois-v${VERSION}-${p}.zip")
    else
      DL_ARGS+=(-p "chamois-v${VERSION}-${p}.tar.gz")
    fi
  done
  if [[ "$INCLUDE_RN" -eq 1 ]]; then
    DL_ARGS+=(-p "chamois-v${VERSION}-react-native.tar.gz")
  fi
  gh release download "$GH_RELEASE_TAG" "${DL_ARGS[@]}" --dir "$ARCHIVES_DIR" --clobber
fi

extract_zip() {
  local zip_path="$1"
  local dest_dir="$2"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$zip_path" -d "$dest_dir"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$zip_path" "$dest_dir"
  else
    echo "publish-npm.sh: need 'unzip' or 'python3' to extract $zip_path" >&2
    exit 1
  fi
}

if [[ -n "$ARCHIVES_DIR" ]]; then
  echo "==> Staging platform npm packages from $ARCHIVES_DIR..."
  for p in "${SELECTED_PLATFORMS[@]}"; do
    pkg_dir="$ROOT/npm/chamois-${p}"
    extract_dir="$WORK_TMP/extract-${p}"
    mkdir -p "$extract_dir"

    if [[ "$p" == win32-* ]]; then
      archive="$ARCHIVES_DIR/chamois-v${VERSION}-${p}.zip"
      if [[ ! -f "$archive" ]]; then
        echo "publish-npm.sh: missing archive $archive" >&2
        exit 1
      fi
      extract_zip "$archive" "$extract_dir"
    else
      archive="$ARCHIVES_DIR/chamois-v${VERSION}-${p}.tar.gz"
      if [[ ! -f "$archive" ]]; then
        echo "publish-npm.sh: missing archive $archive" >&2
        exit 1
      fi
      tar -xzf "$archive" -C "$extract_dir"
    fi

    bundle_dir="$extract_dir/chamois-v${VERSION}-${p}"
    if [[ ! -d "$bundle_dir" ]]; then
      echo "publish-npm.sh: expected directory $bundle_dir inside $(basename "$archive")" >&2
      exit 1
    fi

    mkdir -p "$pkg_dir/bin" "$pkg_dir/include"
    rm -f "$pkg_dir/bin/chamois" "$pkg_dir/bin/chamois.exe" "$pkg_dir/bin"/*.dll "$pkg_dir/include"/*.h

    if [[ "$p" == win32-* ]]; then
      if [[ ! -f "$bundle_dir/bin/chamois.exe" ]]; then
        echo "publish-npm.sh: missing bin/chamois.exe in $(basename "$archive")" >&2
        exit 1
      fi
      cp "$bundle_dir/bin/chamois.exe" "$pkg_dir/bin/chamois.exe"
      shopt -s nullglob
      dlls=("$bundle_dir/bin"/*.dll)
      shopt -u nullglob
      if [[ "${#dlls[@]}" -gt 0 ]]; then
        cp "${dlls[@]}" "$pkg_dir/bin/"
      fi
      echo "    Staged @chamois/${p}: chamois.exe + ${#dlls[@]} DLL(s)"
    else
      if [[ ! -f "$bundle_dir/bin/chamois" ]]; then
        echo "publish-npm.sh: missing bin/chamois in $(basename "$archive")" >&2
        exit 1
      fi
      cp "$bundle_dir/bin/chamois" "$pkg_dir/bin/chamois"
      chmod 755 "$pkg_dir/bin/chamois"
      echo "    Staged @chamois/${p}: bin/chamois"
    fi

    shopt -s nullglob
    headers=("$bundle_dir/include"/*.h)
    shopt -u nullglob
    if [[ "${#headers[@]}" -eq 0 ]]; then
      echo "publish-npm.sh: missing include/*.h in $(basename "$archive")" >&2
      exit 1
    fi
    cp "${headers[@]}" "$pkg_dir/include/"
    cp "$ROOT/LICENSE" "$pkg_dir/LICENSE"
  done

  if [[ "$INCLUDE_RN" -eq 1 ]]; then
    archive="$ARCHIVES_DIR/chamois-v${VERSION}-react-native.tar.gz"
    if [[ ! -f "$archive" ]]; then
      echo "publish-npm.sh: missing archive $archive" >&2
      exit 1
    fi
    tar -xzf "$archive" -C "$WORK_TMP"
    rm -rf "$ROOT/npm/chamois-react-native/ios"
    cp -R "$WORK_TMP/chamois-v${VERSION}-react-native/ios" "$ROOT/npm/chamois-react-native/ios"
    echo "    Staged @chamois/react-native: ios/"
    if [[ -d "$WORK_TMP/chamois-v${VERSION}-react-native/android/src/main/jniLibs" ]]; then
      rm -rf "$ROOT/npm/chamois-react-native/android/src/main/jniLibs" \
        "$ROOT/npm/chamois-react-native/android/src/main/cpp/vendor"
      cp -R "$WORK_TMP/chamois-v${VERSION}-react-native/android/src/main/jniLibs" \
        "$ROOT/npm/chamois-react-native/android/src/main/jniLibs"
      cp -R "$WORK_TMP/chamois-v${VERSION}-react-native/android/src/main/cpp/vendor" \
        "$ROOT/npm/chamois-react-native/android/src/main/cpp/vendor"
      echo "    Staged @chamois/react-native: android/"
    fi
  fi
fi

# Files that the npm package for React Native must have. `npm pack` leaves out missing files without an error.
RN_FILES=(
  Package.swift ChamoisReactNative.podspec app.plugin.js LICENSE README.md
  bin/hermesc bin/hermesc-android bin/hermesc-android.cmd tools/build/bin/hermesc
  lib/androidPlugin.js lib/exportCompiler.js lib/hermesc.js lib/runtimeVersion.js
  android/build.gradle android/proguard-rules.pro android/src/main/AndroidManifest.xml
  android/src/main/java/com/chamois/reactnative/ChamoisInstance.kt
  android/src/main/java/com/chamois/reactnative/ChamoisReactNativePackage.kt
  android/src/main/cpp/CMakeLists.txt android/src/main/cpp/JChamoisInstance.h
  android/src/main/cpp/JChamoisInstance.cpp android/src/main/cpp/OnLoad.cpp
  ios/ChamoisJSIRuntime.cpp ios/ChamoisRuntimeFactory.cpp ios/include/ChamoisJSIRuntime.h ios/include/ChamoisRuntimeFactory.h
  ios/include/ChamoisJSIBridge.h ios/include/DispatchABI.h ios/include/module.modulemap
  ios/ChamoisEngine.xcframework/Info.plist
  ios/ChamoisEngine.xcframework/ios-arm64/libChamoisEngine.a
  ios/ChamoisEngine.xcframework/ios-arm64_x86_64-simulator/libChamoisEngine.a
)
if [[ "$INCLUDE_RN" -eq 1 ]]; then
  for file in "${RN_FILES[@]}"; do
    if [[ ! -s "$ROOT/npm/chamois-react-native/$file" ]]; then
      echo "publish-npm.sh: npm/chamois-react-native/$file is missing. Run scripts/prepare-react-native.sh or pass --no-react-native" >&2
      exit 1
    fi
  done
fi

cp "$ROOT/LICENSE" "$ROOT/npm/chamois/LICENSE"
chmod 755 "$ROOT/npm/chamois/bin/chamois.js" "$ROOT/npm/chamois/bin/chamoisc.js"

# Verify staged binary formats, architectures, permissions, and headers for every selected platform.
echo "==> Verifying staged binaries and headers..."
node - "$ROOT" "${SELECTED_PLATFORMS[@]}" <<'NODE'
const fs = require("node:fs");
const path = require("node:path");

const [root, ...platforms] = process.argv.slice(2);

function readHeaderBytes(filePath, length) {
  const fd = fs.openSync(filePath, "r");
  try {
    const buf = Buffer.alloc(length);
    const n = fs.readSync(fd, buf, 0, length, 0);
    return buf.subarray(0, n);
  } finally {
    fs.closeSync(fd);
  }
}

for (const p of platforms) {
  const pkgDir = path.join(root, "npm", `chamois-${p}`);
  const isWin = p.startsWith("win32-");
  const binPath = path.join(pkgDir, "bin", isWin ? "chamois.exe" : "chamois");
  if (!fs.existsSync(binPath)) {
    throw new Error(`Missing staged binary: ${binPath}`);
  }
  const stat = fs.statSync(binPath);
  if (!isWin && (stat.mode & 0o111) === 0) {
    throw new Error(`Binary is not executable: ${binPath}`);
  }

  const hdr = readHeaderBytes(binPath, 4096);
  if (p === "darwin-arm64") {
    const magic = hdr.readUInt32LE(0);
    const cputype = hdr.readUInt32LE(4);
    if (magic !== 0xfeedfacf || cputype !== 0x0100000c) {
      throw new Error(
        `${binPath}: expected Mach-O arm64 (0xfeedfacf/0x0100000c), got 0x${magic.toString(16)}/0x${cputype.toString(16)}`
      );
    }
  } else if (p === "linux-x64" || p === "linux-arm64") {
    if (hdr[0] !== 0x7f || hdr[1] !== 0x45 || hdr[2] !== 0x4c || hdr[3] !== 0x46) {
      throw new Error(`${binPath}: expected ELF magic`);
    }
    const eiClass = hdr[4];
    const eiData = hdr[5];
    const eMachine = hdr.readUInt16LE(18);
    const wantMachine = p === "linux-x64" ? 62 : 183;
    if (eiClass !== 2 || eiData !== 1 || eMachine !== wantMachine) {
      throw new Error(
        `${binPath}: expected ELF64 LE machine ${wantMachine}, got class=${eiClass} data=${eiData} machine=${eMachine}`
      );
    }
  } else if (p === "win32-x64" || p === "win32-arm64") {
    if (hdr[0] !== 0x4d || hdr[1] !== 0x5a) {
      throw new Error(`${binPath}: expected MZ DOS header`);
    }
    const peOff = hdr.readUInt32LE(0x3c);
    if (
      peOff + 6 > hdr.length ||
      hdr[peOff] !== 0x50 ||
      hdr[peOff + 1] !== 0x45 ||
      hdr[peOff + 2] !== 0 ||
      hdr[peOff + 3] !== 0
    ) {
      throw new Error(`${binPath}: invalid PE signature at offset 0x${peOff.toString(16)}`);
    }
    const machine = hdr.readUInt16LE(peOff + 4);
    const wantMachine = p === "win32-x64" ? 0x8664 : 0xaa64;
    if (machine !== wantMachine) {
      throw new Error(
        `${binPath}: expected PE machine 0x${wantMachine.toString(16)}, got 0x${machine.toString(16)}`
      );
    }
    const dlls = fs
      .readdirSync(path.join(pkgDir, "bin"))
      .filter((name) => name.toLowerCase().endsWith(".dll"));
    if (dlls.length === 0) {
      throw new Error(`${pkgDir}/bin: expected bundled Swift runtime DLLs alongside chamois.exe`);
    }
  }

  const abiHeader = path.join(pkgDir, "include", "DispatchABI.h");
  if (!fs.existsSync(abiHeader)) {
    throw new Error(`Missing C ABI header: ${abiHeader}`);
  }
  const licPath = path.join(pkgDir, "LICENSE");
  if (!fs.existsSync(licPath)) {
    throw new Error(`Missing LICENSE: ${licPath}`);
  }

  const sizeMiB = (stat.size / (1024 * 1024)).toFixed(2);
  console.log(`    Verified @chamois/${p} (${sizeMiB} MiB binary, headers OK)`);
}
NODE

if [[ "$SMOKE_TEST" -eq 1 ]]; then
  echo "==> Packing and smoke-testing npm packages..."
  PACK_DIR="$WORK_TMP/pack"
  mkdir -p "$PACK_DIR"

  HOST_PLATFORM=""
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) HOST_PLATFORM="darwin-arm64" ;;
    Linux-x86_64) HOST_PLATFORM="linux-x64" ;;
    Linux-aarch64|Linux-arm64) HOST_PLATFORM="linux-arm64" ;;
  esac

  HOST_TGZ=""
  for p in "${SELECTED_PLATFORMS[@]}"; do
    pkg_dir="$ROOT/npm/chamois-${p}"
    tgz_name="$(cd "$pkg_dir" && npm pack --silent --pack-destination "$PACK_DIR" | tail -n 1)"
    tgz_path="$PACK_DIR/$tgz_name"
    tgz_bytes="$(node -p "require('node:fs').statSync(process.argv[1]).size" "$tgz_path")"
    tgz_mib="$(node -p "(Number(process.argv[1]) / (1024 * 1024)).toFixed(2)" "$tgz_bytes")"
    echo "    Packed $tgz_name ($tgz_mib MiB)"

    files="$(tar -tzf "$tgz_path")"
    if [[ "$p" == win32-* ]]; then
      grep -qx 'package/bin/chamois.exe' <<< "$files"
      grep -q '^package/bin/.*\.dll$' <<< "$files"
    else
      grep -qx 'package/bin/chamois' <<< "$files"
    fi
    grep -qx 'package/include/DispatchABI.h' <<< "$files"
    grep -qx 'package/LICENSE' <<< "$files"
    grep -qx 'package/README.md' <<< "$files"
    if grep -q '\.gitkeep' <<< "$files"; then
      echo "publish-npm.sh: unexpected .gitkeep in $tgz_name" >&2
      exit 1
    fi

    if [[ "$p" == "$HOST_PLATFORM" ]]; then
      HOST_TGZ="$tgz_path"
    fi
  done

  MAIN_TGZ=""
  if [[ "$INCLUDE_ROOT" -eq 1 ]]; then
    main_name="$(cd "$ROOT/npm/chamois" && npm pack --silent --pack-destination "$PACK_DIR" | tail -n 1)"
    MAIN_TGZ="$PACK_DIR/$main_name"
    main_bytes="$(node -p "require('node:fs').statSync(process.argv[1]).size" "$MAIN_TGZ")"
    echo "    Packed $main_name ($main_bytes bytes)"
  fi

  if [[ "$INCLUDE_RN" -eq 1 ]]; then
    rn_name="$(cd "$ROOT/npm/chamois-react-native" && npm pack --silent --pack-destination "$PACK_DIR" | tail -n 1)"
    files="$(tar -tzf "$PACK_DIR/$rn_name")"
    for file in "${RN_FILES[@]}"; do
      grep -qx "package/$file" <<< "$files" || { echo "publish-npm.sh: $file is not in $rn_name" >&2; exit 1; }
    done
    node --test "$ROOT/npm/chamois-react-native/test/package.test.js" > "$WORK_TMP/rn-test.log" 2>&1 \
      || { cat "$WORK_TMP/rn-test.log" >&2; echo "publish-npm.sh: the tests of npm/chamois-react-native failed" >&2; exit 1; }
    echo "    Packed $rn_name ($(node -p "require('node:fs').statSync(process.argv[1]).size" "$PACK_DIR/$rn_name") bytes)"
  fi

  if [[ -n "$HOST_TGZ" && -n "$MAIN_TGZ" ]]; then
    echo "==> Running isolated consumer install smoke test on $HOST_PLATFORM..."
    TEST_DIR="$WORK_TMP/consumer"
    mkdir -p "$TEST_DIR"
    (
      cd "$TEST_DIR"
      npm init -y >/dev/null 2>&1
      npm install --offline --no-audit --no-fund "$HOST_TGZ" "$MAIN_TGZ" >/dev/null 2>&1

      VER_OUT="$(./node_modules/.bin/chamois --version)"
      [[ "$VER_OUT" == "chamois $VERSION" ]] || { echo "Unexpected version: $VER_OUT" >&2; exit 1; }

      EVAL_OUT="$(./node_modules/.bin/chamois -p 'const xs: number[] = [1, 2, 3, 4]; xs.reduce((a, b) => a + b, 0)' --ts)"
      [[ "$EVAL_OUT" == "10" ]] || { echo "Unexpected eval output: $EVAL_OUT" >&2; exit 1; }

      if command -v clang >/dev/null 2>&1; then
        AOT_OUT="$(./node_modules/.bin/chamois -p 'function sum(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; return s; } sum(100)' --ts --aot)"
        [[ "$AOT_OUT" == "4950" ]] || { echo "Unexpected AOT output: $AOT_OUT" >&2; exit 1; }
      else
        echo "    (Skipping --aot check: clang not on PATH)"
      fi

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
      if [[ "$HOST_PLATFORM" == "darwin-arm64" ]]; then
        codesign --verify --strict ./app-bin
      fi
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
    echo "    Smoke test passed on $HOST_PLATFORM!"
  else
    echo "    Tarball checks passed (skipped runtime smoke test: host '$HOST_PLATFORM' or root not selected)"
  fi
fi

if [[ "$STAGE_ONLY" -eq 1 ]]; then
  echo "==> Staging complete (--stage-only)."
  exit 0
fi

# Resolve provenance default: enabled on GitHub Actions, disabled locally.
if [[ "$PROVENANCE" == "auto" ]]; then
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    PROVENANCE="1"
  else
    PROVENANCE="0"
  fi
fi

# Support both npm Trusted Publishing (OIDC, no token) and an optional NPM_TOKEN secret.
# Avoid setting an empty _authToken in .npmrc, which disables OIDC Trusted Publishing.
if [[ "$DRY_RUN" -eq 0 && -n "${NPM_TOKEN:-}" ]]; then
  npm config set "//registry.npmjs.org/:_authToken=${NPM_TOKEN}"
fi

if [[ "$DRY_RUN" -eq 0 && "$PROVENANCE" == "1" && -z "${NPM_TOKEN:-}" ]]; then
  if ! node -e '
    const { execSync } = require("node:child_process");
    const [M, m, p] = execSync("npm --version", { encoding: "utf8" }).trim().split(".").map(Number);
    process.exit((M > 11 || (M === 11 && (m > 5 || (m === 5 && p >= 1)))) ? 0 : 1);
  '; then
    echo "publish-npm.sh: npm Trusted Publishing (OIDC) requires npm >= 11.5.1 (found $(npm --version))" >&2
    exit 1
  fi
fi

PUBLISH_DIRS=()
for p in "${SELECTED_PLATFORMS[@]}"; do
  PUBLISH_DIRS+=("npm/chamois-${p}")
done
if [[ "$INCLUDE_ROOT" -eq 1 ]]; then
  PUBLISH_DIRS+=("npm/chamois")
fi
if [[ "$INCLUDE_RN" -eq 1 ]]; then
  PUBLISH_DIRS+=("npm/chamois-react-native")
fi

PUBLISH_FLAGS=(--access public --tag "$DIST_TAG")
if [[ "$PROVENANCE" == "1" ]]; then
  PUBLISH_FLAGS+=(--provenance)
fi
if [[ -n "$OTP" ]]; then
  PUBLISH_FLAGS+=(--otp "$OTP")
fi
if [[ "$DRY_RUN" -eq 1 ]]; then
  PUBLISH_FLAGS+=(--dry-run)
fi

echo "==> Publishing ${#PUBLISH_DIRS[@]} package(s) (version $VERSION, tag '$DIST_TAG', dry-run=$DRY_RUN)..."
for rel_dir in "${PUBLISH_DIRS[@]}"; do
  dir="$ROOT/$rel_dir"
  name="$(node -p "require('$dir/package.json').name")"
  existing="$(npm view "${name}@${VERSION}" version 2>/dev/null || true)"
  if [[ "$existing" == "$VERSION" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "    [dry-run] ${name}@${VERSION} is already published on npm (would skip); inspecting package with npm pack --dry-run..."
      (cd "$dir" && npm pack --dry-run)
    else
      echo "    ${name}@${VERSION} is already published on npm; skipping."
    fi
    continue
  fi
  registry_info="$(npm view "$name" version 2>&1 || true)"
  if [[ "${GITHUB_ACTIONS:-}" == "true" && "$DRY_RUN" -eq 0 && -z "${NPM_TOKEN:-}" && "$registry_info" == *E404* ]]; then
    echo "::warning::${name} is not on npm yet. Publish its first version from a computer: npm login && ./scripts/publish-npm.sh --from-github-release v${VERSION}"
    continue
  fi
  echo "    Publishing ${name}@${VERSION}..."
  (cd "$dir" && npm publish "${PUBLISH_FLAGS[@]}")
done

echo "==> Done!"
