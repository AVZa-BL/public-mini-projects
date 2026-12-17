#!/bin/bash
# Drive Mirror: rsync-mirror one authoritative folder from an external source
# volume to up to four external target volumes. Designed for macOS's stock rsync
# (openrsync on macOS 15+) and Bash 3.2. Logs go to $LOG_DIR.

set -u

SOURCE_VOLUME_NAME=${SOURCE_VOLUME_NAME:-"AZ"}
SOURCE_SUBFOLDER=${SOURCE_SUBFOLDER:-"34"}
# Up to four targets. An empty volume name means the slot is unused.
TARGET1_VOLUME_NAME=${TARGET1_VOLUME_NAME-"HDD 2tb"}
TARGET1_SUBFOLDER=${TARGET1_SUBFOLDER:-"34"}
TARGET2_VOLUME_NAME=${TARGET2_VOLUME_NAME-"SSDport CH1"}
TARGET2_SUBFOLDER=${TARGET2_SUBFOLDER:-"34"}
TARGET3_VOLUME_NAME=${TARGET3_VOLUME_NAME-""}
TARGET3_SUBFOLDER=${TARGET3_SUBFOLDER:-"34"}
TARGET4_VOLUME_NAME=${TARGET4_VOLUME_NAME-""}
TARGET4_SUBFOLDER=${TARGET4_SUBFOLDER:-"34"}
# Copy to all targets at the same time (1), or one after another (0, kinder to a source on a spinning disk).
PARALLEL_TARGETS=${PARALLEL_TARGETS:-1}
RUN_TMP=""
JOB_PIDS=""
VOLUMES_ROOT=${VOLUMES_ROOT:-/Volumes}
STARTUP_DELAY_SEC=${STARTUP_DELAY_SEC:-8}
MIN_SOURCE_ITEMS=${MIN_SOURCE_ITEMS:-5}
DRYRUN=${DRYRUN:-0}
PAUSE_AT_END=${PAUSE_AT_END:-1}
COPY_APPLE_METADATA_FILES=${COPY_APPLE_METADATA_FILES:-0}
RSYNC_RETRIES=${RSYNC_RETRIES:-2}
RSYNC_RETRY_DELAY_SEC=${RSYNC_RETRY_DELAY_SEC:-2}
MAX_DELETE=${MAX_DELETE:-1000}
LOG_RETENTION_DAYS=${LOG_RETENTION_DAYS:-90}
# After a real sync, record a consecutive version number with the source's
# file count, video count and size one level above the mirrored folder (the
# drive root) on the source and on every drive that received the sync.
VERSION_RECORDS=${VERSION_RECORDS:-1}
VIDEO_EXTENSIONS=${VIDEO_EXTENSIONS:-"mp4 m4v mov mkv avi wmv flv webm mpg mpeg m2ts mts ts 3gp"}
# Logs live next to the script, as requested: ~/Projects/public-mini-projects/mirror
LOG_DIR=${LOG_DIR:-"$HOME/Projects/public-mini-projects/mirror"}
LOCK_DIR=${LOCK_DIR:-"${TMPDIR:-/tmp}/drive-mirror-${UID:-$(id -u)}.lock"}
ALLOW_FAKE_VOLUMES=${ALLOW_FAKE_VOLUMES:-0}
PLATFORM_NAME=${PLATFORM_NAME:-$(uname -s)}
MOUNT_CMD=${MOUNT_CMD:-/sbin/mount}
RSYNC_BIN=${RSYNC_BIN:-rsync}
# Show per-file transfer progress in the log (1) or keep the log compact (0).
SHOW_PROGRESS=${SHOW_PROGRESS:-0}
LOCK_ACQUIRED=0
# Returned by a scan whose deletions exceed MAX_DELETE; never retried.
DELETE_LIMIT_STATUS=100
# Bash 3.2 with `set -u` requires a populated array before `${array[@]}`.
WRITE_PROBE_PATHS=("")
SCAN_OUTPUT_FILE=""
PROGRESS_STATE_FILE=""
# Append mode: an absolute folder (anywhere, not only a drive under /Volumes)
# whose files and subfolders are copied into each target folder only where the
# target does not have them yet. Nothing on a target is overwritten or deleted,
# and no version record is written. Empty means an exact mirror (the default).
APPEND_FROM=${APPEND_FROM:-}
if [ -n "$APPEND_FROM" ]; then
  JOB=append
  JOB_TITLE=Append
  JOB_HEADING=Appending
else
  JOB=mirror
  JOB_TITLE=Mirror
  JOB_HEADING=Mirroring
fi

# Started by hand (a terminal on stdin): ask which of the three drives is the
# source before anything else, through the selector, which then re-runs this
# script with MIRROR_SELECTED=1. Automatic runs use the defaults above.
# ASK_SOURCE=0 skips the question for an interactive run.
ASK_SOURCE=${ASK_SOURCE:-1}
MIRROR_SELECTED=${MIRROR_SELECTED:-0}
if [ -t 0 ] && [ "$ASK_SOURCE" = "1" ] && [ "$MIRROR_SELECTED" != "1" ] && [ -z "$APPEND_FROM" ]; then
  SELECTOR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/select_source_and_mirror.command"
  if [ -x "$SELECTOR" ]; then
    exec env DRIVE_A="$SOURCE_VOLUME_NAME" DRIVE_B="$TARGET1_VOLUME_NAME" \
      DRIVE_C="$TARGET2_VOLUME_NAME" SUBFOLDER="$SOURCE_SUBFOLDER" "$SELECTOR"
  fi
  echo "WARNING: Selector not found next to this script; using the configured defaults." >&2
fi

timestamp=$(date '+%Y-%m-%d_%H-%M-%S')
mkdir -p "$LOG_DIR" || { echo "ERROR: Cannot create log directory: $LOG_DIR" >&2; exit 1; }
LOG_FILE="$LOG_DIR/mirror_$timestamp.log"
exec > >(tee -a "$LOG_FILE") 2>&1

# shellcheck disable=SC2317,SC2329  # Reached indirectly through the EXIT trap cleanup.
pause_if_interactive() {
  if [ "$PAUSE_AT_END" = "1" ] && [ -t 0 ]; then
    printf '\nPress Return to close... '
    read -r _
  fi
}

# shellcheck disable=SC2317,SC2329  # Reached through the EXIT traps.
remove_write_probes() {
  for write_probe_path in "${WRITE_PROBE_PATHS[@]}"; do
    [ -n "$write_probe_path" ] || continue
    rmdir "$write_probe_path" 2>/dev/null || true
  done
}

# A process and everything below it: rsync runs under the job, the pipeline and the pty wrapper.
# shellcheck disable=SC2317,SC2329
process_tree() {
  local child
  echo "$1"
  for child in $(pgrep -P "$1" 2>/dev/null); do
    process_tree "$child"
  done
}

# The tree is listed before anything is signalled, so that nothing is orphaned first. Listing takes time, so a
# copy may start another process meanwhile: each job leads its own process group (set -m below), and the
# group is signalled as well. A job that was just started, but not yet recorded in JOB_PIDS, is still in jobs -p.
# shellcheck disable=SC2317,SC2329
stop_jobs() {
  local pid tree=""
  JOB_PIDS="$JOB_PIDS $(jobs -p)"
  for pid in $JOB_PIDS; do tree="$tree $(process_tree "$pid")"; done
  for pid in $JOB_PIDS; do kill -TERM -- "-$pid" 2>/dev/null; done
  # shellcheck disable=SC2086  # One word per process ID.
  [ -z "$tree" ] || kill -TERM $tree 2>/dev/null
  for pid in $JOB_PIDS; do wait "$pid" 2>/dev/null; done
  JOB_PIDS=""
}

