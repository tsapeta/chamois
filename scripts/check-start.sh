#!/usr/bin/env bash
# Checks that a release CLI for macOS starts without Foundation (LLP 0006#start-without-foundation), and that the frameworks
# that it loads later work (check-frameworks.mjs).
#
# Usage: scripts/check-start.sh <path to chamois>
set -euo pipefail

binary="$1"
linked="$(otool -L "$binary" | tail -n +2 | awk '{print $1}')"
if grep -E '/(Core)?Foundation\.framework/|/Security\.framework/|/Network\.framework/|libswiftFoundation|libswiftCoreFoundation|libswiftCompression' <<< "$linked"; then
  echo "check-start.sh: $binary links the libraries above, so that each start loads Foundation. These symbols need them:" >&2
  nm -um "$binary" | grep -E '\(from (Core)?Foundation|\(from Security|\(from Network|\(from libswift(Core)?Foundation' | head -20 >&2 || true
  exit 1
fi

directory="$(mktemp -d)"
trap 'rm -r "$directory"' EXIT

# A library that the program links can load Foundation too. The Swift standard library of older systems does this for each
# Swift program, and the CLI cannot change that. So the check compares the CLI with an empty Swift program.
loads_foundation() {
  DYLD_PRINT_LIBRARIES=1 "$@" 2>&1 | grep -c '/CoreFoundation$' || true
}
if [[ "$(loads_foundation "$binary" --version)" != "0" ]]; then
  echo 'print("")' > "$directory/empty.swift"
  xcrun swiftc -O "$directory/empty.swift" -o "$directory/empty"
  if [[ "$(loads_foundation "$directory/empty")" == "0" ]]; then
    echo "check-start.sh: $binary loads CoreFoundation at its start, and an empty Swift program does not. The libraries before it:" >&2
    DYLD_PRINT_LIBRARIES=1 "$binary" --version 2>&1 | sed -n '1,/\/CoreFoundation$/p' >&2
    exit 1
  fi
  echo "check-start.sh: on macOS $(sw_vers -productVersion), an empty Swift program loads CoreFoundation too"
fi

openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=localhost -keyout "$directory/key.pem" -out "$directory/cert.pem" 2> /dev/null
if ! "$binary" "$(dirname "$0")/check-frameworks.mjs" "$directory/cert.pem" "$directory/key.pem" > /dev/null; then
  echo "check-start.sh: a framework does not work in $binary" >&2
  exit 1
fi
echo "check-start.sh: $binary does not load Foundation itself, and the frameworks work"
