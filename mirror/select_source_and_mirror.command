#!/bin/bash
# Drive Mirror selector: choose which of the three configured drives is the
# SOURCE; the other two become the mirror targets. Then runs
# mirror_external_drives.command with that assignment. Bash 3.2 compatible.
#
# Interactive (double-click or run in Terminal): shows a menu and asks for
# confirmation. Non-interactive: SOURCE_CHOICE=1|2|3 (or a drive name) and
# ASSUME_YES=1, e.g.
#   SOURCE_CHOICE=2 ASSUME_YES=1 ./select_source_and_mirror.command
#   ./select_source_and_mirror.command "HDD 2tb"
# Any other mirror setting (DRYRUN, MAX_DELETE, ...) is passed through.

set -u

DRIVE_A=${DRIVE_A:-"SSDport CH1"}
DRIVE_B=${DRIVE_B:-"HDD 2tb"}
DRIVE_C=${DRIVE_C:-"AZ"}
SUBFOLDER=${SUBFOLDER:-"34"}
VOLUMES_ROOT=${VOLUMES_ROOT:-/Volumes}
ALLOW_FAKE_VOLUMES=${ALLOW_FAKE_VOLUMES:-0}
PLATFORM_NAME=${PLATFORM_NAME:-$(uname -s)}
ASSUME_YES=${ASSUME_YES:-0}
PAUSE_AT_END=${PAUSE_AT_END:-1}
SOURCE_CHOICE=${SOURCE_CHOICE:-${1:-}}

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
MIRROR_SCRIPT="$SCRIPT_DIR/mirror_external_drives.command"

pause_if_interactive() {
  if [ "$PAUSE_AT_END" = "1" ] && [ -t 0 ]; then
    printf '\nPress Return to close... '
    read -r _
  fi
}

fail() {
  echo "ERROR: $*" >&2
  pause_if_interactive
  exit 1
}

[ -x "$MIRROR_SCRIPT" ] || fail "Mirror script not found or not executable: $MIRROR_SCRIPT"
if [ "$DRIVE_A" = "$DRIVE_B" ] || [ "$DRIVE_A" = "$DRIVE_C" ] || [ "$DRIVE_B" = "$DRIVE_C" ]; then
  fail "The three drive names must differ: '$DRIVE_A', '$DRIVE_B', '$DRIVE_C'."
fi

# Same mount rule as the mirror script: a real mount point, not a stale folder.
mount_state() {
  local volume="$VOLUMES_ROOT/$1"
  [ -d "$volume" ] || { echo "not mounted"; return; }
  if [ "$ALLOW_FAKE_VOLUMES" = "1" ]; then echo "mounted"; return; fi
  if [ "$PLATFORM_NAME" = "Darwin" ] && /sbin/mount | grep -F " on $volume (" >/dev/null 2>&1; then
    echo "mounted"
  else
    echo "not mounted"
  fi
}

drive_name() {
  case "$1" in
    1) printf '%s' "$DRIVE_A" ;;
    2) printf '%s' "$DRIVE_B" ;;
    3) printf '%s' "$DRIVE_C" ;;
  esac
}

# Accept a menu number or an exact drive name; sets choice to 1, 2 or 3.
resolve_choice() {
  case "$1" in
    1|2|3) choice=$1 ;;
    "$DRIVE_A") choice=1 ;;
    "$DRIVE_B") choice=2 ;;
    "$DRIVE_C") choice=3 ;;
    *) return 1 ;;
  esac
}

show_menu() {
  echo "Drive Mirror: which drive is the SOURCE (the authoritative copy)?"
  echo "The other two drives become mirrors; files that exist only on them are DELETED."
  echo
  local n
  for n in 1 2 3; do
    printf '  %d) %-14s  [%s]\n' "$n" "$(drive_name "$n")" "$(mount_state "$(drive_name "$n")")"
  done
  echo
}

choice=""
if [ -n "$SOURCE_CHOICE" ]; then
  resolve_choice "$SOURCE_CHOICE" || fail "SOURCE_CHOICE must be 1, 2, 3 or one of: '$DRIVE_A', '$DRIVE_B', '$DRIVE_C' (got '$SOURCE_CHOICE')."
  show_menu
elif [ -t 0 ]; then
  show_menu
  while [ -z "$choice" ]; do
    printf 'Enter 1, 2 or 3 (or q to quit): '
    # End of input (no terminal to answer from) must not loop forever.
    read -r answer || { echo; fail "No answer received; set SOURCE_CHOICE=1|2|3 for unattended runs."; }
    case "$answer" in
      q|Q) echo "Cancelled."; exit 0 ;;
    esac
    resolve_choice "$answer" || echo "Please enter 1, 2 or 3."
  done
else
  fail "No source chosen. Set SOURCE_CHOICE=1|2|3 (or pass a drive name) when not running interactively."
fi

source_name=$(drive_name "$choice")
case "$choice" in
  1) target1_name=$DRIVE_B; target2_name=$DRIVE_C ;;
  2) target1_name=$DRIVE_A; target2_name=$DRIVE_C ;;
  3) target1_name=$DRIVE_A; target2_name=$DRIVE_B ;;
esac

echo "SOURCE : $source_name/$SUBFOLDER  [$(mount_state "$source_name")]"
echo "MIRROR : $target1_name/$SUBFOLDER  [$(mount_state "$target1_name")]"
echo "MIRROR : $target2_name/$SUBFOLDER  [$(mount_state "$target2_name")]"
[ "${DRYRUN:-0}" != "1" ] || echo "Mode   : DRYRUN=1 (preview only, nothing is changed)"
echo

if [ "$ASSUME_YES" != "1" ]; then
  [ -t 0 ] || fail "Confirmation needed: set ASSUME_YES=1 when not running interactively."
  printf 'Files only on the mirrors will be deleted. Type YES to start: '
  read -r answer || answer=""
  [ "$answer" = "YES" ] || { echo; echo "Cancelled."; exit 0; }
fi

# The mirror script pauses at the end itself when interactive.
# MIRROR_SELECTED=1 tells the mirror script the choice has been made, so it
# does not ask again.
exec env SOURCE_VOLUME_NAME="$source_name" SOURCE_SUBFOLDER="$SUBFOLDER" \
  TARGET1_VOLUME_NAME="$target1_name" TARGET1_SUBFOLDER="$SUBFOLDER" \
  TARGET2_VOLUME_NAME="$target2_name" TARGET2_SUBFOLDER="$SUBFOLDER" \
  MIRROR_SELECTED=1 "$MIRROR_SCRIPT"