# shellcheck disable=SC2317,SC2329  # Registered below as the EXIT trap handler.
cleanup() {
  trap '' INT HUP TERM   # a second stop must not cut the clean-up short
  stop_jobs
  remove_write_probes
  [ -z "$RUN_TMP" ] || rm -rf "$RUN_TMP"
  if [ "$LOCK_ACQUIRED" = "1" ]; then
    rm -f "$LOCK_DIR/pid"
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
  pause_if_interactive
}

fail() {
  echo "ERROR: $*"
  exit 1
}

# A folder below a volume must be a plain relative path of real names. "." and empty parts ("./", "a/./b", "a//b")
# name another folder than the one written (the whole volume, for "./"), and ".." leaves the folder: any of them
# would let the copy, and its deletions, cover a whole drive. Trailing slashes are harmless and are dropped.
# The work is done in this shell with parameter expansion, never with "$(...)": command substitution would drop a
# trailing newline from the value, and "34<newline>" would be taken for "34".
strip_trailing_slashes() {   # result in REPLY
  REPLY=$1
  while [ "${REPLY%/}" != "$REPLY" ]; do
    REPLY=${REPLY%/}
  done
}

# The folder with links resolved, and one leading slash (bash's pwd keeps "//x" as "//x"). Result in REPLY.
physical_dir() {
  REPLY=$(CDPATH='' cd -P -- "$1" && pwd) || return 1
  REPLY=/${REPLY#"${REPLY%%[!/]*}"}
}

validate_subfolder() {
  case "$1" in
    *[[:cntrl:]]*)
      fail "Unsafe subfolder configuration: a folder name may not contain control characters (such as a line break)."
      ;;
  esac
  strip_trailing_slashes "$1"
  case "$REPLY" in
    "" | . | .. | /* | ./* | ../* | */. | */.. | */./* | */../* | *//*)
      fail "Unsafe subfolder configuration '$1'; a relative folder of real names below the volume is required (no '.', '..' or empty parts)."
      ;;
  esac
}

volume_is_mounted() {
  local volume=$1
  [ -d "$volume" ] || return 1
  if [ "$ALLOW_FAKE_VOLUMES" = "1" ]; then
    return 0
  fi
  [ "$PLATFORM_NAME" = "Darwin" ] || return 1
  # A stale directory under /Volumes is not enough: it must occur in mount output.
  "$MOUNT_CMD" | grep -F " on $volume (" >/dev/null 2>&1
}

# A lock is only honoured while its recorded owner is still a mirror process.
# Checking the command line too guards against a recycled process ID.
lock_owner_is_running() {
  kill -0 "$1" 2>/dev/null || return 1
  ps -p "$1" -o command= 2>/dev/null | grep -q 'mirror_external_drives'
}

acquire_lock() {
  local lock_pid stale_dir

  if mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_ACQUIRED=1
    echo "$$" > "$LOCK_DIR/pid"
    return 0
  fi

  lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  case "$lock_pid" in
    # No recorded owner: another run may be between mkdir and writing its PID.
    ''|*[!0-9]*) return 1 ;;
  esac
  if lock_owner_is_running "$lock_pid"; then
    return 1
  fi

  # Rename rather than delete, so two runs cannot both claim the stale lock.
  stale_dir="$LOCK_DIR.stale.$$"
  mv "$LOCK_DIR" "$stale_dir" 2>/dev/null || return 1
  if [ "$(cat "$stale_dir/pid" 2>/dev/null || true)" != "$lock_pid" ]; then
    # Another run replaced the lock after it was read; hand it back.
    mv "$stale_dir" "$LOCK_DIR" 2>/dev/null || true
    return 1
  fi
  rm -f "$stale_dir/pid"
  rmdir "$stale_dir" 2>/dev/null || true
  echo "WARNING: Removed a stale lock left by process $lock_pid, which is no longer running."

  mkdir "$LOCK_DIR" 2>/dev/null || return 1
  LOCK_ACQUIRED=1
  echo "$$" > "$LOCK_DIR/pid"
}

# rsync exit codes that mean "everything readable was mirrored, some files were not":
#   23 = partial transfer due to error, 24 = partial transfer due to vanished source files.
rsync_status_is_partial() {
  case "$1" in
    23|24) return 0 ;;
    *) return 1 ;;
  esac
}

# Lists directory entries that the file system reports in a listing but that
# cannot be opened afterwards. On macOS 15+ the exFAT driver does this for some
# names containing accented characters (e.g. "Ángel" stored in decomposed form):
# readdir returns the name, but open()/stat() on that exact name gives ENOENT.
# rsync cannot copy such files (it reports "open (2) ... No such file or directory").
scan_unreadable_entries() {
  local root=$1
  find "$root" -exec test -e {} \; -o -print 2>/dev/null
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 129' HUP
trap 'exit 143' TERM

echo "Drive Mirror started at $(date '+%Y-%m-%d %H:%M:%S')"
echo "Log: $LOG_FILE"

case "$STARTUP_DELAY_SEC" in
  ''|*[!0-9]*) fail "STARTUP_DELAY_SEC must be a non-negative integer." ;;
esac
case "$MIN_SOURCE_ITEMS" in
  ''|*[!0-9]*) fail "MIN_SOURCE_ITEMS must be a non-negative integer." ;;
esac
case "$DRYRUN" in
  0|1) ;;
  *) fail "DRYRUN must be 0 or 1." ;;
esac
case "$RSYNC_RETRIES" in
  ''|*[!0-9]*) fail "RSYNC_RETRIES must be a non-negative integer." ;;
esac
case "$RSYNC_RETRY_DELAY_SEC" in
  ''|*[!0-9]*) fail "RSYNC_RETRY_DELAY_SEC must be a non-negative integer." ;;
esac
case "$COPY_APPLE_METADATA_FILES" in
  0|1) ;;
  *) fail "COPY_APPLE_METADATA_FILES must be 0 or 1." ;;
esac
case "$MAX_DELETE" in
  none) ;;
  ''|*[!0-9]*) fail "MAX_DELETE must be a non-negative integer or 'none'." ;;
esac
case "$LOG_RETENTION_DAYS" in
  ''|*[!0-9]*) fail "LOG_RETENTION_DAYS must be a non-negative integer." ;;
esac
case "$PARALLEL_TARGETS" in
  0|1) ;;
  *) fail "PARALLEL_TARGETS must be 0 or 1." ;;
esac
case "$SHOW_PROGRESS" in
  0|1) ;;
  *) fail "SHOW_PROGRESS must be 0 or 1." ;;
esac
case "$VERSION_RECORDS" in
  0|1) ;;
  *) fail "VERSION_RECORDS must be 0 or 1." ;;
esac

if [ "$LOG_RETENTION_DAYS" -gt 0 ]; then
  find "$LOG_DIR" -maxdepth 1 -type f -name 'mirror_*.log' \
    -mtime +"$LOG_RETENTION_DAYS" -exec rm -f {} + 2>/dev/null || true
fi

if ! acquire_lock; then
  fail "Another mirror process is already running (lock: $LOCK_DIR). If no mirror is running, remove that folder manually."
fi

# The delay lets a just-connected drive finish mounting when the script is
# started automatically; a person starting it by hand has already waited.
if [ "$STARTUP_DELAY_SEC" -gt 0 ] && [ -t 0 ]; then
  echo "INFO: Interactive run; the ${STARTUP_DELAY_SEC}s startup delay is skipped."
elif [ "$STARTUP_DELAY_SEC" -gt 0 ]; then
  sleep "$STARTUP_DELAY_SEC"
fi

validate_subfolder "$SOURCE_SUBFOLDER"
# "34/" is "34": with the slashes gone, source and targets can be compared as written (see below).
strip_trailing_slashes "$SOURCE_SUBFOLDER"; SOURCE_SUBFOLDER=$REPLY

source_volume="$VOLUMES_ROOT/$SOURCE_VOLUME_NAME"
source_dir="$source_volume/$SOURCE_SUBFOLDER"

# The used targets, by slot number: target_numbers is " 1 2", the arrays are indexed by that number.
target_numbers=""
target_name=()
target_subfolder=()
target_volume=()
target_dir=()
target_result=()   # not-mounted, failed, ok or partial
for n in 1 2 3 4; do
  name_var="TARGET${n}_VOLUME_NAME"
  subfolder_var="TARGET${n}_SUBFOLDER"
  [ -n "${!name_var}" ] || continue
  validate_subfolder "${!subfolder_var}"
  strip_trailing_slashes "${!subfolder_var}"
  target_numbers="$target_numbers $n"
  target_name[n]=${!name_var}
  target_subfolder[n]=$REPLY
  target_volume[n]="$VOLUMES_ROOT/${!name_var}"
  target_dir[n]="${target_volume[n]}/$REPLY"
  target_result[n]=not-mounted
done

# Two slots naming one folder would copy (and delete) into it twice, at the same time when run in parallel.
# -ef also catches names that differ only in letter case on a case-insensitive drive.
for n in $target_numbers; do
  for m in $target_numbers; do
    [ "$m" -lt "$n" ] || continue
    if [ "${target_dir[m]}" = "${target_dir[n]}" ] || [ "${target_dir[m]}" -ef "${target_dir[n]}" ]; then
      fail "TARGET$m and TARGET$n are the same folder: ${target_dir[n]}"
    fi
  done
done

if [ -n "$APPEND_FROM" ]; then
  case "$APPEND_FROM" in
    *[[:cntrl:]]*) fail "APPEND_FROM may not contain control characters (such as a line break)." ;;
    /*) ;;
    *) fail "APPEND_FROM must be an absolute folder path: $APPEND_FROM" ;;
  esac
  strip_trailing_slashes "$APPEND_FROM"
  [ -n "$REPLY" ] || fail "APPEND_FROM may not be the root folder /."
  source_dir=$REPLY
  [ -d "$source_dir" ] || fail "Source folder does not exist: $source_dir"
  # Appending a folder into a folder inside it would copy the target into itself until the drive is full.
  # Compared after resolving links (/Volumes/Macintosh HD is a link to /), so every spelling of a folder counts.
  physical_dir "$source_dir" || fail "Cannot open the source folder: $source_dir"
  source_real=$REPLY
  [ "$source_real" != / ] || fail "The source folder $source_dir is the whole startup disk (/)."
  for n in $target_numbers; do
    physical_dir "${target_dir[n]}" 2>/dev/null || continue
    case "$REPLY/" in
      "$source_real/"*) fail "The target folder ${target_dir[n]} is inside the source folder $source_dir." ;;
    esac
  done
  echo "INFO: Append mode: copying from $source_dir only the files and folders that each target folder does not have yet; nothing on a target is overwritten or deleted."
else
  for n in $target_numbers; do
    [ "${target_dir[n]}" != "$source_dir" ] || fail "TARGET$n resolves to the source folder."
  done
  volume_is_mounted "$source_volume" || fail "Source volume is not mounted: $source_volume"
fi
[ -d "$source_dir" ] || fail "Source folder does not exist: $source_dir"

# With the default policy the copy leaves AppleDouble files and .DS_Store out (see the rsync flags below), so
# they are not source content: a source that holds nothing else is empty, and must not wipe the targets.
# MIN_SOURCE_ITEMS guards the deletions, so an append, which deletes nothing, takes any source.
if [ -z "$APPEND_FROM" ]; then
  if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
    source_items=$(find "$source_dir" -mindepth 1 -maxdepth 1 ! -name '._*' ! -name '.DS_Store' -print | wc -l | tr -d ' ')
    source_items_note=" (not counting ._* and .DS_Store files)"
  else
    source_items=$(find "$source_dir" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')
    source_items_note=""
  fi
  [ "$source_items" -ge "$MIN_SOURCE_ITEMS" ] || fail "Source has only $source_items top-level item(s)$source_items_note; minimum is $MIN_SOURCE_ITEMS."
fi
command -v "$RSYNC_BIN" >/dev/null 2>&1 || fail "rsync was not found: $RSYNC_BIN"
echo "INFO: rsync: $(command -v "$RSYNC_BIN") ($("$RSYNC_BIN" --version 2>&1 | head -n 1))"

echo "INFO: Scanning source for entries that are listed but cannot be opened..."
source_unreadable=$(scan_unreadable_entries "$source_dir")
if [ -n "$source_unreadable" ]; then
  source_unreadable_count=$(printf '%s\n' "$source_unreadable" | wc -l | tr -d ' ')
  echo "WARNING: $source_unreadable_count source entr(y/ies) cannot be opened by macOS and will be SKIPPED by rsync:"
  printf '%s\n' "$source_unreadable" | sed 's/^/WARNING:   /'
  echo "WARNING: This is a file-system/driver issue (typically exFAT + accented file names), not an rsync problem."
  echo "WARNING: Any existing copy of these files on the target is left untouched."
else
  source_unreadable_count=0
  echo "INFO: All source entries are readable."
fi

rsync_help=$("$RSYNC_BIN" --help 2>&1 || true)
if [ -n "$APPEND_FROM" ]; then
  # --ignore-existing skips every path the target already has, whatever its size or date. An rsync that lacks
  # it, or ignores it, would update changed files, so it is first tried on a scratch file of a different size:
  # unless that file is left exactly as it was, no append runs.
  append_probe=$(mktemp -d "${TMPDIR:-/tmp}/drive-mirror-append-probe.XXXXXX") ||
    fail "Cannot create a temporary folder to check rsync's --ignore-existing."
  mkdir "$append_probe/from" "$append_probe/to"
  printf 'newer and longer\n' > "$append_probe/from/probe"
  printf 'kept\n' > "$append_probe/to/probe"
  "$RSYNC_BIN" -a --ignore-existing "$append_probe/from/" "$append_probe/to/" > /dev/null 2>&1
  probe_status=$?
  probe_content=$(cat "$append_probe/to/probe" 2>/dev/null)
  rm -rf "$append_probe"
  if [ "$probe_status" -ne 0 ] || [ "$probe_content" != "kept" ]; then
    fail "This rsync ($RSYNC_BIN) does not leave existing files alone with --ignore-existing (status $probe_status), so it cannot append safely. Install GNU rsync (brew install rsync) and set RSYNC_BIN."
  fi
  rsync_flags=(-a --ignore-existing --stats)
else
  rsync_flags=(-a --delete-after --stats)
fi
[ "$SHOW_PROGRESS" = "0" ] || rsync_flags+=(--progress)
if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
  # AppleDouble files are transient metadata proxies. Finder can remove one
  # between rsync's scan and transfer, producing ENOENT/unexpected-EOF errors.
  # They are excluded on both sides, so rsync neither copies nor deletes them;
  # purge_sidecars removes them from the target after the transfer instead.
  # (On a Mac, macOS creates one per file on an exFAT target *during* a real
  # transfer, which the dry-run scan can never see: with --delete-excluded they
  # all counted against rsync's --max-delete backstop and forced a retry.)
  rsync_flags+=('--exclude=._*' --exclude=.DS_Store)
else
  echo "$rsync_help" | grep -q -- '--extended-attributes' && rsync_flags+=(--extended-attributes)
fi
echo "$rsync_help" | grep -q -- '--itemize-changes' && rsync_flags+=(--itemize-changes)
echo "$rsync_help" | grep -q -- '--human-readable' && rsync_flags+=(--human-readable)

# Live progress needs rsync's output line by line. GNU rsync 3.1+ offers
# --outbuf=L for that. Apple's openrsync writes through stdio and never
# flushes, so into a pipe its lines arrive in 4 KB blocks; running the
# transfer inside a pseudo-terminal with script(1) makes them arrive at once
# (script exits with rsync's status, and with stdin from /dev/null it leaves
# the real terminal alone).
transfer_prefix=()
if echo "$rsync_help" | grep -q -- '--outbuf'; then
  rsync_flags+=(--outbuf=L)
elif [ "$PLATFORM_NAME" = "Darwin" ] && command -v script >/dev/null 2>&1; then
  transfer_prefix=(script -q /dev/null)
else
  echo "INFO: This rsync buffers its output; progress lines may arrive in batches."
fi

# rsync lists every item it copies or deletes: itemized (">f+++++++++ path",
# "*deleting   path") when it supports that, otherwise as bare paths with
# --verbose ("path", "deleting path"). The format decides how output is read.
rsync_itemized=0
case " ${rsync_flags[*]} " in
  *" --itemize-changes "*) rsync_itemized=1 ;;
esac
# The scan must list deletions so they can be counted.
scan_flags=(--dry-run)
[ "$rsync_itemized" = "1" ] || scan_flags+=(--verbose)
# Hard backstop in the real transfer, in case the source changes after the scan:
# --max-delete is added per attempt (see run_rsync_attempt). rsync only ever
# deletes real files (sidecars are excluded, see above), so the backstop is
# MAX_DELETE plus whatever sidecar deletions the scan still listed (normally
# none). MAX_DELETE=0 cannot use --max-delete=0, which rsync before 3.0 read
# as "no limit"; instead the transfer runs without any delete option, so no
# rsync version can delete.
transfer_flags=()
max_delete_backstop=0
if [ -n "$APPEND_FROM" ]; then
  # No delete option at all: an append cannot delete, so no backstop is needed.
  transfer_flags=("${rsync_flags[@]}")
elif [ "$MAX_DELETE" = "0" ]; then
  for flag in "${rsync_flags[@]}"; do
    case "$flag" in
      --delete-after) ;;
      *) transfer_flags+=("$flag") ;;
    esac
  done
else
  transfer_flags=("${rsync_flags[@]}")
  if [ "$MAX_DELETE" != "none" ] && echo "$rsync_help" | grep -q -- '--max-delete'; then
    max_delete_backstop=1
  fi
fi
# The transfer must name each file it copies so progress can be reported.
[ "$rsync_itemized" = "1" ] || transfer_flags+=(--verbose)
if [ "$MAX_DELETE" = "none" ] && [ -z "$APPEND_FROM" ]; then
  echo "WARNING: MAX_DELETE=none; target deletions are not limited."
fi
echo "INFO: rsync flags: ${rsync_flags[*]}"

# File sizes: GNU stat (Linux, Homebrew coreutils) or BSD stat (macOS).
if stat -c %s / >/dev/null 2>&1; then
  stat_size_flags=(-c %s)
else
  stat_size_flags=(-f %z)
fi
file_size() {
  stat "${stat_size_flags[@]}" "$1" 2>/dev/null || echo 0
}

# Decimal units (1 GB = 1000^3 bytes), as Finder and rsync --stats use.
human_bytes() {
  local b=$1
  if [ "$b" -ge 1000000000 ]; then
    printf '%d.%d GB' $((b / 1000000000)) $((b % 1000000000 / 100000000))
  elif [ "$b" -ge 1000000 ]; then
    printf '%d.%d MB' $((b / 1000000)) $((b % 1000000 / 100000))
  else
    printf '%d KB' $(((b + 999) / 1000))
  fi
}

human_duration() {
  local s=$1
  if [ "$s" -ge 3600 ]; then
    printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then
    printf '%dm %02ds' $((s / 60)) $((s % 60))
  else
    printf '%ds' "$s"
  fi
}

# Lines worth hiding from the screen and the log: deletions of Apple metadata
# sidecars (never content; with the default policy hundreds accumulate on an
# exFAT target) and directory attribute-only updates. Both are still written
# to the scan file so the deletion counts stay exact. Returns 0 to hide.
line_is_noise() {
  case "$1" in
    '.d'*' '*) return 0 ;;
  esac
  if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
    case "$1" in
      '*deleting '*/._*|'*deleting '*/.DS_Store|'deleting '*/._*|'deleting '*/.DS_Store) return 0 ;;
      '*deleting '._*|'*deleting '.DS_Store|'deleting '._*|'deleting '.DS_Store) return 0 ;;
    esac
    case "$1" in
      '*deleting'*' ._'*|'*deleting'*' .DS_Store') return 0 ;;
    esac
  fi
  return 1
}

