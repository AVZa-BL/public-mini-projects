#!/bin/bash
# Builds "Drive Mirror.app" from mirror/app/Sources with Apple's stock
# toolchain (Xcode or the Command Line Tools), bundling the current
# mirror_external_drives.command. macOS only; CI runs it on a macOS runner.
#
#   ./build_app.sh                      # version from the latest mirror-v* tag
#   ./build_app.sh --version 1.2.0 --build 57 --zip
#   ./build_app.sh --arch arm64         # single architecture (faster)
#
# Output: <out>/Drive Mirror.app and, with --zip, <out>/Drive-Mirror-<version>.zip
set -euo pipefail

APP_DIR=$(cd "$(dirname "$0")" && pwd)
MIRROR_DIR=$(dirname "$APP_DIR")
VERSION=""
BUILD=""
OUT="$APP_DIR/build"
ARCHS="arm64 x86_64"
MIN_MACOS="13.0"
ZIP=0

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION=$2; shift 2 ;;
    --build) BUILD=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    --arch) ARCHS=$2; shift 2 ;;
    --zip) ZIP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ "$(uname -s)" = "Darwin" ] || { echo "ERROR: the app can only be built on macOS." >&2; exit 1; }
command -v xcrun >/dev/null 2>&1 || {
  echo "ERROR: Xcode Command Line Tools are required: run 'xcode-select --install'." >&2; exit 1;
}
# Prefer a full Xcode when only the Command Line Tools are selected: from the
# macOS 27 SDK on, SwiftUI declares its state wrapper and relatives as macros
# whose plugin (SwiftUIMacros) ships inside Xcode only. The sources avoid
# those macros, so the Command Line Tools still work; Xcode is simply the
# safer toolchain when it is there.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  case "$(xcode-select -p 2>/dev/null || true)" in
    */CommandLineTools*)
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
      echo "Using Xcode's toolchain ($DEVELOPER_DIR) instead of the Command Line Tools." ;;
  esac
fi
echo "Toolchain: $(xcrun swiftc --version 2>/dev/null | head -n 1 || echo unknown); SDK: macOS $(xcrun --show-sdk-version 2>/dev/null || echo unknown)"

if [ -z "$VERSION" ]; then
  tag=$(git -C "$MIRROR_DIR" describe --tags --match 'mirror-v*' --abbrev=0 2>/dev/null || true)
  VERSION=${tag#mirror-v}
  [ -n "$VERSION" ] || VERSION="0.0.0"
fi
COMMIT=$(git -C "$MIRROR_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
[ -n "$BUILD" ] || BUILD=$COMMIT

case "$VERSION" in
  *[!0-9A-Za-z.-]*|'') echo "ERROR: version '$VERSION' must be digits, dots, letters or dashes." >&2; exit 2 ;;
esac
case "$BUILD" in
  *[!0-9A-Za-z.-]*|'') echo "ERROR: build '$BUILD' must be digits, dots, letters or dashes." >&2; exit 2 ;;
esac

SOURCES=("$APP_DIR"/Sources/Core/*.swift "$APP_DIR"/Sources/App/*.swift)
mkdir -p "$OUT/obj"

echo "Building Drive Mirror $VERSION ($BUILD, commit $COMMIT) for: $ARCHS"
binaries=()
for arch in $ARCHS; do
  echo "  swiftc -target $arch-apple-macos$MIN_MACOS"
  compile_log="$OUT/obj/swiftc-$arch.log"
  if ! xcrun swiftc -O -parse-as-library -module-name DriveMirror \
    -target "$arch-apple-macos$MIN_MACOS" \
    "${SOURCES[@]}" -o "$OUT/obj/DriveMirror-$arch" 2>&1 | tee "$compile_log"; then
    if grep -q 'SwiftUIMacros' "$compile_log"; then
      cat >&2 <<'HINT'

ERROR: this SDK implements a SwiftUI property wrapper as a macro (SwiftUIMacros),
and the macro plugin is only part of a full Xcode, not of the Command Line Tools.
Either install Xcode and select it:
    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
or keep Sources/App free of the macro-backed wrappers (state, binding,
environment and relatives); use ObservableObject with the StateObject,
ObservedObject and EnvironmentObject wrappers instead, which are plain
property wrappers. See mirror/CODEX_HANDOFF.md, invariant 33.
HINT
    fi
    echo "ERROR: swiftc failed for $arch (log: $compile_log)." >&2
    exit 1
  fi
  binaries+=("$OUT/obj/DriveMirror-$arch")
done
if [ "${#binaries[@]}" -eq 1 ]; then
  cp "${binaries[0]}" "$OUT/obj/DriveMirror"
else
  xcrun lipo -create "${binaries[@]}" -output "$OUT/obj/DriveMirror"
fi

APP="$OUT/Drive Mirror.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/obj/DriveMirror" "$APP/Contents/MacOS/DriveMirror"
chmod 755 "$APP/Contents/MacOS/DriveMirror"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s/__COMMIT__/$COMMIT/" \
  "$APP_DIR/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# The script the app runs: always the one from this checkout.
cp "$MIRROR_DIR/mirror_external_drives.command" "$APP/Contents/Resources/mirror_external_drives.command"
chmod 755 "$APP/Contents/Resources/mirror_external_drives.command"
if [ -d "$APP_DIR/AppIcon.iconset" ]; then
  xcrun iconutil -c icns "$APP_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
fi

plutil -lint "$APP/Contents/Info.plist" >/dev/null
# Ad-hoc signature: required on Apple silicon, no developer account needed.
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "Built: $APP"
if [ "$ZIP" = "1" ]; then
  ZIP_FILE="$OUT/Drive-Mirror-$VERSION.zip"
  rm -f "$ZIP_FILE"
  # ditto keeps the bundle's permissions and metadata, unlike plain zip.
  ditto -c -k --keepParent "$APP" "$ZIP_FILE"
  echo "Zipped: $ZIP_FILE"
fi
