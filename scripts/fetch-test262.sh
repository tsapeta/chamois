#!/usr/bin/env bash
set -euo pipefail

PINNED_SHA="44cb9212bee64bec2775f53af2c988662818eb66"
DEST="$(cd "$(dirname "$0")/.." && pwd)/.test262"

if [ -d "$DEST/.git" ]; then
  echo "test262 already present at $DEST ($(git -C "$DEST" rev-parse --short HEAD))"
  exit 0
fi

# Fetch the pinned commit alone (one shallow download), not the tip of the default branch.
git init --quiet "$DEST"
git -C "$DEST" remote add origin https://github.com/tc39/test262.git
git -C "$DEST" fetch --quiet --depth 1 origin "$PINNED_SHA"
git -C "$DEST" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
echo "Fetched test262 at $(git -C "$DEST" rev-parse HEAD)"