# rsync's per-file error lines: "rsync(PID): error: PATH: ..." (openrsync) or
# "rsync: ... PATH ..." (GNU rsync). The generic closing lines ("rsync error:
# some files/attrs were not transferred", "rsync warning: some files
# vanished") name no file and are not counted.
line_is_rsync_error() {
  case "$1" in
    'rsync('*'): error:'*|'rsync: '*) return 0 ;;
    *) return 1 ;;
  esac
}

# True when an rsync error line names one of the source entries the pre-scan
# already found unopenable.
error_names_known_unreadable() {
  local line=$1 path
  [ -n "$source_unreadable" ] || return 1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$line" in
      *"$path"*) return 0 ;;
    esac
  done <<UNREADABLE_LIST
$source_unreadable
UNREADABLE_LIST
  return 1
}

# Passes lines through, hiding noise and reporting how much was hidden.
filter_noise() {
  local line hidden=0
  while IFS= read -r line; do
    if line_is_noise "$line"; then
      hidden=$((hidden + 1))
    else
      printf '%s\n' "$line"
    fi
  done
  [ "$hidden" -eq 0 ] || echo "INFO: $hidden line(s) not shown (Apple metadata deletions and directory timestamp updates)."
}

# Sets transfer_path when an rsync output line announces a regular source file
# being copied, and returns 1 otherwise. Itemized output marks copies with a
# ">f" change summary; everything else there (deletions, directories,
# attribute-only updates, headers, statistics) is skipped. Verbose-only output
# is never read as a change summary: a bare path counts when it names a
# regular source file, which skips deletion notices and statistics while
# still counting files really named like "deleting x.mp4" or "hdr clip.mp4".
line_transfer_path() {
  local line=$1
  if [ "$rsync_itemized" = "1" ]; then
    case "$line" in
      '>f'*' '*|'<f'*' '*) transfer_path=${line#* } ;;
      *) return 1 ;;
    esac
  else
    [ -n "$line" ] || return 1
    transfer_path=$line
  fi
  # rsync prints some non-ASCII bytes as \#ooo octal escapes: GNU rsync all of
  # them outside a UTF-8 locale, openrsync parts of multi-byte characters even
  # in one (a raw byte followed by "\#200\#231" is typical). Decode them
  # byte-wise: in a UTF-8 locale, macOS sed rejects such lines outright.
  case "$transfer_path" in
    *'\#'[0-7][0-7][0-7]*)
      transfer_path=$(printf '%s' "$transfer_path" |
        LC_ALL=C sed 's/\\#\([0-7][0-7][0-7]\)/\\0\1/g')
      transfer_path=$(printf '%b' "$transfer_path") ;;
  esac
  [ -f "$source_dir/$transfer_path" ]
}

