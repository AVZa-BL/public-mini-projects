#!/bin/bash
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SCRIPT_DIR/mirror_external_drives.command"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/drive-mirror-test.XXXXXX") || exit 1
pass=0
CASE=""

# On failure, show the mirror's output of the failing case before cleaning up.
finish() {
  status=$?
  if [ "$status" -ne 0 ] && [ -n "$CASE" ] && [ -f "$CASE/output.log" ]; then
    echo "--- mirror output of failing case $(basename "$CASE") (last 40 lines) ---"
    tail -n 40 "$CASE/output.log"
    echo "--- end of mirror output ---"
  fi
  rm -rf "$TMP_ROOT"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' HUP INT TERM

new_case() {
  name=$1
  CASE="$TMP_ROOT/$name"
  VOLUMES="$CASE/Volumes"
  LOGS="$CASE/logs"
  mkdir -p "$VOLUMES/source/34" "$LOGS"
  printf 'authoritative\n' > "$VOLUMES/source/34/file.txt"
  mkdir -p "$VOLUMES/source/34/nested"
  printf 'nested\n' > "$VOLUMES/source/34/nested/value.txt"
}

run_mirror() {
  env VOLUMES_ROOT="$VOLUMES" SOURCE_VOLUME_NAME=source SOURCE_SUBFOLDER=34 \
    TARGET1_VOLUME_NAME=target1 TARGET1_SUBFOLDER=34 \
    TARGET2_VOLUME_NAME=target2 TARGET2_SUBFOLDER=34 \
    STARTUP_DELAY_SEC=0 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 \
    ALLOW_FAKE_VOLUMES=1 LOG_DIR="$LOGS" LOCK_DIR="$CASE/lock" \
    "$@" "$SCRIPT" > "$CASE/output.log" 2>&1
}

# Alive and not a zombie: kill -0 also succeeds for an exited process that nobody has reaped yet.
still_running() { case "$(ps -o stat= -p "$1" 2>/dev/null)" in ''|*Z*) return 1 ;; esac; }
assert_file() { [ -f "$1" ] || { echo "FAIL: expected file $1"; exit 1; }; }
assert_absent() { [ ! -e "$1" ] || { echo "FAIL: expected absent $1"; exit 1; }; }

new_case exfat_metadata_default
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/recording-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  printf '%s\n' '--extended-attributes --itemize-changes --human-readable'
  exit 0
fi
printf '%s\n' "$*" >> "$RSYNC_TEST_CALLS"
exit 0
EOF
chmod +x "$CASE/recording-rsync"
run_mirror DRYRUN=1 RSYNC_BIN="$CASE/recording-rsync" \
  RSYNC_TEST_CALLS="$CASE/rsync-calls"
grep -Fq -- '--exclude=._*' "$CASE/rsync-calls" || {
  echo "FAIL: default metadata exclusions were not passed to rsync"; exit 1;
}
if grep -Fq -- '--extended-attributes' "$CASE/rsync-calls"; then
  echo "FAIL: default exFAT run requested extended attributes"; exit 1
