#!/bin/bash
# Builds "Video Standardizer.app" from standartize/app/Sources with Apple's
# stock toolchain (Xcode or the Command Line Tools) and bundles the current
# standartize/Standardize-720p30-macOS-v1.sh. macOS only.
#
#   ./build_app.sh                      # both architectures
#   ./build_app.sh --arch arm64         # Apple silicon only (faster)
#   ./build_app.sh --install            # also copy the app to ~/Applications
#   ./build_app.sh --zip                # also write Video-Standardizer-<version>.zip
#
# Version: "<app/VERSION>.<number of commits that changed standartize/>", so every
# change gives a higher number. Raise app/VERSION by hand for big steps.
#
# Output: app/build/Video Standardizer.app
set -euo pipefail

APP_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_DIR=$(dirname "$APP_DIR")
SCRIPT_NAME="Standardize-720p30-macOS-v1.sh"
VERSION="$(tr -d ' \n' < "$APP_DIR/VERSION").$(git -C "$PROJECT_DIR" rev-list --count HEAD -- . 2>/dev/null || echo 0)"
BUILD=""
OUT="$APP_DIR/build"
ARCHS="arm64 x86_64"
MIN_MACOS="13.0"
ZIP=0
INSTALL=0

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION=$2; shift 2 ;;
    --build) BUILD=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    --arch) ARCHS=$2; shift 2 ;;
    --zip) ZIP=1; shift ;;
    --install) INSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ "$(uname -s)" = "Darwin" ] || { echo "ERROR: the app can only be built on macOS." >&2; exit 1; }
command -v xcrun >/dev/null 2>&1 || {
  echo "ERROR: Xcode Command Line Tools are required: run 'xcode-select --install'." >&2; exit 1;
}
case "$VERSION" in *[!0-9A-Za-z.-]*|'') echo "ERROR: bad version '$VERSION'" >&2; exit 2 ;; esac
COMMIT=$(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
[ -n "$BUILD" ] || BUILD=$COMMIT

SOURCES=("$APP_DIR"/Sources/Core/*.swift "$APP_DIR"/Sources/App/*.swift)
mkdir -p "$OUT/obj"
echo "Building Video Standardizer $VERSION ($BUILD) for: $ARCHS"
binaries=()
for arch in $ARCHS; do
  echo "  swiftc -target $arch-apple-macos$MIN_MACOS"
  xcrun swiftc -O -parse-as-library -module-name VideoStandardizer \
    -target "$arch-apple-macos$MIN_MACOS" \
    "${SOURCES[@]}" -o "$OUT/obj/VideoStandardizer-$arch"
  binaries+=("$OUT/obj/VideoStandardizer-$arch")
done
if [ "${#binaries[@]}" -eq 1 ]; then
  cp "${binaries[0]}" "$OUT/obj/VideoStandardizer"
else
  xcrun lipo -create "${binaries[@]}" -output "$OUT/obj/VideoStandardizer"
fi

APP="$OUT/Video Standardizer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/obj/VideoStandardizer" "$APP/Contents/MacOS/VideoStandardizer"
chmod 755 "$APP/Contents/MacOS/VideoStandardizer"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s/__COMMIT__/$COMMIT/" \
  "$APP_DIR/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# The script the app runs: always the one from this checkout.
cp "$PROJECT_DIR/$SCRIPT_NAME" "$APP/Contents/Resources/$SCRIPT_NAME"
chmod 755 "$APP/Contents/Resources/$SCRIPT_NAME"
if [ -d "$APP_DIR/AppIcon.iconset" ]; then
  xcrun iconutil -c icns "$APP_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
fi

plutil -lint "$APP/Contents/Info.plist" >/dev/null
# Ad-hoc signature: required on Apple silicon, no developer account needed.
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/VideoStandardizer" --self-test

echo "Built: $APP"
if [ "$ZIP" = "1" ]; then
  ZIP_FILE="$OUT/Video-Standardizer-$VERSION.zip"
  rm -f "$ZIP_FILE"
  ditto -c -k --keepParent "$APP" "$ZIP_FILE"
  echo "Zipped: $ZIP_FILE"
fi
if [ "$INSTALL" = "1" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Video Standardizer.app"
  ditto "$APP" "$HOME/Applications/Video Standardizer.app"
  echo "Installed: $HOME/Applications/Video Standardizer.app"
  # "open" only brings an already running copy to the front, so the old version would stay in use.
  if pgrep -f "Video Standardizer.app/Contents/MacOS/VideoStandardizer" >/dev/null 2>&1; then
    echo
    echo "NOTE: Video Standardizer is still open and is the OLD version."
    echo "      Quit it (Cmd+Q) and open it again to use the one just installed."
  fi
fi