# Counts the files and bytes a scan says will be copied into plan_files and
# plan_bytes; the real transfer measures its progress against them.
plan_files=0
plan_bytes=0
measure_plan() {
  local line
  plan_files=0
  plan_bytes=0
  while IFS= read -r line; do
    line_transfer_path "$line" || continue
    plan_files=$((plan_files + 1))
    plan_bytes=$((plan_bytes + $(file_size "$source_dir/$transfer_path")))
  done < "$1"
}

# Passes rsync output through, prefixing each file rsync starts copying with
# the overall progress. rsync names a file as it starts copying it, so a file
# counts as done only once the next one starts; the percentage and ETA cover
# the files done so far (by size, since videos vary). The counts are left in
# PROGRESS_STATE_FILE for report_transfer_summary, which knows rsync's status.
report_transfer_progress() {
  local line pct eta elapsed
  local started=0
  local hidden=0
  local unexplained_errors=0
  local done_bytes=0
  local current_bytes=0
  local start=$SECONDS
  while IFS= read -r line; do
    # A pseudo-terminal ends lines with CR LF.
    line=${line%$'\r'}
    if line_is_noise "$line"; then
      hidden=$((hidden + 1))
      continue
    fi
    if line_is_rsync_error "$line" && ! error_names_known_unreadable "$line"; then
      unexplained_errors=$((unexplained_errors + 1))
    fi
    if line_transfer_path "$line"; then
      done_bytes=$((done_bytes + current_bytes))
      current_bytes=$(file_size "$source_dir/$transfer_path")
      started=$((started + 1))
      if [ "$plan_bytes" -gt 0 ]; then
        pct=$((done_bytes * 100 / plan_bytes))
      elif [ "$plan_files" -gt 0 ]; then
        pct=$(((started - 1) * 100 / plan_files))
      else
        pct=0
      fi
      [ "$pct" -le 100 ] || pct=100
      elapsed=$((SECONDS - start))
      if [ "$done_bytes" -gt 0 ] && [ "$elapsed" -gt 0 ] && [ "$plan_bytes" -gt "$done_bytes" ]; then
        eta=$(human_duration $(((plan_bytes - done_bytes) * elapsed / done_bytes)))
      else
        eta="--"
      fi
      printf '[%3d%% | %d/%d | %s/%s | ETA %s] %s\n' "$pct" "$started" "$plan_files" \
        "$(human_bytes "$done_bytes")" "$(human_bytes "$plan_bytes")" "$eta" "$line"
    else
      printf '%s\n' "$line"
    fi
  done
  [ "$hidden" -eq 0 ] || echo "INFO: $hidden line(s) not shown (Apple metadata deletions and directory timestamp updates)."
  printf '%s %s %s %s %s\n' "$started" "$done_bytes" "$current_bytes" "$((SECONDS - start))" \
    "$unexplained_errors" > "$PROGRESS_STATE_FILE"
}