fi
[ "$(grep -c '^INFO: DRY RUN: no target is changed' "$CASE/output.log")" -eq 2 ] || {
  echo "FAIL: dry-run log did not say DRY RUN twice"; exit 1;
}
awk '/^INFO: DRY RUN/{d=NR} /^SUCCESS/{s=NR} END{exit !(d && s==d+1)}' "$CASE/output.log" || {
  echo "FAIL: DRY RUN line is not directly before the result line"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - exFAT metadata is omitted by default, and a dry run is labelled"

new_case exfat_metadata_opt_in
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/recording-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  printf '%s\n' '--extended-attributes --itemize-changes --human-readable'
  exit 0
fi
printf '%s\n' "$*" >> "$RSYNC_TEST_CALLS"
exit 0
EOF
chmod +x "$CASE/recording-rsync"
run_mirror DRYRUN=1 COPY_APPLE_METADATA_FILES=1 \
  RSYNC_BIN="$CASE/recording-rsync" RSYNC_TEST_CALLS="$CASE/rsync-calls"
grep -Fq -- '--extended-attributes' "$CASE/rsync-calls" || {
  echo "FAIL: metadata opt-in did not request extended attributes"; exit 1;
}
if grep -Fq -- '--exclude=._*' "$CASE/rsync-calls"; then
  echo "FAIL: metadata opt-in still excluded AppleDouble files"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - metadata opt-in enables extended attributes"

new_case target1_only
mkdir -p "$VOLUMES/target1/34"
run_mirror
assert_file "$VOLUMES/target1/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - TARGET1 only"

new_case target2_only
mkdir -p "$VOLUMES/target2/34"
run_mirror
assert_file "$VOLUMES/target2/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - TARGET2 only"

new_case no_targets
if run_mirror; then echo "FAIL: no targets should fail"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - no targets fails safely"

new_case both
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
touch "$VOLUMES/target1/34/extra.txt" "$VOLUMES/target2/34/extra.txt"
touch "$VOLUMES/source/34/._volatile.mp4" "$VOLUMES/source/34/.DS_Store"
touch "$VOLUMES/target1/34/._old.mp4" "$VOLUMES/target2/34/.DS_Store"
run_mirror
assert_file "$VOLUMES/target1/34/file.txt"
assert_file "$VOLUMES/target2/34/file.txt"
assert_absent "$VOLUMES/target1/34/extra.txt"
assert_absent "$VOLUMES/target2/34/extra.txt"
assert_absent "$VOLUMES/target1/34/._volatile.mp4"
assert_absent "$VOLUMES/target1/34/._old.mp4"
assert_absent "$VOLUMES/target2/34/.DS_Store"
if grep -q '^INFO: DRY RUN' "$CASE/output.log"; then
  echo "FAIL: a real run was labelled as a dry run"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - both targets and exact deletion"

new_case apple_metadata_excluded
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/source/34/._volatile.mp4" "$VOLUMES/source/34/.DS_Store"
touch "$VOLUMES/target1/34/._stale.mp4"
run_mirror
assert_absent "$VOLUMES/target1/34/._volatile.mp4"
assert_absent "$VOLUMES/target1/34/.DS_Store"
assert_absent "$VOLUMES/target1/34/._stale.mp4"
pass=$((pass + 1)); echo "ok $pass - transient Apple metadata is excluded"

new_case invalid_metadata_setting
mkdir -p "$VOLUMES/target1/34"
if run_mirror COPY_APPLE_METADATA_FILES=unexpected; then
  echo "FAIL: invalid metadata setting should fail"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - invalid metadata setting is refused"

new_case invalid_dryrun_setting
mkdir -p "$VOLUMES/target1/34"
if run_mirror DRYRUN=unexpected; then
  echo "FAIL: invalid DRYRUN setting should fail"; exit 1
fi
grep -q 'DRYRUN must be 0 or 1' "$CASE/output.log" || {
  echo "FAIL: invalid DRYRUN error was not reported"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - invalid DRYRUN setting is refused"

new_case missing_source
rm -rf "$VOLUMES/source"
mkdir -p "$VOLUMES/target1/34"
if run_mirror; then echo "FAIL: missing source should fail"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - missing source fails safely"

new_case missing_target_folder
mkdir -p "$VOLUMES/target1" "$VOLUMES/target2/34"
run_mirror
assert_file "$VOLUMES/target2/34/file.txt"
grep -q 'completed with warnings' "$CASE/output.log"
pass=$((pass + 1)); echo "ok $pass - one failed target is a warning"

new_case unsafe_root
mkdir -p "$VOLUMES/target1/34"
if run_mirror SOURCE_SUBFOLDER=/; then echo "FAIL: volume-root source should fail"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - volume-root configuration refused"

new_case unsafe_dot_folders
# "." and empty parts make a folder mean something else than it says: "./" is the whole drive, so the deleting copy would
# cover (or empty) all of it. ".." leaves the folder. Every spelling is refused, for the source and for both targets.
mkdir -p "$VOLUMES/target1/34"
printf 'precious\n' > "$VOLUMES/target1/precious.txt"
# (A value that ends in a newline needs $'...': "$(...)" would strip the newline before the script ever saw it.)
for bad in ./ ././ ./34 34/. 34/./nested nested/. a//b //34 34//nested ../34 34/.. 34/../x .. . / // "$(printf 'a\tb')" "$(printf 'a\nb')" $'34\n' $'34\n\n' $'34/\n' $'\n34' $'34\r'; do
  for variable in SOURCE_SUBFOLDER TARGET1_SUBFOLDER TARGET2_SUBFOLDER; do
    if run_mirror "$variable=$bad"; then
      echo "FAIL: $variable='$bad' should be refused"; exit 1
    fi
    grep -q 'Unsafe subfolder configuration' "$CASE/output.log" || {
      echo "FAIL: $variable='$bad' was refused, but not by the subfolder check"; exit 1
    }
  done
done
assert_file "$VOLUMES/target1/precious.txt"
assert_absent "$VOLUMES/target1/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - dot, empty and parent parts in a folder are refused"

new_case trailing_slash_folders
# A trailing slash is harmless and is dropped, so that the checks which compare source and target compare like with like.
mkdir -p "$VOLUMES/target1/34"
run_mirror SOURCE_SUBFOLDER=34/ TARGET1_SUBFOLDER=34// TARGET2_VOLUME_NAME=absent
assert_file "$VOLUMES/target1/34/file.txt"
assert_file "$VOLUMES/target1/34/nested/value.txt"
new_case trailing_slash_alias
if run_mirror SOURCE_SUBFOLDER=34 TARGET1_VOLUME_NAME=source TARGET1_SUBFOLDER=34/ TARGET2_VOLUME_NAME=absent; then
  echo "FAIL: '34/' on the source drive is the source folder and should be refused"; exit 1
fi
grep -q 'TARGET1 resolves to the source folder' "$CASE/output.log" || { echo "FAIL: wrong refusal for a source alias"; exit 1; }
assert_file "$VOLUMES/source/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - trailing slashes are dropped, also when comparing source and target"

new_case concurrent
mkdir -p "$VOLUMES/target1/34" "$CASE/lock"
if run_mirror; then echo "FAIL: concurrent lock should fail"; exit 1; fi
[ -d "$CASE/lock" ] || { echo "FAIL: existing lock was removed"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - concurrent process refused"

new_case source_as_target
if run_mirror TARGET1_VOLUME_NAME=source TARGET2_VOLUME_NAME=absent; then
  echo "FAIL: source-as-target should fail"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - source-as-target refused"

new_case unwritable_target
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
mkdir -p "$CASE/bin"
cat > "$CASE/bin/mktemp" <<'EOF'
#!/bin/bash
template=""
for arg in "$@"; do
  template=$arg
done
case "$template" in
  */target1/34/.drive-mirror-write-test.*) exit 1 ;;
esac
exec /usr/bin/mktemp "$@"
EOF
chmod +x "$CASE/bin/mktemp"
cat > "$CASE/counting-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  exec rsync "$@"
fi
printf '%s\n' "$*" >> "$RSYNC_TEST_CALLS"
exec rsync "$@"
EOF
chmod +x "$CASE/counting-rsync"
run_mirror PATH="$CASE/bin:$PATH" RSYNC_BIN="$CASE/counting-rsync" \
  RSYNC_TEST_CALLS="$CASE/rsync-calls"
assert_absent "$VOLUMES/target1/34/file.txt"
assert_file "$VOLUMES/target2/34/file.txt"
grep -q 'ERROR: TARGET1 is not writable:' "$CASE/output.log" || {
  echo "FAIL: unwritable target was not rejected by the write probe"; exit 1;
}
if grep -Fq "$VOLUMES/target1/34/" "$CASE/rsync-calls"; then
  echo "FAIL: rsync was invoked for an unwritable target"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - unwritable target fails before rsync"

new_case transient_rsync_failure
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/flaky-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  exec rsync "$@"
fi
is_dry_run=0
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && is_dry_run=1
done
# A vanished file (24) during the first real transfer; the retry must succeed.
if [ "$is_dry_run" = "0" ] && [ ! -e "$RSYNC_TEST_MARKER" ]; then
  touch "$RSYNC_TEST_MARKER"
  exit 24
fi
exec rsync "$@"
EOF
chmod +x "$CASE/flaky-rsync"
run_mirror RSYNC_BIN="$CASE/flaky-rsync" RSYNC_RETRIES=1 RSYNC_RETRY_DELAY_SEC=0 \
  RSYNC_TEST_MARKER="$CASE/first-attempt-failed"
assert_file "$VOLUMES/target1/34/file.txt"
[ -e "$CASE/first-attempt-failed" ] || {
  echo "FAIL: transient transfer failure was not exercised"; exit 1;
}
grep -q 'retrying after 0s' "$CASE/output.log" || {
  echo "FAIL: transient transfer failure was not retried"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - transient rsync failure is retried"

new_case permanent_rsync_failure
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/failing-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  exec rsync "$@"
fi
attempts=$(cat "$RSYNC_TEST_COUNTER" 2>/dev/null || printf '0')
printf '%s\n' "$((attempts + 1))" > "$RSYNC_TEST_COUNTER"
exit 12
EOF
chmod +x "$CASE/failing-rsync"
if run_mirror RSYNC_BIN="$CASE/failing-rsync" RSYNC_RETRIES=1 RSYNC_RETRY_DELAY_SEC=0 \
  RSYNC_TEST_COUNTER="$CASE/rsync-attempts"; then
  echo "FAIL: permanent rsync failure should fail"; exit 1
fi
[ "$(cat "$CASE/rsync-attempts")" = "2" ] || {
  echo "FAIL: expected exactly 2 rsync attempts"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - retries stop at configured limit"

new_case source_preflight_failure
mkdir -p "$VOLUMES/target1/34"
printf 'keep me\n' > "$VOLUMES/target1/34/target-only.txt"
cat > "$CASE/preflight-failing-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  exec rsync "$@"
fi
for arg in "$@"; do
  if [ "$arg" = "--dry-run" ]; then
    # 12 = protocol error: not a partial result, so it must block the transfer.
    exit 12
  fi
done
touch "$RSYNC_MUTATION_MARKER"
exit 0
EOF
chmod +x "$CASE/preflight-failing-rsync"
if run_mirror RSYNC_BIN="$CASE/preflight-failing-rsync" RSYNC_RETRIES=0 \
  RSYNC_MUTATION_MARKER="$CASE/mutation-started"; then
  echo "FAIL: failed source preflight should fail the target"; exit 1
fi
assert_file "$VOLUMES/target1/34/target-only.txt"
assert_absent "$CASE/mutation-started"
grep -q 'preflight failed with status 12; no target changes were attempted' \
  "$CASE/output.log" || {
  echo "FAIL: failed preflight did not report its no-change guarantee"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - failed preflight prevents mutations"

new_case dryrun_single_scan
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/counting-dryrun-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version)
  _meta=1 ;; *) _meta=0 ;; esac
if [ "$_meta" = 1 ]; then
  exec rsync "$@"
fi
calls=$(cat "$RSYNC_TEST_COUNTER" 2>/dev/null || printf '0')
printf '%s\n' "$((calls + 1))" > "$RSYNC_TEST_COUNTER"
exit 0
EOF
chmod +x "$CASE/counting-dryrun-rsync"
run_mirror DRYRUN=1 RSYNC_BIN="$CASE/counting-dryrun-rsync" \
  RSYNC_TEST_COUNTER="$CASE/dryrun-calls"
[ "$(cat "$CASE/dryrun-calls")" = "1" ] || {
  echo "FAIL: DRYRUN=1 should invoke rsync exactly once per target"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - explicit dry-run performs one scan"

new_case deletion_limit_blocks_transfer
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2" \
  "$VOLUMES/target1/34/extra3"
if run_mirror MAX_DELETE=2 RSYNC_RETRIES=2 RSYNC_RETRY_DELAY_SEC=0; then
  echo "FAIL: deletions above MAX_DELETE should fail"; exit 1
fi
assert_file "$VOLUMES/target1/34/extra1"
assert_file "$VOLUMES/target1/34/extra3"
assert_absent "$VOLUMES/target1/34/file.txt"
grep -q 'would delete 3 item(s), more than MAX_DELETE=2' "$CASE/output.log" || {
  echo "FAIL: deletion limit was not reported"; exit 1;
}
if grep -q 'retrying' "$CASE/output.log"; then
  echo "FAIL: a deletion-limit refusal must not be retried"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - deletions above MAX_DELETE block the transfer"

new_case deletion_limit_allows_transfer
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2" \
  "$VOLUMES/target1/34/extra3"
run_mirror MAX_DELETE=3 || { echo "FAIL: deletions at MAX_DELETE should succeed"; exit 1; }
assert_file "$VOLUMES/target1/34/file.txt"
assert_absent "$VOLUMES/target1/34/extra3"
pass=$((pass + 1)); echo "ok $pass - deletions within MAX_DELETE proceed"

new_case deletion_limit_dryrun
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2"
if run_mirror DRYRUN=1 MAX_DELETE=1; then
  echo "FAIL: dry-run above MAX_DELETE should exit nonzero"; exit 1
fi
assert_file "$VOLUMES/target1/34/extra2"
pass=$((pass + 1)); echo "ok $pass - dry-run reports deletions above MAX_DELETE"

new_case deletion_limit_disabled
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2"
run_mirror MAX_DELETE=none || { echo "FAIL: MAX_DELETE=none should succeed"; exit 1; }
assert_absent "$VOLUMES/target1/34/extra2"
pass=$((pass + 1)); echo "ok $pass - MAX_DELETE=none disables the limit"

new_case zero_deletion_limit_backstop
mkdir -p "$VOLUMES/target1/34"
printf 'keep\n' > "$VOLUMES/source/34/vanishing.txt"
rsync -a "$VOLUMES/source/34/" "$VOLUMES/target1/34/"
cat > "$CASE/racing-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
is_dry_run=0
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && is_dry_run=1
done
# The source loses a file after the zero-deletion scan, before the transfer.
[ "$is_dry_run" = "1" ] || rm -f "$RSYNC_TEST_VANISHING"
exec rsync "$@"
EOS
chmod +x "$CASE/racing-rsync"
touch "$VOLUMES/target1/34/._vanishing.txt" "$VOLUMES/target1/34/.DS_Store"
run_mirror MAX_DELETE=0 RSYNC_BIN="$CASE/racing-rsync" \
  RSYNC_TEST_VANISHING="$VOLUMES/source/34/vanishing.txt" || {
  echo "FAIL: zero-deletion run should succeed"; exit 1;
}
assert_absent "$VOLUMES/source/34/vanishing.txt"
assert_file "$VOLUMES/target1/34/vanishing.txt"
# Sidecars are cleaned even when real deletions are forbidden.
assert_absent "$VOLUMES/target1/34/._vanishing.txt"
assert_absent "$VOLUMES/target1/34/.DS_Store"
grep -q 'removed 2 stale Apple metadata sidecar(s)' "$CASE/output.log" || {
  echo "FAIL: sidecars should be purged without limit even with MAX_DELETE=0"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - MAX_DELETE=0 forbids deletions in the real transfer"

new_case invalid_max_delete
mkdir -p "$VOLUMES/target1/34"
if run_mirror MAX_DELETE=lots; then echo "FAIL: invalid MAX_DELETE should fail"; exit 1; fi
grep -q "MAX_DELETE must be a non-negative integer or 'none'" "$CASE/output.log" || {
  echo "FAIL: invalid MAX_DELETE error was not reported"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - invalid MAX_DELETE is refused"

new_case stale_lock
mkdir -p "$VOLUMES/target1/34" "$CASE/lock"
sh -c 'exit 0' &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" > "$CASE/lock/pid"
run_mirror || { echo "FAIL: a stale lock should be replaced"; exit 1; }
assert_file "$VOLUMES/target1/34/file.txt"
assert_absent "$CASE/lock"
grep -q 'Removed a stale lock' "$CASE/output.log" || {
  echo "FAIL: stale lock removal was not reported"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - stale lock from a dead process is replaced"

new_case recycled_lock_pid
mkdir -p "$VOLUMES/target1/34" "$CASE/lock"
sleep 30 &
unrelated_pid=$!
# Until the forked child has replaced itself with sleep, its command line is
# still this test script's, which the mirror would take for a live mirror.
for _ in $(seq 1 50); do
  ps -p "$unrelated_pid" -o command= 2>/dev/null | grep -q '^sleep' && break
  sleep 0.1
done
ps -p "$unrelated_pid" -o command= 2>/dev/null | grep -q '^sleep' || {
  echo "FAIL: background sleep did not start"; exit 1;
}
printf '%s\n' "$unrelated_pid" > "$CASE/lock/pid"
run_mirror
recycled_status=$?
kill "$unrelated_pid" 2>/dev/null; wait "$unrelated_pid" 2>/dev/null
[ "$recycled_status" -eq 0 ] || {
  echo "FAIL: a lock whose PID now belongs to another program is stale"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - lock PID reused by another program is stale"

new_case live_lock
mkdir -p "$VOLUMES/target1/34" "$CASE/lock"
printf '#!/bin/bash\nsleep 30\n' > "$CASE/mirror_external_drives_holder.sh"
chmod +x "$CASE/mirror_external_drives_holder.sh"
"$CASE/mirror_external_drives_holder.sh" &
holder_pid=$!
printf '%s\n' "$holder_pid" > "$CASE/lock/pid"
if run_mirror; then live_status=0; else live_status=$?; fi
kill "$holder_pid" 2>/dev/null; wait "$holder_pid" 2>/dev/null
[ "$live_status" -ne 0 ] || { echo "FAIL: a live mirror lock should be honoured"; exit 1; }
[ -f "$CASE/lock/pid" ] || { echo "FAIL: a live lock was removed"; exit 1; }
assert_absent "$VOLUMES/target1/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - lock held by a running mirror is honoured"

new_case partial_known_unreadable
mkdir -p "$VOLUMES/target1/34"
ln -s "$CASE/does-not-exist" "$VOLUMES/source/34/ghost-entry"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
calls=$(cat "$RSYNC_TEST_COUNTER" 2>/dev/null || printf '0')
printf '%s\n' "$((calls + 1))" > "$RSYNC_TEST_COUNTER"
rsync "$@"
exit 23
EOS
chmod +x "$CASE/partial-rsync"
run_mirror RSYNC_BIN="$CASE/partial-rsync" RSYNC_RETRIES=2 RSYNC_RETRY_DELAY_SEC=0 \
  RSYNC_TEST_COUNTER="$CASE/rsync-calls" || {
  echo "FAIL: partial transfer with known unreadable entries should succeed"; exit 1;
}
assert_file "$VOLUMES/target1/34/file.txt"
[ "$(cat "$CASE/rsync-calls")" = "2" ] || {
  echo "FAIL: known unreadable entries should give one scan + one transfer, no retry"; exit 1;
}
grep -q 'cannot be opened by macOS' "$CASE/output.log" || {
  echo "FAIL: unreadable source entry was not reported"; exit 1;
}
grep -q 'SUCCESS (with warnings)' "$CASE/output.log" || {
  echo "FAIL: partial result was not reported as a warning"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 2 of 2 planned file(s).*1 known unreadable source file(s) skipped (rsync status 23)' "$CASE/output.log" || {
  echo "FAIL: known unreadable entries should be summarised as skipped, not as incomplete"; exit 1;
}
if grep -q 'PROGRESS: TARGET1 incomplete' "$CASE/output.log"; then
  echo "FAIL: a partial result explained by known unreadable entries must not read as incomplete"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - partial result with known unreadable entries is accepted"

# An exFAT ghost is a regular file in the listing that cannot be opened. Fake
# one: a `test` shim (found by find -exec through PATH) fails for it, and rsync
# leaves it out, so the target ends up with one file fewer than the source.
new_case verification_explains_ghost
mkdir -p "$VOLUMES/target1/34" "$CASE/bin"
printf 'ghost\n' > "$VOLUMES/source/34/ghost.mp4"
cat > "$CASE/bin/test" <<'EOS'
#!/bin/bash
case "${2:-}" in *ghost.mp4) exit 1 ;; esac
exec /bin/test "$@"
EOS
cat > "$CASE/ghost-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
exec rsync --exclude=ghost.mp4 "$@"
EOS
chmod +x "$CASE/bin/test" "$CASE/ghost-rsync"
run_mirror PATH="$CASE/bin:$PATH" RSYNC_BIN="$CASE/ghost-rsync" || {
  echo "FAIL: mirror with an explained ghost file should succeed"; exit 1;
}
grep -q 'TARGET1 verification: file counts match except 1 known unreadable source file(s)' "$CASE/output.log" || {
  echo "FAIL: the count gap should be explained by the known unreadable file"; exit 1;
}
if grep -q 'file counts differ' "$CASE/output.log"; then
  echo "FAIL: an explained gap must not be reported as a difference"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - verification explains a gap made only of known unreadable files"

new_case partial_unknown_cause
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
rsync "$@"
exit 24
EOS
chmod +x "$CASE/partial-rsync"
run_mirror RSYNC_BIN="$CASE/partial-rsync" RSYNC_RETRIES=1 RSYNC_RETRY_DELAY_SEC=0 || {
  echo "FAIL: persistent partial result should succeed after retries"; exit 1;
}
grep -q 'retrying after 0s' "$CASE/output.log" || {
  echo "FAIL: partial result without a known cause should be retried"; exit 1;
}
grep -q 'completed on attempt 2 of 2; rsync status 24' "$CASE/output.log" || {
  echo "FAIL: persistent partial result should be accepted on the last attempt"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - partial result without known cause is retried, then accepted"

new_case partial_with_unrelated_error_stays_incomplete
mkdir -p "$VOLUMES/target1/34"
ln -s "$CASE/does-not-exist" "$VOLUMES/source/34/ghost-entry"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && { rsync "$@"; exit 23; }
done
rsync "$@"
# An error unrelated to the known ghost entry, after the last planned file.
echo 'rsync: [sender] read errors mapping "/somewhere/else/other video.mp4": Input/output error (5)'
exit 23
EOS
chmod +x "$CASE/partial-rsync"
run_mirror RSYNC_BIN="$CASE/partial-rsync" RSYNC_RETRIES=0
grep -q 'PROGRESS: TARGET1 incomplete: rsync exited with status 23' "$CASE/output.log" || {
  echo "FAIL: a partial result with an unrelated rsync error must read as incomplete"; exit 1;
}
if grep -q 'known unreadable source file(s) skipped' "$CASE/output.log"; then
  echo "FAIL: an unrelated error must not be attributed to the known unreadable entries"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - partial result with an unrelated error stays incomplete"

new_case partial_error_naming_ghost_is_skipped
mkdir -p "$VOLUMES/target1/34"
ln -s "$CASE/does-not-exist" "$VOLUMES/source/34/ghost entry.mp4"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && { rsync "$@"; exit 23; }
done
rsync "$@"
# The same error openrsync prints for the ghost entry.
echo "rsync(123): error: $RSYNC_TEST_GHOST: open (2) in /Users/x: No such file or directory"
exit 23
EOS
chmod +x "$CASE/partial-rsync"
run_mirror RSYNC_BIN="$CASE/partial-rsync" RSYNC_RETRIES=0 \
  RSYNC_TEST_GHOST="$VOLUMES/source/34/ghost entry.mp4" || {
  echo "FAIL: partial result explained by the ghost entry should succeed"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 2 of 2 planned file(s).*1 known unreadable source file(s) skipped' "$CASE/output.log" || {
  echo "FAIL: an error naming the known ghost entry should be summarised as skipped"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - partial result whose only error names the ghost entry reads as skipped"

new_case partial_scan_deletion_limit
mkdir -p "$VOLUMES/target1/34"
touch "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2" \
  "$VOLUMES/target1/34/extra3"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
rsync "$@"
exit 23
EOS
chmod +x "$CASE/partial-rsync"
if run_mirror RSYNC_BIN="$CASE/partial-rsync" MAX_DELETE=2 RSYNC_RETRY_DELAY_SEC=0; then
  echo "FAIL: a partial scan above MAX_DELETE should be refused"; exit 1
fi
assert_file "$VOLUMES/target1/34/extra3"
pass=$((pass + 1)); echo "ok $pass - partial scan still enforces MAX_DELETE"

new_case invalid_show_progress
mkdir -p "$VOLUMES/target1/34"
if run_mirror SHOW_PROGRESS=yes; then echo "FAIL: invalid SHOW_PROGRESS should fail"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - invalid SHOW_PROGRESS is refused"

new_case progress_reporting
mkdir -p "$VOLUMES/target1/34"
head -c 3000 /dev/zero > "$VOLUMES/source/34/video one.mp4"
touch "$VOLUMES/target1/34/stale.mp4"
run_mirror || { echo "FAIL: progress run should succeed"; exit 1; }
grep -q 'plan: 3 file(s), .* to copy; 1 deletion(s)' "$CASE/output.log" || {
  echo "FAIL: transfer plan was not reported (deletions must not count as copies)"; exit 1;
}
grep -q '^\[  0% | 1/3 | 0 KB/' "$CASE/output.log" || {
  echo "FAIL: first file progress line missing"; exit 1;
}
grep -q '| 3/3 | .*video one.mp4\|| 3/3 | .*value.txt\|| 3/3 | .*file.txt' "$CASE/output.log" || {
  echo "FAIL: last file progress line missing"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 3 of 3 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: progress summary missing"; exit 1;
}
run_mirror || { echo "FAIL: unchanged rerun should succeed"; exit 1; }
grep -q 'plan: 0 file(s), 0 KB to copy; 0 deletion(s)' "$CASE/output.log" || {
  echo "FAIL: an unchanged rerun should plan no copies"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - transfer reports plan and per-file progress"

new_case progress_without_itemize
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/plain-rsync" <<'EOS'
#!/bin/bash
# An rsync without --itemize-changes (e.g. openrsync) lists bare paths with -v.
case "${1:-}" in
  --help) rsync --help | grep -v -- '--itemize-changes'; exit 0 ;;
  --version) exec rsync "$@" ;;
esac
exec rsync "$@"
EOS
chmod +x "$CASE/plain-rsync"
run_mirror RSYNC_BIN="$CASE/plain-rsync" || {
  echo "FAIL: verbose-only progress run should succeed"; exit 1;
}
if grep -q -- '--itemize-changes' "$CASE/output.log"; then
  echo "FAIL: fake rsync still advertised itemized output"; exit 1
fi
grep -q 'plan: 2 file(s)' "$CASE/output.log" || {
  echo "FAIL: verbose-only scan plan missing"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 2 of 2 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: verbose-only transfer progress missing"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - progress works without itemized output"

new_case progress_non_ascii_names
mkdir -p "$VOLUMES/target1/34"
printf 'x' > "$VOLUMES/source/34/$(printf '\303\201ngel composed.mp4')"
printf 'x' > "$VOLUMES/source/34/$(printf 'A\314\201ngel decomposed.mp4')"
# In the C locale rsync prints these names as \#ooo escapes.
run_mirror LC_ALL=C || { echo "FAIL: non-ASCII progress run should succeed"; exit 1; }
grep -Fq '\#' "$CASE/output.log" || {
  echo "FAIL: rsync did not escape non-ASCII names; test is not exercising decoding"; exit 1;
}
grep -q 'plan: 4 file(s)' "$CASE/output.log" || {
  echo "FAIL: escaped non-ASCII names were not counted in the plan"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 4 of 4 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: escaped non-ASCII names were not counted in progress"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - progress counts escaped non-ASCII file names"

new_case progress_verbose_lookalike_names
mkdir -p "$VOLUMES/target1/34"
# Bare paths that look like rsync notices must still count as copies.
printf 'x' > "$VOLUMES/source/34/deleting legitimate.mp4"
printf 'x' > "$VOLUMES/source/34/hdr clip.mp4"
cat > "$CASE/plain-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in
  --help) rsync --help | grep -v -- '--itemize-changes'; exit 0 ;;
  --version) exec rsync "$@" ;;
esac
exec rsync "$@"
EOS
chmod +x "$CASE/plain-rsync"
run_mirror RSYNC_BIN="$CASE/plain-rsync" || {
  echo "FAIL: verbose-only run with look-alike names should succeed"; exit 1;
}
grep -q 'plan: 4 file(s)' "$CASE/output.log" || {
  echo "FAIL: look-alike file names were not counted in the plan"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 4 of 4 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: look-alike file names were not counted in progress"; exit 1;
}
# The same names with itemized output (the default rsync), to a fresh target.
mkdir -p "$VOLUMES/target2/34"
run_mirror || { echo "FAIL: itemized run with look-alike names should succeed"; exit 1; }
grep -q 'PROGRESS: TARGET2 copied 4 of 4 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: look-alike file names were not counted with itemized output"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - progress counts file names that look like rsync notices"

new_case progress_failed_transfer_not_claimed
mkdir -p "$VOLUMES/target1/34"
cat > "$CASE/partial-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && exec rsync "$@"
done
# The transfer names every file, then reports that some were not copied.
rsync "$@"
exit 23
EOS
chmod +x "$CASE/partial-rsync"
run_mirror RSYNC_BIN="$CASE/partial-rsync" RSYNC_RETRIES=0
grep -q 'PROGRESS: TARGET1 incomplete: rsync exited with status 23 after starting 2 of 2 planned file(s)' \
  "$CASE/output.log" || {
  echo "FAIL: a failed transfer was not reported as incomplete"; exit 1;
}
if grep -q 'PROGRESS: TARGET1 copied' "$CASE/output.log"; then
  echo "FAIL: a failed transfer was reported as copied"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - failed transfer is not reported as copied"

new_case progress_line_buffering_flag
mkdir -p "$VOLUMES/target1/34"
run_mirror || { echo "FAIL: line-buffering run should succeed"; exit 1; }
if rsync --help 2>&1 | grep -q -- '--outbuf'; then
  grep -q -- '--outbuf=L' "$CASE/output.log" || {
    echo "FAIL: --outbuf=L was not requested from an rsync that supports it"; exit 1;
  }
fi
pass=$((pass + 1)); echo "ok $pass - line-buffered output requested when rsync supports it"

new_case progress_pty_wrapper_on_macos
mkdir -p "$VOLUMES/target1/34" "$CASE/bin"
# An rsync without --outbuf (openrsync) on macOS: the transfer runs under
# script(1), whose pseudo-terminal ends lines with CR LF.
cat > "$CASE/no-outbuf-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in
  --help) rsync --help | grep -v -- '--outbuf'; exit 0 ;;
  --version) exec rsync "$@" ;;
esac
exec rsync "$@"
EOS
chmod +x "$CASE/no-outbuf-rsync"
cat > "$CASE/bin/script" <<'EOS'
#!/bin/bash
[ "$1" = "-q" ] && [ "$2" = "/dev/null" ] || { echo "fake script: unexpected args: $*" >&2; exit 99; }
shift 2
printf '%s\n' "$*" > "$SCRIPT_TEST_MARKER"
"$@" 2>&1 | sed 's/$/\r/'
exit "${PIPESTATUS[0]}"
EOS
chmod +x "$CASE/bin/script"
run_mirror PATH="$CASE/bin:$PATH" PLATFORM_NAME=Darwin RSYNC_BIN="$CASE/no-outbuf-rsync" \
  SCRIPT_TEST_MARKER="$CASE/script-invoked" || {
  echo "FAIL: pty-wrapped transfer should succeed"; exit 1;
}
[ -s "$CASE/script-invoked" ] || { echo "FAIL: transfer was not run under script(1)"; exit 1; }
grep -q 'no-outbuf-rsync' "$CASE/script-invoked" || {
  echo "FAIL: script(1) did not receive the rsync command"; exit 1;
}
assert_file "$VOLUMES/target1/34/file.txt"
grep -q 'PROGRESS: TARGET1 copied 2 of 2 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: CR LF progress lines were not counted"; exit 1;
}
if grep -q $'\r' "$CASE/output.log"; then
  echo "FAIL: carriage returns leaked into the log"; exit 1
fi
pass=$((pass + 1)); echo "ok $pass - openrsync on macOS runs the transfer in a pseudo-terminal"

new_case progress_partially_escaped_names
mkdir -p "$VOLUMES/target1/34"
# openrsync escapes only part of a multi-byte character: "I\xe2\#200\#231m".
printf 'x' > "$VOLUMES/source/34/$(printf 'I\342\200\231m here.mp4')"
cat > "$CASE/mixed-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
LC_ALL=C.UTF-8 rsync "$@" | LC_ALL=C sed 's/\xe2\x80\x99/\xe2\\#200\\#231/g'
exit "${PIPESTATUS[0]}"
EOS
chmod +x "$CASE/mixed-rsync"
run_mirror RSYNC_BIN="$CASE/mixed-rsync" || {
  echo "FAIL: partially escaped names run should succeed"; exit 1;
}
grep -Fq '\#200\#231' "$CASE/output.log" || {
  echo "FAIL: fake rsync did not produce partially escaped names"; exit 1;
}
grep -q 'plan: 3 file(s)' "$CASE/output.log" || {
  echo "FAIL: partially escaped name was not counted in the plan"; exit 1;
}
grep -q 'PROGRESS: TARGET1 copied 3 of 3 planned file(s)' "$CASE/output.log" || {
  echo "FAIL: partially escaped name was not counted in progress"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - progress decodes partially escaped multi-byte names"

new_case version_records
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
head -c 2500 /dev/zero > "$VOLUMES/source/34/clip one.MP4"
head -c 1500 /dev/zero > "$VOLUMES/source/34/nested/clip two.mkv"
touch "$VOLUMES/source/34/._clip one.MP4"
run_mirror || { echo "FAIL: version run should succeed"; exit 1; }
V="$VOLUMES/source/34.mirror-version.txt"
assert_file "$V"
assert_file "$VOLUMES/target1/34.mirror-version.txt"
assert_file "$VOLUMES/target2/34.mirror-version.txt"
assert_absent "$VOLUMES/target1/34/34.mirror-version.txt"
grep -q '^version=1$' "$V" || { echo "FAIL: first version should be 1"; cat "$V"; exit 1; }
grep -q '^files=4$' "$V" || { echo "FAIL: expected files=4 (metadata excluded)"; cat "$V"; exit 1; }
grep -q '^videos=2$' "$V" || { echo "FAIL: expected videos=2 (case-insensitive)"; cat "$V"; exit 1; }
grep -q '^bytes=4021$' "$V" || { echo "FAIL: expected bytes=4021"; cat "$V"; exit 1; }
grep -q '^source=source/34$' "$V" || { echo "FAIL: source line missing"; exit 1; }
grep -q '^role=source$' "$V" || { echo "FAIL: source role missing"; exit 1; }
grep -q '^role=mirror$' "$VOLUMES/target1/34.mirror-version.txt" || {
  echo "FAIL: mirror role missing on target"; exit 1;
}
grep -q '^mirrors=target1=ok, target2=ok$' "$V" || { echo "FAIL: mirrors line wrong"; cat "$V"; exit 1; }
[ "$(cat "$V")" = "$(sed 's/^role=mirror$/role=source/' "$VOLUMES/target2/34.mirror-version.txt")" ] || {
  echo "FAIL: target record should match the source record apart from the role"; exit 1;
}
grep -q 'Mirror version 1: 2 video(s), 4 file(s)' "$CASE/output.log" || {
  echo "FAIL: version summary not reported"; exit 1;
}
# Second sync with target2 unplugged: version 2, only reachable drives updated.
rm -rf "$VOLUMES/target2"
run_mirror || { echo "FAIL: second version run should succeed"; exit 1; }
grep -q '^version=2$' "$V" || { echo "FAIL: second version should be 2"; exit 1; }
grep -q '^version=2$' "$VOLUMES/target1/34.mirror-version.txt" || {
  echo "FAIL: target1 should hold version 2"; exit 1;
}
grep -q '^mirrors=target1=ok, target2=not-mounted$' "$V" || {
  echo "FAIL: unplugged mirror not reported"; cat "$V"; exit 1;
}
H="$VOLUMES/source/34.mirror-history.log"
[ "$(wc -l < "$H" | tr -d ' ')" = 2 ] || { echo "FAIL: history should have 2 lines"; cat "$H"; exit 1; }
grep -q '^2	' "$H" || { echo "FAIL: history line for version 2 missing"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - version record written one level above the folder on source and mirrors"

new_case version_continues_from_new_source
mkdir -p "$VOLUMES/target1/34"
# The drive now used as source already holds version 7 from earlier syncs.
printf 'version=7\n' > "$VOLUMES/source/34.mirror-version.txt"
printf 'version=3\n' > "$VOLUMES/target1/34.mirror-version.txt"
run_mirror || { echo "FAIL: run should succeed"; exit 1; }
grep -q '^version=8$' "$VOLUMES/source/34.mirror-version.txt" || {
  echo "FAIL: version should continue from the highest known number"; exit 1;
}
grep -q '^version=8$' "$VOLUMES/target1/34.mirror-version.txt" || {
  echo "FAIL: mirror should receive version 8"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - version numbering continues from the highest number on any drive"

new_case version_record_excludes_metadata_when_copied
mkdir -p "$VOLUMES/target1/34"
head -c 100 /dev/zero > "$VOLUMES/source/34/clip.mp4"
head -c 50 /dev/zero > "$VOLUMES/source/34/._clip.mp4"
head -c 50 /dev/zero > "$VOLUMES/source/34/.DS_Store"
run_mirror COPY_APPLE_METADATA_FILES=1 || { echo "FAIL: run with metadata copying should succeed"; exit 1; }
assert_file "$VOLUMES/target1/34/._clip.mp4"
V="$VOLUMES/source/34.mirror-version.txt"
grep -q '^files=3$' "$V" || { echo "FAIL: record files must exclude sidecars even when copied"; cat "$V"; exit 1; }
grep -q '^videos=1$' "$V" || { echo "FAIL: record videos wrong"; cat "$V"; exit 1; }
grep -q '^bytes=121$' "$V" || { echo "FAIL: record bytes must exclude sidecars"; cat "$V"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - version record excludes Apple metadata even when it is copied"

new_case version_ignores_unmounted_stale_folder
# Real mount check (no fake volumes) with a fake mount command: source and
# target1 are mounted; target2 is only a stale folder holding version=99.
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2" "$CASE/bin"
printf 'version=99\n' > "$VOLUMES/target2/34.mirror-version.txt"
printf 'version=4\n' > "$VOLUMES/target1/34.mirror-version.txt"
cat > "$CASE/bin/fake-mount" <<EOS
#!/bin/bash
printf '/dev/disk2s1 on $VOLUMES/source (exfat, local, nodev, nosuid, noowners)\n'
printf '/dev/disk3s1 on $VOLUMES/target1 (exfat, local, nodev, nosuid, noowners)\n'
EOS
chmod +x "$CASE/bin/fake-mount"
run_mirror ALLOW_FAKE_VOLUMES=0 PLATFORM_NAME=Darwin MOUNT_CMD="$CASE/bin/fake-mount" || {
  echo "FAIL: run with a fake mount table should succeed"; exit 1;
}
grep -q 'TARGET2 is not mounted; skipping' "$CASE/output.log" || {
  echo "FAIL: the stale folder should not count as a mounted drive"; exit 1;
}
grep -q '^version=5$' "$VOLUMES/source/34.mirror-version.txt" || {
  echo "FAIL: version should follow the mounted drives (4 -> 5), not the stale folder"; exit 1;
}
grep -q '^version=99$' "$VOLUMES/target2/34.mirror-version.txt" || {
  echo "FAIL: the stale folder must be left untouched"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - next version ignores a stale folder of an unmounted target"

new_case version_not_written_on_dryrun_or_failure
mkdir -p "$VOLUMES/target1/34"
run_mirror DRYRUN=1 || { echo "FAIL: dry run should succeed"; exit 1; }
assert_absent "$VOLUMES/source/34.mirror-version.txt"
rm -rf "$VOLUMES/target1"
if run_mirror; then echo "FAIL: no targets should fail"; exit 1; fi
assert_absent "$VOLUMES/source/34.mirror-version.txt"
mkdir -p "$VOLUMES/target1/34"
run_mirror VERSION_RECORDS=0 || { echo "FAIL: run with records disabled should succeed"; exit 1; }
assert_absent "$VOLUMES/source/34.mirror-version.txt"
pass=$((pass + 1)); echo "ok $pass - no version record on dry run, failure or when disabled"

new_case metadata_not_counted_toward_limit
mkdir -p "$VOLUMES/target1/34/sub" "$VOLUMES/source/34/sub"
# 1200 stale sidecars on the target, above a limit of 1000, plus 2 real extras.
for i in $(seq 1 600); do
  touch "$VOLUMES/target1/34/._stale$i.mp4" "$VOLUMES/target1/34/sub/._stale$i.mp4"
done
touch "$VOLUMES/target1/34/.DS_Store" "$VOLUMES/target1/34/extra1" "$VOLUMES/target1/34/extra2"
run_mirror MAX_DELETE=1000 || { echo "FAIL: stale sidecars must not trip MAX_DELETE"; exit 1; }
# rsync never sees the sidecars (excluded on both sides): only real deletions
# are counted, and the purge removes the sidecars afterwards, uncapped.
grep -q 'scan found 2 target deletion(s) of real files\.' "$CASE/output.log" || {
  echo "FAIL: deletion counts not reported as expected"; exit 1;
}
grep -q 'plan: .*; 2 deletion(s)' "$CASE/output.log" || {
  echo "FAIL: plan should list the 2 real deletions"; exit 1;
}
if grep -q 'deleting.*\._stale\|Apple metadata sidecar(s), which' "$CASE/output.log"; then
  echo "FAIL: rsync must not list sidecar deletions"; exit 1
fi
grep -q 'deleting.*extra1' "$CASE/output.log" || {
  echo "FAIL: real-file deletion lines must stay visible"; exit 1;
}
grep -q 'removed 1201 stale Apple metadata sidecar(s) (never limited)' "$CASE/output.log" || {
  echo "FAIL: the purge should remove all 1201 sidecars"; exit 1;
}
# No retry, no --max-delete stop, one scan.
if grep -q 'retrying\|max-delete limit' "$CASE/output.log"; then
  echo "FAIL: sidecars tripped the rsync --max-delete backstop"; exit 1
fi
[ "$(grep -c 'scan found' "$CASE/output.log")" = 1 ] || {
  echo "FAIL: expected exactly one scan"; exit 1;
}
assert_absent "$VOLUMES/target1/34/._stale1.mp4"
assert_absent "$VOLUMES/target1/34/sub/._stale600.mp4"
assert_absent "$VOLUMES/target1/34/.DS_Store"
assert_absent "$VOLUMES/target1/34/extra2"
assert_file "$VOLUMES/target1/34/file.txt"
# The limit still applies to real files.
touch "$VOLUMES/target1/34/real1" "$VOLUMES/target1/34/real2" "$VOLUMES/target1/34/real3"
if run_mirror MAX_DELETE=2; then echo "FAIL: real-file deletions above MAX_DELETE should be refused"; exit 1; fi
assert_file "$VOLUMES/target1/34/real3"
# With metadata copying enabled, sidecars are data and do count.
mkdir -p "$VOLUMES/target2/34"
for i in $(seq 1 5); do touch "$VOLUMES/target2/34/._data$i"; done
if run_mirror COPY_APPLE_METADATA_FILES=1 MAX_DELETE=3 TARGET1_VOLUME_NAME=absent; then
  echo "FAIL: with COPY_APPLE_METADATA_FILES=1 sidecar deletions must count"; exit 1
fi
assert_file "$VOLUMES/target2/34/._data5"
pass=$((pass + 1)); echo "ok $pass - Apple metadata sidecars do not count toward MAX_DELETE"

new_case sidecars_created_during_transfer
# On a Mac, macOS creates one AppleDouble sidecar per file on an exFAT target
# while the real transfer runs (log of 2026-10-01: 2153 of them, none visible
# to the dry-run scan). rsync must not count or delete them, so the
# --max-delete backstop (MAX_DELETE + 0) is never hit and no retry happens.
mkdir -p "$VOLUMES/target1/34/sub" "$VOLUMES/source/34/sub"
for i in $(seq 1 1100); do printf 'x' > "$VOLUMES/source/34/sub/v$i.mp4"; done
run_mirror || { echo "FAIL: priming copy should succeed"; exit 1; }
cat > "$CASE/sidecar-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
is_dry_run=0
for arg in "$@"; do
  [ "$arg" = "--dry-run" ] && is_dry_run=1
done
if [ "$is_dry_run" = "0" ]; then
  for f in "$RSYNC_TEST_TARGET"/sub/v*.mp4; do touch "$(dirname "$f")/._$(basename "$f")"; done
  touch "$RSYNC_TEST_TARGET/._sub" "$RSYNC_TEST_TARGET/.DS_Store"
fi
exec rsync "$@"
EOS
chmod +x "$CASE/sidecar-rsync"
touch "$VOLUMES/target1/34/gone.txt"
run_mirror MAX_DELETE=1000 RSYNC_BIN="$CASE/sidecar-rsync" \
  RSYNC_TEST_TARGET="$VOLUMES/target1/34" || {
  echo "FAIL: sidecars appearing during the transfer must not fail the mirror"; exit 1;
}
if grep -q 'retrying\|max-delete limit\|status 25' "$CASE/output.log"; then
  echo "FAIL: sidecars created during the transfer tripped the rsync backstop"; exit 1
fi
[ "$(grep -c 'scan found' "$CASE/output.log")" = 1 ] || {
  echo "FAIL: expected exactly one scan (no retry)"; exit 1;
}
grep -q 'removed 1102 remaining Apple metadata sidecar(s) (never limited)' "$CASE/output.log" || {
  echo "FAIL: the purge should remove the 1102 sidecars created during the transfer"; exit 1;
}
grep -q '^SUCCESS: TARGET1 mirror completed on attempt 1 of 3' "$CASE/output.log" || {
  echo "FAIL: expected a clean first-attempt success"; exit 1;
}
assert_absent "$VOLUMES/target1/34/gone.txt"
assert_absent "$VOLUMES/target1/34/sub/._v1100.mp4"
assert_absent "$VOLUMES/target1/34/._sub"
assert_file "$VOLUMES/target1/34/sub/v1100.mp4"
grep -q 'file counts match' "$CASE/output.log" || { echo "FAIL: verification should match"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - sidecars created during the transfer never trip the backstop"

new_case sidecar_only_directories_removed
# Stale sidecars are purged before the transfer, so a target-only directory
# that holds nothing but sidecars is empty and rsync deletes it itself.
mkdir -p "$VOLUMES/target1/34/gone" "$VOLUMES/source/34/keepempty" "$VOLUMES/target1/34/keepempty"
touch "$VOLUMES/target1/34/gone/._x"
run_mirror || { echo "FAIL: mirror with a sidecar-only directory should succeed"; exit 1; }
assert_absent "$VOLUMES/target1/34/gone"
[ -d "$VOLUMES/target1/34/keepempty" ] || { echo "FAIL: empty directory present on the source must stay"; exit 1; }
grep -q 'removed 1 stale Apple metadata sidecar(s)' "$CASE/output.log" || {
  echo "FAIL: expected the stale sidecar to be purged before the transfer"; exit 1;
}
# The dry-run scan still sees the sidecar; the real transfer must not.
[ "$(grep -c 'cannot delete non-empty directory' "$CASE/output.log")" -le 1 ] || {
  echo "FAIL: the real transfer should have found the directory empty"; exit 1;
}
# Sidecars that appear during the transfer keep rsync from deleting such a
# directory (it still exits 0); after the purge the directory left empty goes.
cat > "$CASE/dir-sidecar-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for arg in "$@"; do [ "$arg" = "--dry-run" ] && exec rsync "$@"; done
mkdir -p "$RSYNC_TEST_TARGET/only_sidecars/deeper"
touch "$RSYNC_TEST_TARGET/only_sidecars/deeper/.DS_Store" "$RSYNC_TEST_TARGET/only_sidecars/._x"
exec rsync "$@"
EOS
chmod +x "$CASE/dir-sidecar-rsync"
run_mirror RSYNC_BIN="$CASE/dir-sidecar-rsync" RSYNC_TEST_TARGET="$VOLUMES/target1/34" || {
  echo "FAIL: mirror with sidecar-only directories created mid-transfer should succeed"; exit 1;
}
assert_absent "$VOLUMES/target1/34/only_sidecars"
grep -q 'removed 2 remaining Apple metadata sidecar(s)' "$CASE/output.log" || {
  echo "FAIL: expected the 2 sidecars to be purged after the transfer"; exit 1;
}
grep -q 'removed 2 directory(ies) left empty by the sidecars' "$CASE/output.log" || {
  echo "FAIL: expected only_sidecars/deeper and only_sidecars to be removed"; exit 1;
}
# Regular-file verification alone would not notice; the directory set must match.
[ "$(cd "$VOLUMES/source/34" && find . -type d | sort)" = "$(cd "$VOLUMES/target1/34" && find . -type d | sort)" ] || {
  echo "FAIL: directory sets differ after the run"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - directories left empty by the sidecar purge are removed"

new_case directory_became_file
# The source path 'conf' is now a regular file; the target still has a
# directory 'conf' holding only a stale sidecar. The pre-transfer purge
# empties it, so rsync can replace the directory with the file.
mkdir -p "$VOLUMES/target1/34/conf"
printf 'settings' > "$VOLUMES/source/34/conf"
touch "$VOLUMES/target1/34/conf/._x"
run_mirror || { echo "FAIL: directory-to-file change should mirror cleanly"; exit 1; }
[ -f "$VOLUMES/target1/34/conf" ] || { echo "FAIL: the source file must replace the target directory"; exit 1; }
grep -q '^SUCCESS: TARGET1 mirror completed on attempt 1' "$CASE/output.log" || {
  echo "FAIL: expected a clean success"; exit 1;
}
# If a sidecar reappears inside that directory during every transfer, rsync
# cannot replace it (status 23). The run must then fail for that target, keep
# the directory (never prune a path the source has), name the file that is
# not mirrored, and write no version record.
rm -f "$VOLUMES/target1/34/conf"; mkdir -p "$VOLUMES/target1/34/conf"
cat > "$CASE/conflict-rsync" <<'EOS'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for arg in "$@"; do [ "$arg" = "--dry-run" ] && exec rsync "$@"; done
mkdir -p "$RSYNC_TEST_TARGET/conf" && touch "$RSYNC_TEST_TARGET/conf/._x"
exec rsync "$@"
EOS
chmod +x "$CASE/conflict-rsync"
rm -f "$VOLUMES"/*/34.mirror-version.txt "$VOLUMES"/*/34.mirror-history.log
if run_mirror RSYNC_RETRY_DELAY_SEC=0 RSYNC_BIN="$CASE/conflict-rsync" RSYNC_TEST_TARGET="$VOLUMES/target1/34"; then
  echo "FAIL: a file the target cannot receive must fail the run"; exit 1
fi
[ -d "$VOLUMES/target1/34/conf" ] || { echo "FAIL: the conflicting directory must not be pruned"; exit 1; }
grep -q "WARNING: TARGET1: the source has a file at 'conf' but the target still has a directory there" "$CASE/output.log" || {
  echo "FAIL: the conflict must be named"; exit 1;
}
grep -q '^ERROR: TARGET1 mirror is incomplete' "$CASE/output.log" || { echo "FAIL: expected an incomplete-mirror error"; exit 1; }
if grep -q '^SUCCESS' "$CASE/output.log"; then echo "FAIL: no success may be claimed"; exit 1; fi
assert_absent "$VOLUMES/source/34.mirror-version.txt"
assert_absent "$VOLUMES/target1/34.mirror-version.txt"
pass=$((pass + 1)); echo "ok $pass - a source file blocked by a target directory fails the target instead of being dropped"

new_case startup_delay_skipped_when_interactive
mkdir -p "$VOLUMES/target1/34"
if command -v script >/dev/null 2>&1 && script -qec true /dev/null >/dev/null 2>&1; then
  started=$SECONDS
  script -qec "env VOLUMES_ROOT='$VOLUMES' SOURCE_VOLUME_NAME=source SOURCE_SUBFOLDER=34 \
    TARGET1_VOLUME_NAME=target1 TARGET1_SUBFOLDER=34 TARGET2_VOLUME_NAME=target2 TARGET2_SUBFOLDER=34 \
    STARTUP_DELAY_SEC=20 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 ALLOW_FAKE_VOLUMES=1 ASK_SOURCE=0 \
    LOG_DIR='$LOGS' LOCK_DIR='$CASE/lock' '$SCRIPT'" /dev/null > "$CASE/output.log" 2>&1 < /dev/null
  grep -q 'startup delay is skipped' "$CASE/output.log" || {
    echo "FAIL: interactive run should skip the startup delay"; exit 1;
  }
  [ $((SECONDS - started)) -lt 15 ] || { echo "FAIL: interactive run still waited"; exit 1; }
  pass=$((pass + 1)); echo "ok $pass - startup delay skipped for interactive runs"
else
  pass=$((pass + 1)); echo "ok $pass - startup delay skipped for interactive runs (no script(1); not exercised)"
fi

new_case log_retention
mkdir -p "$VOLUMES/target1/34"
touch -t 202001010000 "$LOGS/mirror_2020-01-01_00-00-00.log" "$LOGS/other.log"
touch "$LOGS/mirror_recent.log"
run_mirror LOG_RETENTION_DAYS=30
assert_absent "$LOGS/mirror_2020-01-01_00-00-00.log"
assert_file "$LOGS/mirror_recent.log"
assert_file "$LOGS/other.log"
pass=$((pass + 1)); echo "ok $pass - old mirror logs are pruned"

new_case source_with_only_apple_sidecars
rm -rf "$VOLUMES/source/34"
mkdir -p "$VOLUMES/source/34" "$VOLUMES/target1/34"
for f in .DS_Store ._a ._b ._c ._d; do printf 'sidecar\n' > "$VOLUMES/source/34/$f"; done
printf 'precious\n' > "$VOLUMES/target1/34/precious.txt"
if run_mirror MIN_SOURCE_ITEMS=5; then
  echo "FAIL: a source holding only Apple sidecars is empty and must be refused"; exit 1
fi
grep -q 'Source has only 0 top-level item(s) (not counting ._\* and .DS_Store files); minimum is 5' "$CASE/output.log" || {
  echo "FAIL: the empty-source refusal must say that sidecars do not count"; exit 1;
}
assert_file "$VOLUMES/target1/34/precious.txt"
# They count when they are copied (COPY_APPLE_METADATA_FILES=1) ...
run_mirror MIN_SOURCE_ITEMS=5 COPY_APPLE_METADATA_FILES=1 DRYRUN=1 || {
  echo "FAIL: copied sidecars are source content"; exit 1;
}
# ... and real entries count, hidden ones included, whatever the sidecars are.
for f in .hidden-note real-a.txt real-b.txt real-c.txt real-d.txt; do printf 'x\n' > "$VOLUMES/source/34/$f"; done
run_mirror MIN_SOURCE_ITEMS=5 DRYRUN=1 || {
  echo "FAIL: five real entries (one hidden) are a source"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - Apple sidecars do not make an empty source look non-empty"

new_case empty_target_is_unused
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/SSDport CH1/34"
printf 'precious\n' > "$VOLUMES/SSDport CH1/34/precious.txt"
run_mirror TARGET2_VOLUME_NAME=
assert_file "$VOLUMES/target1/34/file.txt"
assert_file "$VOLUMES/SSDport CH1/34/precious.txt"
if grep -q 'TARGET2' "$CASE/output.log"; then echo "FAIL: an unused target must stay silent"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - an empty target name is unused, not the default drive"

new_case four_targets
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34" "$VOLUMES/target3/34" "$VOLUMES/target4/34"
run_mirror TARGET3_VOLUME_NAME=target3 TARGET4_VOLUME_NAME=target4
for n in 1 2 3 4; do assert_file "$VOLUMES/target$n/34/file.txt"; done
grep -q 'All 4 attempted target mirror(s) completed' "$CASE/output.log" || {
  echo "FAIL: four targets were not all attempted"; exit 1;
}
grep -q '^mirrors=target1=ok, target2=ok, target3=ok, target4=ok$' "$VOLUMES/source/34.mirror-version.txt" || {
  echo "FAIL: the version record must list all four targets"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - four targets are mirrored and recorded"

new_case duplicate_targets
mkdir -p "$VOLUMES/target1/34"
if run_mirror TARGET3_VOLUME_NAME=target1; then echo "FAIL: duplicate targets should be refused"; exit 1; fi
grep -q 'TARGET1 and TARGET3 are the same folder' "$CASE/output.log" || {
  echo "FAIL: duplicate targets were refused for another reason"; exit 1;
}
assert_absent "$VOLUMES/target1/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - two slots for one folder are refused"

new_case parallel_copies_overlap
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34" "$VOLUMES/target3/34" "$CASE/met"
# Each target's rsync waits until all three have started: only possible if they run side by side.
cat > "$CASE/rendezvous-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
for last in "$@"; do :; done
name=${last%/34/}
: > "$MET/${name##*/}"
for _ in $(seq 50); do
  [ "$(find "$MET" -type f | wc -l)" -ge 3 ] && exec rsync "$@"
  sleep 0.2
done
exit 12
EOF
chmod +x "$CASE/rendezvous-rsync"
run_mirror TARGET3_VOLUME_NAME=target3 RSYNC_BIN="$CASE/rendezvous-rsync" MET="$CASE/met" RSYNC_RETRIES=0 || {
  echo "FAIL: parallel targets did not run side by side"; exit 1;
}
for n in 1 2 3; do assert_file "$VOLUMES/target$n/34/file.txt"; done
grep -q '^TARGET1| >f' "$CASE/output.log" || { echo "FAIL: unlabelled lines must carry their target"; exit 1; }
grep -q '^SUCCESS: TARGET2 mirror completed' "$CASE/output.log" || { echo "FAIL: labelled lines must be unchanged"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - targets are copied side by side, lines marked by target"

new_case sequential_when_asked
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
run_mirror PARALLEL_TARGETS=0
assert_file "$VOLUMES/target1/34/file.txt"
assert_file "$VOLUMES/target2/34/file.txt"
if grep -q '^TARGET[0-9]| ' "$CASE/output.log"; then echo "FAIL: a sequential run must not prefix lines"; exit 1; fi
if run_mirror PARALLEL_TARGETS=2; then echo "FAIL: PARALLEL_TARGETS=2 should be refused"; exit 1; fi
pass=$((pass + 1)); echo "ok $pass - PARALLEL_TARGETS=0 copies one at a time"

new_case dead_job_is_a_failure
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
cat > "$CASE/killing-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
case "$*" in */target2/*) kill -KILL "$PPID"; exit 1 ;; esac
exec rsync "$@"
EOF
chmod +x "$CASE/killing-rsync"
run_mirror DRYRUN=1 RSYNC_BIN="$CASE/killing-rsync"
grep -q 'ERROR: TARGET2 mirror stopped without reporting a result' "$CASE/output.log" || {
  echo "FAIL: a job that died must be reported"; exit 1;
}
grep -q 'completed with warnings: 1 succeeded' "$CASE/output.log" || { echo "FAIL: a dead job is not a success"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - a job that dies counts as a failed target"

new_case lock_outlives_first_job
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
cat > "$CASE/slow-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
case "$*" in */target2/*) sleep 2; [ -d "$LOCK_DIR" ] || exit 12 ;; esac
exec rsync "$@"
EOF
chmod +x "$CASE/slow-rsync"
run_mirror RSYNC_BIN="$CASE/slow-rsync" RSYNC_RETRIES=0
assert_file "$VOLUMES/target2/34/file.txt"
assert_absent "$CASE/lock"
pass=$((pass + 1)); echo "ok $pass - the lock is held until the last job finishes"

new_case stop_ends_every_job
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
cat > "$CASE/hanging-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
echo "$$" >> "$HANG_PIDS"
exec sleep 30
EOF
chmod +x "$CASE/hanging-rsync"
: > "$CASE/hang-pids"
run_mirror RSYNC_BIN="$CASE/hanging-rsync" HANG_PIDS="$CASE/hang-pids" &
runner=$!
for _ in $(seq 100); do [ "$(wc -l < "$CASE/hang-pids")" -ge 2 ] && break; sleep 0.1; done
[ "$(wc -l < "$CASE/hang-pids")" -ge 2 ] || { echo "FAIL: both copies should be running"; exit 1; }
stopped_at=$SECONDS
kill -TERM "$(cat "$CASE/lock/pid")"
if wait "$runner"; then echo "FAIL: a stopped run must not succeed"; exit 1; fi
[ $((SECONDS - stopped_at)) -lt 10 ] || { echo "FAIL: stopping waited for the copies to finish"; exit 1; }
while read -r hung; do
  if still_running "$hung"; then echo "FAIL: rsync $hung is still running after stop"; exit 1; fi
done < "$CASE/hang-pids"
assert_absent "$CASE/lock"
pass=$((pass + 1)); echo "ok $pass - stopping ends every copy and releases the lock"

# A copy that starts a new process while the stop is still listing the processes to end must not outlive the run.
# PLATFORM_NAME=Linux skips the pty wrapper, whose closing pty would end the late child by itself. The slow pgrep stands for a long listing; the stub starts its late child once its own children were listed.
new_case stop_catches_late_child
mkdir -p "$VOLUMES/target1/34" "$CASE/bin"
real_pgrep=$(command -v pgrep)
cat > "$CASE/bin/pgrep" <<EOF
#!/bin/bash
out=\$("$real_pgrep" "\$@"); status=\$?
if [ "\${2:-}" = "\$(cat "\$STUB_PID" 2>/dev/null)" ]; then : > "\$LISTED"; sleep 0.5; fi
[ -z "\$out" ] || printf '%s\n' "\$out"
exit \$status
EOF
cat > "$CASE/late-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
echo "$$" > "$STUB_PID"
for _ in $(seq 100); do [ -e "$LISTED" ] && break; sleep 0.1; done
sleep 30 &
echo "$!" >> "$LATE_PIDS"
wait
EOF
chmod +x "$CASE/bin/pgrep" "$CASE/late-rsync"
: > "$CASE/late-pids"
run_mirror TARGET2_VOLUME_NAME= PLATFORM_NAME=Linux RSYNC_BIN="$CASE/late-rsync" PATH="$CASE/bin:$PATH" STUB_PID="$CASE/stub-pid" \
  LISTED="$CASE/listed" LATE_PIDS="$CASE/late-pids" &
runner=$!
for _ in $(seq 100); do [ -s "$CASE/stub-pid" ] && break; sleep 0.1; done
[ -s "$CASE/stub-pid" ] || { echo "FAIL: the copy should be running"; exit 1; }
kill -TERM "$(cat "$CASE/lock/pid")"
wait "$runner" || true
sleep 0.3
[ -s "$CASE/late-pids" ] || { echo "FAIL: the late child never started, so the test proves nothing"; exit 1; }
while read -r late; do
  if still_running "$late"; then kill "$late"; echo "FAIL: a process started during the stop is still running"; exit 1; fi
done < "$CASE/late-pids"
pass=$((pass + 1)); echo "ok $pass - a process started while stopping does not outlive the run"

# A second stop while the first is still ending the copies must not cut the clean-up short.
new_case stop_twice
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
cat > "$CASE/hanging-rsync" <<'EOF'
#!/bin/bash
case "${1:-}" in --help|--version) exec rsync "$@" ;; esac
echo "$$" >> "$HANG_PIDS"
exec sleep 30
EOF
chmod +x "$CASE/hanging-rsync"
: > "$CASE/hang-pids"
run_mirror RSYNC_BIN="$CASE/hanging-rsync" HANG_PIDS="$CASE/hang-pids" &
runner=$!
for _ in $(seq 100); do [ "$(wc -l < "$CASE/hang-pids")" -ge 2 ] && break; sleep 0.1; done
[ "$(wc -l < "$CASE/hang-pids")" -ge 2 ] || { echo "FAIL: both copies should be running"; exit 1; }
script_pid=$(cat "$CASE/lock/pid")
kill -TERM "$script_pid"; sleep 0.02; kill -TERM "$script_pid" 2>/dev/null || true
wait "$runner" || true
sleep 0.3
while read -r hung; do
  if still_running "$hung"; then kill "$hung"; echo "FAIL: rsync $hung is still running after two stops"; exit 1; fi
done < "$CASE/hang-pids"
assert_absent "$CASE/lock"
pass=$((pass + 1)); echo "ok $pass - a second stop does not interrupt the clean-up"

# A file whose name contains another target's label must not be credited to that target.
new_case label_in_file_name
mkdir -p "$VOLUMES/target1/34" "$VOLUMES/target2/34"
printf 'x\n' > "$VOLUMES/source/34/TARGET2 notes.txt"
run_mirror || { echo "FAIL: the run should succeed"; exit 1; }
grep -q '^TARGET2| >f.*TARGET2 notes.txt' "$CASE/output.log" || { echo "FAIL: a file name that mentions TARGET2 must still be marked as TARGET2's"; exit 1; }
pass=$((pass + 1)); echo "ok $pass - a label inside a file name does not change whose line it is"

# --- append from a folder (APPEND_FROM) --------------------------------------

# new_append_case NAME: $INCOMING (outside the fake /Volumes) holds two files
# that TARGET1 already has, with other contents, and three it lacks, one of
# them in a folder TARGET1 does not have; TARGET1 also has a file and a sidecar
# of its own.
new_append_case() {
  new_case "$1"
  INCOMING="$CASE/incoming"
  mkdir -p "$INCOMING/nested" "$INCOMING/newdir/deep" "$VOLUMES/target1/34/nested"
  printf 'from incoming\n' > "$INCOMING/file.txt"
  printf 'new\n' > "$INCOMING/new.txt"
  printf 'from incoming, longer\n' > "$INCOMING/nested/value.txt"
  printf 'added\n' > "$INCOMING/nested/added.txt"
  printf 'clip\n' > "$INCOMING/newdir/deep/clip.mp4"
  printf 'on target\n' > "$VOLUMES/target1/34/file.txt"
  printf 'target nested\n' > "$VOLUMES/target1/34/nested/value.txt"
  printf 'only here\n' > "$VOLUMES/target1/34/only-on-target.txt"
  printf 'sidecar\n' > "$VOLUMES/target1/34/._only-on-target.txt"
}

assert_log() { grep -Fq -- "$1" "$CASE/output.log" || { echo "FAIL: $2: no line '$1'"; exit 1; }; }

assert_target1_untouched() {
  if [ "$(cat "$VOLUMES/target1/34/file.txt")" != "on target" ] ||
    [ "$(cat "$VOLUMES/target1/34/nested/value.txt")" != "target nested" ]; then
    echo "FAIL: $1: an existing target file was overwritten"; exit 1
  fi
  assert_file "$VOLUMES/target1/34/only-on-target.txt"
  assert_file "$VOLUMES/target1/34/._only-on-target.txt"
}

new_append_case append_adds_only_missing
mkdir -p "$VOLUMES/target2/34"
# MIN_SOURCE_ITEMS guards deletions; an append of four entries must not need five.
run_mirror APPEND_FROM="$INCOMING/" MIN_SOURCE_ITEMS=5 DRYRUN=1 || {
  echo "FAIL: append preview failed"; exit 1;
}
assert_absent "$VOLUMES/target1/34/new.txt"
assert_log 'INFO: TARGET1 plan: 3 file(s), ' "append preview plans only the missing files"
assert_log 'INFO: TARGET2 plan: 5 file(s), ' "append preview plans only the missing files"
run_mirror APPEND_FROM="$INCOMING" MIN_SOURCE_ITEMS=5 || { echo "FAIL: append failed"; exit 1; }
for f in new.txt nested/added.txt newdir/deep/clip.mp4; do
  assert_file "$VOLUMES/target1/34/$f"
  assert_file "$VOLUMES/target2/34/$f"
done
assert_target1_untouched "append"
assert_log '--- Appending to TARGET1: ' "append outcome"
assert_log 'SUCCESS: TARGET1 append completed on attempt 1' "append outcome"
assert_log 'INFO: TARGET1 verification: all 5 source file(s) are on the target.' "append verification"
assert_absent "$VOLUMES/target1/34.mirror-version.txt"
assert_absent "$VOLUMES/source/34.mirror-version.txt"
# A folder in the way of a source file is kept, and the file reported as not added.
rm "$VOLUMES/target1/34/new.txt" && mkdir "$VOLUMES/target1/34/new.txt"
run_mirror APPEND_FROM="$INCOMING" || { echo "FAIL: repeated append failed"; exit 1; }
assert_log 'INFO: TARGET1 plan: 0 file(s), 0 KB to copy; 0 deletion(s).' "a repeated append finds nothing to copy"
assert_log "WARNING: TARGET1 verification: 1 of 5 source file(s) are not on the target, for example 'new.txt'." "a folder in the way"
[ -d "$VOLUMES/target1/34/new.txt" ] || { echo "FAIL: the folder in the way was replaced"; exit 1; }
assert_target1_untouched "repeated append"
pass=$((pass + 1)); echo "ok $pass - append copies only missing files and folders, overwrites and deletes nothing"

# An rsync that drops --ignore-existing would overwrite: the probe must catch it before any target is touched.
new_append_case append_refusals
cat > "$CASE/overwriting-rsync" <<'EOF'
#!/bin/bash
args=()
for a in "$@"; do [ "$a" = --ignore-existing ] || args+=("$a"); done
exec rsync "${args[@]}"
EOF
chmod +x "$CASE/overwriting-rsync"
ln -s / "$CASE/startup-disk"
# openrsync would replace these two target files by the source's folder and link (GNU rsync would not).
printf 'a file\n' > "$VOLUMES/target1/34/newdir"
ln -s new.txt "$INCOMING/link.txt"
printf 'a file\n' > "$VOLUMES/target1/34/link.txt"
while IFS='|' read -r name setting expected; do
  if run_mirror "$setting" < /dev/null; then
    echo "FAIL: append with $name must be refused"; exit 1
  fi
  assert_log "$expected" "$name"
  assert_absent "$VOLUMES/target1/34/new.txt"
  assert_target1_untouched "$name"
done <<CASES
relative path|APPEND_FROM=incoming|APPEND_FROM must be an absolute folder path
target inside source|APPEND_FROM=$VOLUMES/target1|is inside the source folder
startup disk|APPEND_FROM=$CASE/startup-disk|is the whole startup disk
missing folder|APPEND_FROM=$CASE/nowhere|Source folder does not exist
folder and link over files|APPEND_FROM=$INCOMING|WARNING: TARGET1 has 2 path(s) where the source has a folder or a link
CASES
if [ ! -f "$VOLUMES/target1/34/newdir" ] || [ -L "$VOLUMES/target1/34/link.txt" ]; then
  echo "FAIL: a target file in the way of a source folder or link was replaced"; exit 1
fi
if run_mirror APPEND_FROM="$INCOMING" RSYNC_BIN="$CASE/overwriting-rsync"; then
  echo "FAIL: an rsync that ignores --ignore-existing must not append"; exit 1
fi
assert_log 'cannot append safely' "overwriting rsync"
assert_target1_untouched "overwriting rsync"
pass=$((pass + 1)); echo "ok $pass - append refuses unsafe folders, paths openrsync would replace, and an rsync that overwrites"

# --- source selector -------------------------------------------------------
SELECTOR="$SCRIPT_DIR/select_source_and_mirror.command"

# new_selector_case NAME SOURCE_DRIVE: three fake drives alpha, beta, gamma;
# SOURCE_DRIVE/34 holds the authoritative files, the other two hold one
# stale extra file each.
new_selector_case() {
  CASE="$TMP_ROOT/$1"
  VOLUMES="$CASE/Volumes"
  LOGS="$CASE/logs"
  mkdir -p "$VOLUMES/alpha/34" "$VOLUMES/beta/34" "$VOLUMES/gamma/34" "$LOGS"
  printf 'authoritative\n' > "$VOLUMES/$2/34/file.txt"
  for d in alpha beta gamma; do
    [ "$d" = "$2" ] || touch "$VOLUMES/$d/34/stale.txt"
  done
}

run_selector() {
  env VOLUMES_ROOT="$VOLUMES" DRIVE_A=alpha DRIVE_B=beta DRIVE_C=gamma SUBFOLDER=34 \
    STARTUP_DELAY_SEC=0 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 \
    ALLOW_FAKE_VOLUMES=1 LOG_DIR="$LOGS" LOCK_DIR="$CASE/lock" \
    "$@" "$SELECTOR" > "$CASE/output.log" 2>&1 < /dev/null
}

new_selector_case selector_by_number beta
run_selector SOURCE_CHOICE=2 ASSUME_YES=1 || {
  echo "FAIL: selector with SOURCE_CHOICE=2 should succeed"; exit 1;
}
grep -q '^SOURCE : beta/34' "$CASE/output.log" || {
  echo "FAIL: selector did not choose beta as the source"; exit 1;
}
assert_file "$VOLUMES/alpha/34/file.txt"
assert_file "$VOLUMES/gamma/34/file.txt"
assert_absent "$VOLUMES/alpha/34/stale.txt"
assert_absent "$VOLUMES/gamma/34/stale.txt"
assert_absent "$VOLUMES/beta/34/stale.txt"
grep -q 'SUCCESS: All 2 attempted target mirror(s) completed' "$CASE/output.log" || {
  echo "FAIL: both other drives should have been mirrored"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - selector: chosen drive is the source, the other two are mirrored"

new_selector_case selector_by_name gamma
run_selector ASSUME_YES=1 SOURCE_CHOICE=gamma || {
  echo "FAIL: selector with a drive name should succeed"; exit 1;
}
grep -q '^SOURCE : gamma/34' "$CASE/output.log" || {
  echo "FAIL: selector did not accept a drive name"; exit 1;
}
assert_file "$VOLUMES/alpha/34/file.txt"
assert_file "$VOLUMES/beta/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - selector: drive name accepted as choice"

new_selector_case selector_dryrun alpha
run_selector SOURCE_CHOICE=1 ASSUME_YES=1 DRYRUN=1 || {
  echo "FAIL: selector dry run should succeed"; exit 1;
}
assert_absent "$VOLUMES/beta/34/file.txt"
assert_file "$VOLUMES/beta/34/stale.txt"
grep -q 'DRYRUN=1' "$CASE/output.log" || {
  echo "FAIL: selector did not report the dry-run mode"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - selector: DRYRUN passes through and changes nothing"

new_selector_case selector_invalid_choice alpha
if run_selector SOURCE_CHOICE=4 ASSUME_YES=1; then
  echo "FAIL: an invalid choice should be refused"; exit 1
fi
grep -q 'SOURCE_CHOICE must be 1, 2, 3' "$CASE/output.log" || {
  echo "FAIL: invalid choice error was not reported"; exit 1;
}
assert_absent "$VOLUMES/beta/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - selector: invalid choice refused before mirroring"

new_selector_case selector_needs_choice alpha
if run_selector ASSUME_YES=1; then
  echo "FAIL: no choice without a terminal should be refused"; exit 1
fi
grep -q 'No source chosen' "$CASE/output.log" || {
  echo "FAIL: missing-choice error was not reported"; exit 1;
}
pass=$((pass + 1)); echo "ok $pass - selector: refuses to guess the source non-interactively"

new_selector_case selector_needs_confirmation alpha
if run_selector SOURCE_CHOICE=1; then
  echo "FAIL: missing confirmation without a terminal should be refused"; exit 1
fi
grep -q 'Confirmation needed' "$CASE/output.log" || {
  echo "FAIL: missing-confirmation error was not reported"; exit 1;
}
assert_absent "$VOLUMES/beta/34/file.txt"
pass=$((pass + 1)); echo "ok $pass - selector: refuses to run unconfirmed non-interactively"

new_selector_case mirror_asks_on_interactive_launch gamma
if command -v script >/dev/null 2>&1 && script -qec true /dev/null >/dev/null 2>&1; then
  # Launching the mirror script itself from a terminal shows the menu first;
  # answers: 3 (gamma), then YES.
  printf '3\nYES\n' | script -qec "env VOLUMES_ROOT='$VOLUMES' SOURCE_VOLUME_NAME=alpha SOURCE_SUBFOLDER=34 \
    TARGET1_VOLUME_NAME=beta TARGET1_SUBFOLDER=34 TARGET2_VOLUME_NAME=gamma TARGET2_SUBFOLDER=34 \
    STARTUP_DELAY_SEC=0 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 ALLOW_FAKE_VOLUMES=1 \
    LOG_DIR='$LOGS' LOCK_DIR='$CASE/lock' '$SCRIPT'" /dev/null > "$CASE/output.log" 2>&1
  grep -q 'which drive is the SOURCE' "$CASE/output.log" || {
    echo "FAIL: interactive launch of the mirror script should show the drive menu"; exit 1;
  }
  grep -q 'SOURCE : gamma/34' "$CASE/output.log" || {
    echo "FAIL: menu choice was not applied"; exit 1;
  }
  assert_file "$VOLUMES/alpha/34/file.txt"
  assert_file "$VOLUMES/beta/34/file.txt"
  [ "$(grep -c 'which drive is the SOURCE' "$CASE/output.log")" = 1 ] || {
    echo "FAIL: the menu must be shown once, not again after the choice"; exit 1;
  }
  pass=$((pass + 1)); echo "ok $pass - mirror script asks for the source on an interactive launch"
  # ASK_SOURCE=0 keeps the configured defaults without asking.
  new_selector_case mirror_ask_disabled alpha
  script -qec "env VOLUMES_ROOT='$VOLUMES' SOURCE_VOLUME_NAME=alpha SOURCE_SUBFOLDER=34 \
    TARGET1_VOLUME_NAME=beta TARGET1_SUBFOLDER=34 TARGET2_VOLUME_NAME=gamma TARGET2_SUBFOLDER=34 \
    STARTUP_DELAY_SEC=0 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 ALLOW_FAKE_VOLUMES=1 ASK_SOURCE=0 \
    LOG_DIR='$LOGS' LOCK_DIR='$CASE/lock' '$SCRIPT'" /dev/null > "$CASE/output.log" 2>&1 < /dev/null
  if grep -q 'which drive is the SOURCE' "$CASE/output.log"; then
    echo "FAIL: ASK_SOURCE=0 should not show the menu"; exit 1
  fi
  assert_file "$VOLUMES/beta/34/file.txt"
  pass=$((pass + 1)); echo "ok $pass - ASK_SOURCE=0 runs the configured defaults without asking"
  new_selector_case mirror_menu_eof alpha
  script -qec "env VOLUMES_ROOT='$VOLUMES' SOURCE_VOLUME_NAME=alpha SOURCE_SUBFOLDER=34 \
    TARGET1_VOLUME_NAME=beta TARGET1_SUBFOLDER=34 TARGET2_VOLUME_NAME=gamma TARGET2_SUBFOLDER=34 \
    STARTUP_DELAY_SEC=0 MIN_SOURCE_ITEMS=1 PAUSE_AT_END=0 ALLOW_FAKE_VOLUMES=1 \
    LOG_DIR='$LOGS' LOCK_DIR='$CASE/lock' '$SCRIPT'" /dev/null > "$CASE/output.log" 2>&1 < /dev/null
  grep -q 'No answer received' "$CASE/output.log" || {
    echo "FAIL: menu without input should stop with a clear error"; exit 1;
  }
  assert_absent "$VOLUMES/beta/34/file.txt"
  pass=$((pass + 1)); echo "ok $pass - menu without input stops instead of looping"
else
  pass=$((pass + 3)); echo "ok $pass - interactive source menu (no script(1); not exercised)"
fi

echo "All $pass behavioral tests passed."
