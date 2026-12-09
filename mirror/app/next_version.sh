#!/bin/bash
# Prints the next Drive Mirror version from the existing mirror-v* tags.
#
#   next_version.sh [--bump patch|minor|major|auto] [--tags "mirror-v1.0.0 mirror-v1.1.0"]
#                   [--message "commit message"]
#
# Without --tags the tags come from git. With --bump auto (the default) the
# commit message decides: "#major" bumps the major number, "#minor" the minor
# one, anything else the patch number. Without any tag the first version is
# 1.0.0. Output, one per line: version=X.Y.Z and tag=mirror-vX.Y.Z.
# The tags read from git always count mirror-v1.0.8 as well: the last release
# published before the app moved to this repository, so the next one is newer.
set -euo pipefail

BUMP=auto
TAGS=""
TAGS_GIVEN=0
MESSAGE=""
MESSAGE_GIVEN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --bump) BUMP=$2; shift 2 ;;
    --tags) TAGS=$2; TAGS_GIVEN=1; shift 2 ;;
    --message) MESSAGE=$2; MESSAGE_GIVEN=1; shift 2 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ "$TAGS_GIVEN" = "0" ]; then
  TAGS="$(git tag -l 'mirror-v*' 2>/dev/null | tr '\n' ' ' || true) mirror-v1.0.8"
fi
if [ "$MESSAGE_GIVEN" = "0" ] && [ "$BUMP" = "auto" ]; then
  MESSAGE=$(git log -1 --format=%B 2>/dev/null || true)
fi

if [ "$BUMP" = "auto" ]; then
  case "$MESSAGE" in
    *'#major'*) BUMP="major" ;;
    *'#minor'*) BUMP="minor" ;;
    *) BUMP="patch" ;;
  esac
fi
case "$BUMP" in
  patch|minor|major) ;;
  *) echo "ERROR: --bump must be patch, minor, major or auto." >&2; exit 2 ;;
esac

best_major=-1; best_minor=0; best_patch=0
for tag in $TAGS; do
  case "$tag" in
    mirror-v[0-9]*.[0-9]*.[0-9]*) ;;
    *) continue ;;
  esac
  version=${tag#mirror-v}
  IFS=. read -r major minor patch <<EOV
$version
EOV
  case "$major$minor$patch" in
    *[!0-9]*|'') continue ;;
  esac
  if [ "$major" -gt "$best_major" ] ||
    { [ "$major" -eq "$best_major" ] && [ "$minor" -gt "$best_minor" ]; } ||
    { [ "$major" -eq "$best_major" ] && [ "$minor" -eq "$best_minor" ] && [ "$patch" -gt "$best_patch" ]; }; then
    best_major=$major; best_minor=$minor; best_patch=$patch
  fi
done

if [ "$best_major" -lt 0 ]; then
  next="1.0.0"
else
  case "$BUMP" in
    major) next="$((best_major + 1)).0.0" ;;
    minor) next="$best_major.$((best_minor + 1)).0" ;;
    patch) next="$best_major.$best_minor.$((best_patch + 1))" ;;
  esac
fi
echo "version=$next"
echo "tag=mirror-v$next"