# Reports what a transfer achieved. Files are claimed as copied only when rsync
# finished without errors; after a failure, a file it had started (it names
# each one before copying it) may be incomplete.
report_transfer_summary() {
  local label=$1
  local status=$2
  local started=0
  local done_bytes=0
  local current_bytes=0
  local elapsed=0
  local unexplained_errors=0
  if [ -s "$PROGRESS_STATE_FILE" ]; then
    read -r started done_bytes current_bytes elapsed unexplained_errors < "$PROGRESS_STATE_FILE"
  fi
  if [ "$status" -eq 0 ]; then
    echo "PROGRESS: $label copied $started of $plan_files planned file(s), $(human_bytes $((done_bytes + current_bytes))) in $(human_duration "$elapsed")."
  elif rsync_status_is_partial "$status" && [ "$source_unreadable_count" -gt 0 ] &&
    [ "$started" -eq "$plan_files" ] && [ "${unexplained_errors:-0}" -eq 0 ]; then
    # Every planned file was started and every rsync error line names one of
    # the known unopenable source entries: say so instead of sounding alarming.
    # Any other error keeps the "incomplete" wording below.
    echo "PROGRESS: $label copied $started of $plan_files planned file(s), $(human_bytes $((done_bytes + current_bytes))) in $(human_duration "$elapsed"); $source_unreadable_count known unreadable source file(s) skipped (rsync status $status)."
  else
    echo "PROGRESS: $label incomplete: rsync exited with status $status after starting $started of $plan_files planned file(s); files named in the rsync messages above may not be fully copied."
  fi
}

attempted=0
succeeded=0
partial=0
failed=0

