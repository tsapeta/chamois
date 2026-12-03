#!/usr/bin/env bash
set -euo pipefail

PINNED_SHA="44cb9212bee64bec2775f53af2c988662818eb66"
DEST="$(cd "$(dirname "$0")/.." && pwd)/.test262"

if [ -d "$DEST/.git" ]; then
  echo "test262 already present at $DEST ($(git -C "$DEST" rev-parse --short HEAD))"
  exit 0
fi

git clone --depth 1 https://github.com/tc39/test262.git "$DEST"
if [ "$(git -C "$DEST" rev-parse HEAD)" != "$PINNED_SHA" ]; then
  git -C "$DEST" fetch --depth 1 origin "$PINNED_SHA" && git -C "$DEST" checkout "$PINNED_SHA"
fi
echo "Fetched test262 at $(git -C "$DEST" rev-parse HEAD)"
