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

# A library that the program links can load Foundation too.
loaded="$(DYLD_PRINT_LIBRARIES=1 "$binary" --version 2>&1 | grep -c '/CoreFoundation$' || true)"
if [[ "$loaded" != "0" ]]; then
  echo "check-start.sh: $binary loads CoreFoundation at its start" >&2
  exit 1
fi

directory="$(mktemp -d)"
trap 'rm -r "$directory"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=localhost -keyout "$directory/key.pem" -out "$directory/cert.pem" 2> /dev/null
if ! "$binary" "$(dirname "$0")/check-frameworks.mjs" "$directory/cert.pem" "$directory/key.pem" > /dev/null; then
  echo "check-start.sh: a framework does not work in $binary" >&2
  exit 1
fi
echo "check-start.sh: $binary starts without Foundation"