probe_destination_writable() {
  local label=$1
  local destination=$2
  local write_probe_path

  [ "$DRYRUN" = "0" ] || return 0

  if write_probe_path=$(mktemp -d "$destination/.drive-mirror-write-test.XXXXXX"); then
    WRITE_PROBE_PATHS[${#WRITE_PROBE_PATHS[@]}]=$write_probe_path
  else
    echo "ERROR: $label is not writable: $destination"
    return 1
  fi

  if ! rmdir "$write_probe_path"; then
    echo "ERROR: $label cannot remove its write probe: $write_probe_path"
    return 1
  fi
  return 0
}

# Dry-run scan that shows its output live and refuses a deletion count above
# MAX_DELETE. Any sidecar deletion rsync still lists is counted separately. A
# partial scan (23/24) is still counted: unreadable source files are exactly
# when an unexpected mass deletion must be caught. Returns the scan status.
scan_target() {
  local label=$1
  local destination=$2
  local scan_status deletions

  "$RSYNC_BIN" "${rsync_flags[@]}" "${scan_flags[@]}" "$source_dir/" "$destination/" |
    tee "$SCAN_OUTPUT_FILE" | filter_noise
  scan_status=${PIPESTATUS[0]}
  if [ "$scan_status" -ne 0 ] && ! rsync_status_is_partial "$scan_status"; then
    return "$scan_status"
  fi

  deletions=$(LC_ALL=C grep -c -E '^[*]?deleting ' "$SCAN_OUTPUT_FILE")
  # Apple metadata sidecars (._* and .DS_Store) are never user content. With
  # the default policy they are excluded on both sides, so rsync should list
  # none; any it does list is kept out of MAX_DELETE (only real files count)
  # and purge_sidecars removes them after the transfer.
  metadata_deletions=0  # global: the transfer's --max-delete backstop adds it
  if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
    metadata_deletions=$(LC_ALL=C grep -E '^[*]?deleting ' "$SCAN_OUTPUT_FILE" |
      LC_ALL=C grep -c -E '(/|^[*]?deleting +)(\._[^/]*|\.DS_Store)$')
    deletions=$((deletions - metadata_deletions))
  fi
  if [ "$metadata_deletions" -gt 0 ]; then
    echo "INFO: $label scan found $deletions target deletion(s) of real files and $metadata_deletions Apple metadata sidecar(s), which do not count toward MAX_DELETE."
  else
    echo "INFO: $label scan found $deletions target deletion(s) of real files."
  fi
  measure_plan "$SCAN_OUTPUT_FILE"
  echo "INFO: $label plan: $plan_files file(s), $(human_bytes "$plan_bytes") to copy; $deletions deletion(s)."
  if [ "$MAX_DELETE" != "none" ] && [ "$deletions" -gt "$MAX_DELETE" ]; then
    echo "ERROR: $label would delete $deletions item(s), more than MAX_DELETE=$MAX_DELETE."
    echo "ERROR: Check that the source is complete. If these deletions are intended, rerun with a higher limit, e.g. MAX_DELETE=$deletions."
    return "$DELETE_LIMIT_STATUS"
  fi
  return "$scan_status"
}

# Runs one mirror attempt. Return value: rsync's exit status of the real run
# (0 = clean, 23/24 = partial, DELETE_LIMIT_STATUS = refused, other = failure).
run_rsync_attempt() {
  local label=$1
  local destination=$2
  local preflight_status=0
  local real_status=0
  local backstop_flags
  backstop_flags=()

  if [ "$DRYRUN" = "1" ]; then
    scan_target "$label" "$destination" || real_status=$?
    return "$real_status"
  fi

  echo "INFO: $label preflight scan; no target changes will be made."
  scan_target "$label" "$destination" || preflight_status=$?
  if [ "$preflight_status" -eq 0 ]; then
    :
  elif rsync_status_is_partial "$preflight_status"; then
    echo "WARNING: $label preflight reported status $preflight_status (partial: some source files are unreadable); continuing with the real transfer."
  else
    echo "ERROR: $label preflight failed with status $preflight_status; no target changes were attempted."
    return "$preflight_status"
  fi

  [ "$max_delete_backstop" = "0" ] || backstop_flags=(--max-delete=$((MAX_DELETE + metadata_deletions)))
  purge_sidecars_before_transfer "$label" "$destination"
  echo "INFO: $label real transfer started at $(date '+%Y-%m-%d %H:%M:%S')."
  : > "$PROGRESS_STATE_FILE"
  # "${arr[@]+...}" keeps an empty array safe under `set -u` in Bash 3.2.
  ${transfer_prefix[@]+"${transfer_prefix[@]}"} "$RSYNC_BIN" "${transfer_flags[@]}" \
    ${backstop_flags[@]+"${backstop_flags[@]}"} "$source_dir/" "$destination/" 2>&1 < /dev/null |
    report_transfer_progress
  real_status=${PIPESTATUS[0]}
  report_transfer_summary "$label" "$real_status"
  return "$real_status"
}

# Version-record statistics always exclude Apple metadata sidecars (._* and
# .DS_Store): they are never user content, whatever the copy policy, so
# files, videos and bytes describe the same set.
count_content_files() {
  find "$1" -type f ! -name '._*' ! -name '.DS_Store' 2>/dev/null | wc -l | tr -d ' '
}

# Counts content files whose extension is in VIDEO_EXTENSIONS (any case).
count_video_files() {
  local ext args
  args=()
  for ext in $VIDEO_EXTENSIONS; do
    [ "${#args[@]}" -eq 0 ] || args+=(-o)
    args+=(-iname "*.$ext")
  done
  find "$1" -type f ! -name '._*' \( "${args[@]}" \) 2>/dev/null | wc -l | tr -d ' '
}

# Total bytes of the files count_content_files counts.
sum_content_bytes() {
  find "$1" -type f ! -name '._*' ! -name '.DS_Store' -print0 2>/dev/null |
    xargs -0 stat "${stat_size_flags[@]}" 2>/dev/null | awk '{ s += $1 } END { printf "%d", s }'
}

version_file_of() { printf '%s/%s.mirror-version.txt' "$1" "$2"; }
history_file_of() { printf '%s/%s.mirror-history.log' "$1" "$2"; }

# Prints the version number stored in a version file, or 0.
recorded_version() {
  local value
  value=$(grep '^version=' "$1" 2>/dev/null | head -n 1 | cut -d= -f2)
  case "$value" in
    ''|*[!0-9]*) echo 0 ;;
    *) echo "$value" ;;
  esac
}

# Writes the current record and appends the history line at one drive root.
write_version_record() {
  local root=$1 subfolder=$2 role=$3
  local current history
  current=$(version_file_of "$root" "$subfolder")
  history=$(history_file_of "$root" "$subfolder")
  if ! {
    printf 'version=%s\n' "$mirror_version"
    printf 'date=%s\n' "$version_date"
    printf 'source=%s/%s\n' "$SOURCE_VOLUME_NAME" "$SOURCE_SUBFOLDER"
    printf 'role=%s\n' "$role"
    printf 'files=%s\n' "$version_files"
    printf 'videos=%s\n' "$version_videos"
    printf 'bytes=%s\n' "$version_bytes"
    printf 'size=%s\n' "$(human_bytes "$version_bytes")"
    printf 'mirrors=%s\n' "$version_targets"
  } > "$current" 2>/dev/null; then
    echo "WARNING: Could not write the version record to $current"
    return 1
  fi
  printf '%s\t%s\tsource=%s/%s\tfiles=%s\tvideos=%s\tsize=%s\tmirrors=%s\n' \
    "$mirror_version" "$version_date" "$SOURCE_VOLUME_NAME" "$SOURCE_SUBFOLDER" \
    "$version_files" "$version_videos" "$(human_bytes "$version_bytes")" "$version_targets" \
    >> "$history" 2>/dev/null || echo "WARNING: Could not append to $history"
  echo "INFO: Version $mirror_version recorded at $current"
}

# The next version is one above the highest number held by the source or by
# a target that was mounted for this run, so numbering stays consecutive when
# a different drive becomes the source. A target that is not mounted is not
# consulted: a stale plain folder under /Volumes must not supply a number.
record_mirror_version() {
  local highest=0 v
  local candidates
  candidates=$(recorded_version "$(version_file_of "$source_volume" "$SOURCE_SUBFOLDER")")
  for n in $target_numbers; do
    [ "${target_result[n]}" = "not-mounted" ] ||
      candidates="$candidates $(recorded_version "$(version_file_of "${target_volume[n]}" "${target_subfolder[n]}")")"
  done
  for v in $candidates; do
    [ "$v" -le "$highest" ] || highest=$v
  done
  mirror_version=$((highest + 1))
  version_date=$(date '+%Y-%m-%d %H:%M:%S')
  version_files=$(count_content_files "$source_dir")
  version_videos=$(count_video_files "$source_dir")
  version_bytes=$(sum_content_bytes "$source_dir")
  version_targets=""
  for n in $target_numbers; do
    version_targets="$version_targets${version_targets:+, }${target_name[n]}=${target_result[n]}"
  done
  echo "INFO: Mirror version $mirror_version: $version_videos video(s), $version_files file(s), $(human_bytes "$version_bytes") from $SOURCE_VOLUME_NAME/$SOURCE_SUBFOLDER."
  write_version_record "$source_volume" "$SOURCE_SUBFOLDER" source || true
  for n in $target_numbers; do
    case "${target_result[n]}" in
      ok|partial) write_version_record "${target_volume[n]}" "${target_subfolder[n]}" mirror || true ;;
    esac
  done
}

# A target left with a directory where the source has a file is not a mirror.
target_unmirrored() {
  local label=$1 destination=$2
  failed=$((failed + 1))
  echo "ERROR: $label mirror is incomplete: a target directory stands where the source has a file (see the WARNING above); remove that directory on the target and rerun."
  verify_target "$label" "$destination"
  set_result "$label" failed
}

