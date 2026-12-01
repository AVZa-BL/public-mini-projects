#!/usr/bin/env bash
# Clone whisper.cpp at the pinned tag into third_party/whisper.cpp (gitignored).
# Fails unless the checked-out commit is the pinned one. Safe to run again.
set -euo pipefail

TAG="v1.9.6"
COMMIT="96ec4d9823e9d0211944172da35f9f29134af990"
URL="https://github.com/ggml-org/whisper.cpp.git"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="$here/third_party/whisper.cpp"

if [ -d "$dest/.git" ]; then
    head="$(git -C "$dest" rev-parse HEAD)"
    if [ "$head" = "$COMMIT" ] && [ -z "$(git -C "$dest" status --porcelain)" ]; then
        echo "whisper.cpp $TAG already at $COMMIT"
        exit 0
    fi
    echo "whisper.cpp in $dest is at $head or has local changes; cloning again"
    rm -rf "$dest"
fi

mkdir -p "$here/third_party"
rm -rf "$dest.tmp"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TAG" "$URL" "$dest.tmp"
head="$(git -C "$dest.tmp" rev-parse HEAD)"
if [ "$head" != "$COMMIT" ]; then
    echo "error: tag $TAG is $head, expected $COMMIT" >&2
    rm -rf "$dest.tmp"
    exit 1
fi
mv "$dest.tmp" "$dest"
echo "whisper.cpp $TAG at $COMMIT in $dest"