set_result() {
  target_result[${1#TARGET}]=$2
}

# Apple metadata sidecars are never content: with the default policy rsync
# ignores them on both sides, and this removes every one left on a mirrored
# target after the transfer, without any limit, so neither MAX_DELETE nor
# rsync's --max-delete backstop ever sees them. (macOS creates them on an
# exFAT target during the transfer itself, so there is always something to do.)
# A target-only directory that held nothing but sidecars survives rsync, which
# refuses to delete a non-empty directory (and still exits 0); once the
# sidecars are gone, such directories are removed too. Only directories absent
# from the source are candidates, and rmdir only ever removes an empty one, so
# a directory the source still has, or one with real files, is never touched.
# Sidecar files are purged twice: before the real transfer, so a target-only
# directory that holds nothing but sidecars is empty when rsync wants to delete
# it or replace it with a file of the same name (rsync refuses either on a
# non-empty directory), and after it, for the ones created meanwhile.
purge_sidecar_files() {
  local label=$1 destination=$2 when=$3 removed
  removed=$(find "$destination" -type f \( -name '._*' -o -name '.DS_Store' \) -print 2>/dev/null | wc -l | tr -d ' ')
  [ "$removed" -gt 0 ] || return 0
  find "$destination" -type f \( -name '._*' -o -name '.DS_Store' \) -delete 2>/dev/null
  echo "INFO: $label: removed $removed $when Apple metadata sidecar(s) (never limited)."
}

purge_sidecars_before_transfer() {
  [ "$COPY_APPLE_METADATA_FILES" = "0" ] && [ "$DRYRUN" = "0" ] && [ -z "$APPEND_FROM" ] || return 0
  purge_sidecar_files "$1" "$2" "stale"
}

# After the transfer: purge again, then remove target-only directories that
# the sidecars kept rsync from deleting (rsync exits 0 on "cannot delete
# non-empty directory"). Only a path the source does not have in any form is
# a candidate, and rmdir only ever removes an empty directory, so a directory
# with real files is never touched. A target directory whose source path is
# now a file is a conflict rsync could not resolve (it reports status 23): it
# is kept and reported, and the function returns 1 so the target counts as
# failed rather than as a mirror with warnings.
purge_sidecars() {
  local label=$1 destination=$2 dirs_removed conflicts dir rel
  # An append never deletes anything on a target, sidecars included.
  [ "$COPY_APPLE_METADATA_FILES" = "0" ] && [ "$DRYRUN" = "0" ] && [ -z "$APPEND_FROM" ] || return 0
  purge_sidecar_files "$label" "$destination" "remaining"
  dirs_removed=0
  conflicts=0
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    rel=${dir#"$destination"/}
    if [ -e "$source_dir/$rel" ] || [ -L "$source_dir/$rel" ]; then
      [ -d "$source_dir/$rel" ] && [ ! -L "$source_dir/$rel" ] && continue
      conflicts=$((conflicts + 1))
      echo "WARNING: $label: the source has a file at '$rel' but the target still has a directory there; rsync could not replace it, so that file is NOT mirrored."
      continue
    fi
    rmdir "$dir" 2>/dev/null && dirs_removed=$((dirs_removed + 1))
  done <<DIR_LIST
$(find "$destination" -mindepth 1 -depth -type d 2>/dev/null)
DIR_LIST
  [ "$dirs_removed" -eq 0 ] ||
    echo "INFO: $label: removed $dirs_removed directory(ies) left empty by the sidecars, which rsync could not delete."
  [ "$conflicts" -eq 0 ] || return 1
}

count_regular_files() {
  # Count regular files, ignoring the Apple metadata files that rsync excludes.
  # Extra find tests after the folder narrow the count further.
  local root=$1
  shift
  if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
    find "$root" -type f ! -name '._*' ! -name '.DS_Store' "$@" 2>/dev/null | wc -l | tr -d ' '
  else
    find "$root" -type f "$@" 2>/dev/null | wc -l | tr -d ' '
  fi
}

# Apple's openrsync and rsync 2.6.9 apply --ignore-existing to regular files only: a source folder or link
# REPLACES a target file (or link) of the same name. Lists those target-relative paths, so that such a target is
# refused before rsync runs. (A target folder where the source has a file is skipped by every rsync.)
append_conflicts() {
  local destination=$1 path rel
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rel=${path#"$source_dir"/}
    if [ -L "$path" ]; then
      if [ -e "$destination/$rel" ] || [ -L "$destination/$rel" ]; then printf '%s\n' "$rel"; fi
    elif [ -L "$destination/$rel" ] || { [ -e "$destination/$rel" ] && [ ! -d "$destination/$rel" ]; }; then
      printf '%s\n' "$rel"
    fi
  done <<SOURCE_LIST
$(find "$source_dir" -mindepth 1 \( -type d -o -type l \) 2>/dev/null)
SOURCE_LIST
}

# After an append the target holds more than the source, so counts say nothing: instead every source file must
# now be a file on the target (a folder in its way is kept, and reported here). A file the source lists but
# cannot open (see scan_unreadable_entries) is not copied.
verify_append() {
  local label=$1 destination=$2 file rel total=0 missing=0 ghosts=0 first=""
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    total=$((total + 1))
    rel=${file#"$source_dir"/}
    [ -f "$destination/$rel" ] && continue
    if [ ! -e "$file" ]; then
      ghosts=$((ghosts + 1))
    else
      missing=$((missing + 1))
      [ -n "$first" ] || first=$rel
    fi
  done <<FILE_LIST
$(if [ "$COPY_APPLE_METADATA_FILES" = "0" ]; then
    find "$source_dir" -type f ! -name '._*' ! -name '.DS_Store' 2>/dev/null
  else
    find "$source_dir" -type f 2>/dev/null
  fi)
FILE_LIST
  if [ "$missing" -gt 0 ]; then
    echo "WARNING: $label verification: $missing of $total source file(s) are not on the target, for example '$first'. See the rsync messages above."
  elif [ "$ghosts" -gt 0 ]; then
    echo "INFO: $label verification: all $total source file(s) are on the target except $ghosts known unreadable source file(s)."
  else
    echo "INFO: $label verification: all $total source file(s) are on the target."
  fi
}

verify_target() {
  local label=$1
  local destination=$2
  local src_count dst_count ghost_count=0
  [ "$DRYRUN" = "0" ] || return 0
  if [ -n "$APPEND_FROM" ]; then
    verify_append "$label" "$destination"
    return
  fi
  src_count=$(count_regular_files "$source_dir")
  dst_count=$(count_regular_files "$destination")
  if [ "$source_unreadable_count" -gt 0 ]; then
    # Regular files that are listed but cannot be opened (see
    # scan_unreadable_entries); rsync skips them, so the target lacks them.
    # -exec is an action, so find prints nothing unless -print is explicit.
    ghost_count=$(count_regular_files "$source_dir" ! -exec test -e {} \; -print)
  fi
  echo "INFO: $label verification: $src_count regular file(s) in source, $dst_count in target."
  if [ "$src_count" = "$dst_count" ]; then
    echo "INFO: $label verification: file counts match."
  elif [ "$ghost_count" -gt 0 ] && [ "$((src_count - ghost_count))" = "$dst_count" ]; then
    echo "INFO: $label verification: file counts match except $ghost_count known unreadable source file(s)."
  else
    echo "WARNING: $label verification: file counts differ (source $src_count vs target $dst_count). See the itemized list above for details."
  fi
}

mirror_target() {
  local label=$1
  local volume=$2
  local destination=$3
  local attempt=1
  local max_attempts=$((RSYNC_RETRIES + 1))
  local rsync_status=0
  if ! volume_is_mounted "$volume"; then
    echo "INFO: $label is not mounted; skipping: $volume"
    return
  fi
  attempted=$((attempted + 1))
  if [ ! -d "$destination" ]; then
    echo "ERROR: $label folder does not exist: $destination"
    failed=$((failed + 1))
    set_result "$label" failed
    return
  fi
  if ! probe_destination_writable "$label" "$destination"; then
    failed=$((failed + 1))
    set_result "$label" failed
    return
  fi
  echo "--- $JOB_HEADING to $label: $destination ---"
  if [ -n "$APPEND_FROM" ]; then
    local conflicts
    conflicts=$(append_conflicts "$destination")
    if [ -n "$conflicts" ]; then
      echo "WARNING: $label has $(printf '%s\n' "$conflicts" | wc -l | tr -d ' ') path(s) where the source has a folder or a link of the same name, which rsync would replace:"
      printf '%s\n' "$conflicts" | sed 's/^/WARNING:   /'
      echo "ERROR: $label append refused: rename or move those paths (on the target or in the source folder), then append again; the target was not changed."
      failed=$((failed + 1))
      set_result "$label" failed
      return
    fi
  fi
  while [ "$attempt" -le "$max_attempts" ]; do
    rsync_status=0
    run_rsync_attempt "$label" "$destination" || rsync_status=$?

    if [ "$rsync_status" -eq 0 ]; then
      purge_sidecars "$label" "$destination" || { target_unmirrored "$label" "$destination"; return; }
      succeeded=$((succeeded + 1))
      echo "SUCCESS: $label $JOB completed on attempt $attempt of $max_attempts."
      verify_target "$label" "$destination"
      set_result "$label" ok
      return
    fi

    # A partial result is accepted at once when the source scan already found
    # unopenable entries (a deterministic cause), otherwise only after retries,
    # because 24 is often transient (a file renamed or removed mid-run).
    if rsync_status_is_partial "$rsync_status" &&
      { [ "$source_unreadable_count" -gt 0 ] || [ "$attempt" -eq "$max_attempts" ]; }; then
      purge_sidecars "$label" "$destination" || { target_unmirrored "$label" "$destination"; return; }
      succeeded=$((succeeded + 1))
      partial=$((partial + 1))
      echo "SUCCESS (with warnings): $label $JOB completed on attempt $attempt of $max_attempts; rsync status $rsync_status means some source files could not be read and were skipped (see WARNING lines above)."
      verify_target "$label" "$destination"
      set_result "$label" partial
      return
    fi

    if [ "$rsync_status" -eq "$DELETE_LIMIT_STATUS" ]; then
      # A deletion count is deterministic; retrying cannot change it.
      failed=$((failed + 1))
      echo "ERROR: $label mirror refused by the deletion limit; the target was not changed."
      set_result "$label" failed
      return
    fi

    if [ "$attempt" -lt "$max_attempts" ]; then
      echo "WARNING: $label rsync exited with status $rsync_status on attempt $attempt of $max_attempts; retrying after ${RSYNC_RETRY_DELAY_SEC}s."
      [ "$RSYNC_RETRY_DELAY_SEC" -eq 0 ] || sleep "$RSYNC_RETRY_DELAY_SEC"
    fi
    attempt=$((attempt + 1))
  done

  failed=$((failed + 1))
  set_result "$label" failed
  echo "ERROR: $label $JOB failed after $max_attempts attempt(s); last rsync status was $rsync_status."
}

# The script's own lines name their target and pass unchanged; everything else is marked, so that side-by-side
# copies stay readable. A file name that happens to contain the label is not the script's own line.
prefix_lines() {
  local label=$1 line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      "INFO: $label "*|"WARNING: $label "*|"ERROR: $label "*|"PROGRESS: $label "*|"SUCCESS: $label "*|"SUCCESS (with warnings): $label "*|"--- "*" to $label: "*)
        printf '%s\n' "$line" ;;
      *) printf '%s| %s\n' "$label" "$line" ;;
    esac
  done
}

# One target in its own subshell. The counters are this subshell's copies, all zero at the start.
run_job() {
  local n=$1
  trap remove_write_probes EXIT   # never the parent's: it releases the lock
  SCAN_OUTPUT_FILE="$RUN_TMP/TARGET$n.scan"
  PROGRESS_STATE_FILE="$RUN_TMP/TARGET$n.progress"
  mirror_target "TARGET$n" "${target_volume[n]}" "${target_dir[n]}"
  printf '%s %s %s %s %s\n' "$attempted" "$succeeded" "$partial" "$failed" "${target_result[n]}" \
    > "$RUN_TMP/TARGET$n.result"
}

# A job that left no result counts as an attempted, failed target.
collect_result() {
  local n=$1 job_attempted=1 job_succeeded=0 job_partial=0 job_failed=1 job_result=failed
  if [ -s "$RUN_TMP/TARGET$n.result" ]; then
    read -r job_attempted job_succeeded job_partial job_failed job_result < "$RUN_TMP/TARGET$n.result"
  else
    echo "ERROR: TARGET$n $JOB stopped without reporting a result."
  fi
  attempted=$((attempted + job_attempted))
  succeeded=$((succeeded + job_succeeded))
  partial=$((partial + job_partial))
  failed=$((failed + job_failed))
  target_result[n]=$job_result
}

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drive-mirror-run.XXXXXX") || fail "Cannot create a temporary folder."
mounted=0
for n in $target_numbers; do
  ! volume_is_mounted "${target_volume[n]}" || mounted=$((mounted + 1))
done
# Always wait for a named PID: a bare "wait" would also wait for the log's tee, which never ends first.
# set -m gives every job its own process group; it also stops the shell closing a job's input, so say so.
set -m
for n in $target_numbers; do
  if [ "$PARALLEL_TARGETS" = "1" ] && [ "$mounted" -gt 1 ]; then
    ( run_job "$n" 2>&1 | prefix_lines "TARGET$n" ) < /dev/null &
    JOB_PIDS="$JOB_PIDS $!"
  else
    run_job "$n" < /dev/null &
    JOB_PIDS=$!
    wait "$JOB_PIDS"
    JOB_PIDS=""
  fi
done
for pid in $JOB_PIDS; do wait "$pid"; done
JOB_PIDS=""
set +m
for n in $target_numbers; do collect_result "$n"; done

echo "Drive Mirror finished at $(date '+%Y-%m-%d %H:%M:%S')"
[ "$attempted" -gt 0 ] || fail "No configured target volume is mounted."
if [ "$succeeded" -eq 0 ]; then
  fail "All attempted target ${JOB}s failed ($failed of $attempted)."
fi
# An append is not a mirror: the target holds more than the source, so no version is recorded.
if [ "$VERSION_RECORDS" = "1" ] && [ "$DRYRUN" = "0" ] && [ -z "$APPEND_FROM" ]; then
  record_mirror_version
fi
if [ "$failed" -gt 0 ]; then
  echo "WARNING: $JOB_TITLE completed with warnings: $succeeded succeeded ($partial with skipped files), $failed failed."
elif [ "$partial" -gt 0 ]; then
  echo "SUCCESS (with warnings): All $succeeded attempted target $JOB(s) completed; $partial of them skipped unreadable source file(s) ($source_unreadable_count listed before the transfer)."
else
  echo "SUCCESS: All $succeeded attempted target $JOB(s) completed."
fi
exit 0
