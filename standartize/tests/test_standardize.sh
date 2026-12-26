#!/bin/bash
# Behavioural tests for Standardize-720p30-macOS-v1.sh
# Generates small synthetic videos with ffmpeg in a temp folder and checks
# every safety rule of the script. Runs on macOS and Linux (CI).
#
#   ./standartize/tests/test_standardize.sh
#
# Requires: bash, ffmpeg, ffprobe. Takes about 1-2 minutes.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../Standardize-720p30-macOS-v1.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/stdtest.XXXXXX")"
PASS=0; FAIL=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

ok()   { PASS=$((PASS+1)); echo "  PASS  $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $*"; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }

gen() { # gen <out> <size> <rate> <seconds> <vcodec> [acodec|none]
  local out="$1" size="$2" rate="$3" secs="$4" vc="$5" ac="${6:-aac}"
  mkdir -p "$(dirname "$out")"
  if [ "$ac" = "none" ]; then
    ffmpeg -v error -y -f lavfi -i "testsrc2=s=${size}:r=${rate}" -t "$secs" -c:v "$vc" -pix_fmt yuv420p "$out"
  else
    ffmpeg -v error -y -f lavfi -i "testsrc2=s=${size}:r=${rate}" -f lavfi -i "sine=f=440" \
      -t "$secs" -c:v "$vc" -pix_fmt yuv420p -c:a "$ac" "$out"
  fi
}

props() { # prints "codec,width,height,fps_num/den,audio"
  local v a
  v=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,avg_frame_rate -of csv=p=0 "$1" 2>/dev/null)
  a=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$1" 2>/dev/null)
  echo "${v},${a:-none}"
}

newest() { find "$1" -maxdepth 1 -name "$2" -type f -print0 | xargs -0 ls -t | head -1; }  # newest log file

snapshot() { # sorted "size path" list of every file (content-change detector)
  find "$1" -type f ! -name '.DS_Store' -exec sh -c 'for f; do printf "%s %s\n" "$(wc -c < "$f" | tr -d " ")" "$f"; done' _ {} + | sort
}

is_std() { case "$(props "$1")" in h264,1280,720,30/1,*) return 0 ;; *) return 1 ;; esac; }
has_aac() { case "$(props "$1")" in *,aac) return 0 ;; *) return 1 ;; esac; }
csv_has() { grep -q "$2" "$1"; }
csv_single_status() { # csv name status: exactly one row for name, with that status
  [ "$(grep -c "$2" "$1")" = 1 ] && grep "$2" "$1" | grep -q ",$3,"
}
not_grep() { ! grep -q "$1" "$2"; }
no_tmp_left() { [ -z "$(find "$1" -name '*__std720tmp__*' -o -name '*__std1080tmp__*')" ]; }

run() { "$SCRIPT" "$@" >"$WORK/out.txt" 2>&1; echo $? > "$WORK/rc"; }
rc() { cat "$WORK/rc"; }

if ! command -v ffmpeg >/dev/null || ! command -v ffprobe >/dev/null; then echo "ffmpeg/ffprobe required"; exit 1; fi
[ -x "$SCRIPT" ] || chmod +x "$SCRIPT"

# ---------------------------------------------------------------------------
echo "== fixtures"
SRC="$WORK/videos [1]"          # glob characters on purpose
LOGS="$WORK/logs"
gen "$SRC/sub dir/a1080.mp4"           1920x1080 30    4 libx264           # the old 1080p30 standard
gen "$SRC/sub dir/a1080.mkv"           1920x1080 25    3 libx264 libopus   # name collision with a1080.mp4
gen "$SRC/deep/ünï 'q'/big 4k60.mov"   3840x2160 60    2 libx264
gen "$SRC/portrait_noaudio.avi"        720x1280  29.97 3 mpeg4 none
gen "$SRC/compliant.mp4"               1280x720  30    2 libx264
# Full-range flag (yuvj420p): same sampling, must count as compliant.
ffmpeg -v error -y -f lavfi -i "testsrc2=s=1280x720:r=30" -f lavfi -i "sine=f=440" \
  -t 2 -c:v libx264 -pix_fmt yuvj420p -color_range pc -c:a aac "$SRC/compliant_fullrange.mp4"
gen "$WORK/full.mp4"                   1920x1080 30    8 libx264
head -c 3000 "$SRC/sub dir/a1080.mp4" > "$SRC/broken.mp4"
echo "notes" > "$SRC/notes.txt"
cp "$SRC/compliant.mp4" "$SRC/old.__standardizing__.abc.mp4"
cp "$SRC/compliant.mp4" "$SRC/leftover.__std1080tmp__.mp4"   # temp file of an interrupted v1.1 run
COMPLIANT_BEFORE="$(snapshot "$SRC" | grep 'compliant')"

# ---------------------------------------------------------------------------
echo "== 1. dry run changes nothing"
BEFORE="$(snapshot "$SRC")"
run --dry-run "$SRC" "$LOGS"
check "dry run exits 0"                       [ "$(rc)" = 0 ]
check "dry run leaves files unchanged"        [ "$BEFORE" = "$(snapshot "$SRC")" ]
check "legacy 1080p temp file not planned"    not_grep "leftover" "$WORK/out.txt"
check "plan: 4 to convert"                    grep -q "To convert *: 4 " "$WORK/out.txt"
check "plan: 2 already compliant"             grep -q "Already compliant/skip : 2" "$WORK/out.txt"
check "plan: 1 unreadable"                    grep -q "Unreadable (kept as-is): 1" "$WORK/out.txt"
check "plan lists old-script leftover"        grep -q "old.__standardizing__.abc.mp4" "$WORK/out.txt"
check "dry run writes a CSV plan"             csv_has "$(newest "$LOGS" '*.csv')" "DRYRUN_CONVERT"
check "lock released after dry run"           [ ! -d "$LOGS/.standardize.lock" ]

# ---------------------------------------------------------------------------
echo "== 2. full conversion"
run --yes "$SRC" "$LOGS"
CSV="$(newest "$LOGS" '*.csv')"
check "run exits 0"                           [ "$(rc)" = 0 ]
check "1080p mp4 downscaled in place"         is_std "$SRC/sub dir/a1080.mp4"
check "mkv -> collision-safe _720p30.mp4"     is_std "$SRC/sub dir/a1080_720p30.mp4"
check "mkv original deleted"                  [ ! -e "$SRC/sub dir/a1080.mkv" ]
check "4K60 mov downscaled to 720p30"         is_std "$SRC/deep/ünï 'q'/big 4k60.mp4"
check "mov original deleted"                  [ ! -e "$SRC/deep/ünï 'q'/big 4k60.mov" ]
check "portrait avi -> 720p30 mp4"            is_std "$SRC/portrait_noaudio.mp4"
check "avi original deleted"                  [ ! -e "$SRC/portrait_noaudio.avi" ]
check "audio kept as AAC"                     has_aac "$SRC/sub dir/a1080_720p30.mp4"
check "no-audio source stays without audio"   [ "$(props "$SRC/portrait_noaudio.mp4" | cut -d, -f5)" = none ]
check "compliant files untouched"             [ "$COMPLIANT_BEFORE" = "$(snapshot "$SRC" | grep 'compliant')" ]
check "full-range 720p file skipped"          csv_single_status "$CSV" 'compliant_fullrange.mp4' SKIPPED_COMPLIANT
check "broken file kept"                      [ -e "$SRC/broken.mp4" ]
check "old-script leftover kept"              [ -e "$SRC/old.__standardizing__.abc.mp4" ]
check "non-video file kept"                   [ -e "$SRC/notes.txt" ]
check "no temp files left"                    no_tmp_left "$SRC"
check "legacy 1080p temp file cleaned up"     [ ! -e "$SRC/leftover.__std1080tmp__.mp4" ]
check "CSV: 4 CONVERTED rows"                 [ "$(grep -c ',CONVERTED,' "$CSV")" = 4 ]
check "CSV: FAILED_UNREADABLE row"            csv_has "$CSV" "FAILED_UNREADABLE"
check "CSV: SKIPPED_COMPLIANT row"            csv_has "$CSV" "SKIPPED_COMPLIANT"
check "progress line was printed"             grep -q "\] .*%.* ETA [0-9]" "$WORK/out.txt"
check "relative paths shown (glob-safe)"      grep -q "\] sub dir/a1080.mkv" "$WORK/out.txt"
check "lock released after run"               [ ! -d "$LOGS/.standardize.lock" ]

# ---------------------------------------------------------------------------
echo "== 3. re-run is a no-op"
BEFORE="$(snapshot "$SRC")"
run --yes "$SRC" "$LOGS"
check "re-run exits 0"                        [ "$(rc)" = 0 ]
check "re-run reports nothing to convert"     grep -q "Nothing to convert" "$WORK/out.txt"
check "re-run changes nothing"                [ "$BEFORE" = "$(snapshot "$SRC")" ]

# ---------------------------------------------------------------------------
echo "== 4. failed validation keeps the original"
V2="$WORK/v2"; mkdir -p "$V2"
ffmpeg -v error -y -i "$WORK/full.mp4" -c copy -movflags +faststart "$WORK/fs.mp4"
head -c $(( $(wc -c < "$WORK/fs.mp4") / 2 )) "$WORK/fs.mp4" > "$V2/half.mp4"   # header OK, second half missing
HALF_SIZE=$(wc -c < "$V2/half.mp4")
run --yes "$V2" "$LOGS"
CSV="$(newest "$LOGS" '*.csv')"
check "truncated file kept, unchanged"        [ "$(wc -c < "$V2/half.mp4")" = "$HALF_SIZE" ]
check "CSV: FAILED_VALIDATION"                csv_has "$CSV" "FAILED_VALIDATION"
check "reason is duration mismatch"           csv_has "$CSV" "duration mismatch"
check "no temp files left"                    no_tmp_left "$V2"
check "ffmpeg error log written"              [ -s "$(newest "$LOGS" '*_ffmpeg-errors.log')" ]
check "CSV: reason_code column is last"       head -1 "$CSV" | grep -q ',reason,reason_code$'
check "CSV: reason code duration"             grep 'half.mp4' "$CSV" | grep -q ',duration$'
check "summary groups failures by reason"     grep -q "by reason: duration 1" "$WORK/out.txt"
STD_EVENTS=1 run --yes "$V2" "$LOGS"
check "RESULT ends with the reason code"      grep -q $'^@@RESULT\t1\tFAILED_VALIDATION\t.*\tduration$' "$WORK/out.txt"

# ---------------------------------------------------------------------------
echo "== 4b. --only-list (the app's Retry failed)"
cp "$WORK/full.mp4" "$V2/other.mp4"                 # not listed: must stay untouched
printf 'half.mp4\nmissing.mp4\n' > "$WORK/retry.txt"
run --yes --only-list "$WORK/retry.txt" "$V2" "$LOGS"
CSV="$(newest "$LOGS" '*.csv')"
check "the listed file was processed"         [ "$(grep -c ',FAILED_VALIDATION,' "$CSV")" = 1 ]
check "the unlisted file is not in the CSV"   not_grep 'other.mp4' "$CSV"
check "unlisted file untouched"               [ "$(props "$V2/other.mp4" | cut -d, -f2)" = 1920 ]
check "found-count is reported"               grep -q "1 of 2 listed file(s) found" "$WORK/out.txt"
printf 'nothing-here.mp4\n' > "$WORK/none.txt"
STD_EVENTS=1 run --yes --only-list "$WORK/none.txt" "$V2" "$LOGS"
check "no listed file found -> exit 0"       [ "$(rc)" = 0 ]
check "no listed file found -> DONE empty"    grep -q $'^@@DONE\tempty' "$WORK/out.txt"
run --yes --only-list "$WORK/does-not-exist.txt" "$V2" "$LOGS"
check "unreadable list refused (exit 2)"      [ "$(rc)" = 2 ]
rm -f "$V2/other.mp4"

# ---------------------------------------------------------------------------
echo "== 5. --keep-originals"
V3="$WORK/v3"; mkdir -p "$V3"; cp "$WORK/full.mp4" "$V3/clip.mp4"; cp "$SRC/compliant.mp4" "$V3/other.mkv" 2>/dev/null
run --yes --jobs 1 --keep-originals "$V3" "$LOGS"
check "one video: progress line with file ETA" grep -q "file ETA" "$WORK/out.txt"
check "original mp4 kept"                     [ -e "$V3/clip.mp4" ] && [ "$(props "$V3/clip.mp4" | cut -d, -f2)" = 1920 ]
check "standard copy created"                 is_std "$V3/clip_720p30.mp4"
run --yes --keep-originals "$V3" "$LOGS"
check "re-run skips when copy exists"         grep -q "Nothing to convert" "$WORK/out.txt"

# ---------------------------------------------------------------------------
echo "== 6. single-instance lock"
V4="$WORK/v4"; mkdir -p "$V4"; cp "$WORK/full.mp4" "$V4/clip.mp4"
mkdir -p "$LOGS/.standardize.lock"; echo $$ > "$LOGS/.standardize.lock/pid"      # live PID
run --yes "$V4" "$LOGS"
check "refuses while another run is active"   [ "$(rc)" = 1 ] && grep -q "Another run is already active" "$WORK/out.txt"
check "file untouched while locked"           [ "$(props "$V4/clip.mp4" | cut -d, -f2)" = 1920 ]
echo 999999 > "$LOGS/.standardize.lock/pid"                                        # dead PID = stale lock
run --yes "$V4" "$LOGS"
check "stale lock is recovered"               [ "$(rc)" = 0 ] && is_std "$V4/clip.mp4"

# ---------------------------------------------------------------------------
echo "== 7. interruption (SIGTERM mid-file)"
V5="$WORK/v5"; mkdir -p "$V5"
gen "$V5/[x] long.mp4" 1920x1080 30 90 libx264
LONG_SIZE=$(wc -c < "$V5/[x] long.mp4")
"$SCRIPT" --yes "$V5" "$LOGS" >"$WORK/int.txt" 2>&1 &
PID=$!
for _ in $(seq 1 60); do [ -n "$(find "$V5" -name '*__std720tmp__*')" ] && break; sleep 0.5; done
sleep 1
kill -TERM "$PID"; wait "$PID"; RC=$?
sleep 1
check "exit code 130 on interrupt"            [ "$RC" = 130 ]
check "original intact after interrupt"       [ "$(wc -c < "$V5/[x] long.mp4")" = "$LONG_SIZE" ]
check "partial temp file removed"             no_tmp_left "$V5"
check "lock released after interrupt"         [ ! -d "$LOGS/.standardize.lock" ]
check "no ffmpeg left running on it"          sh -c '! pgrep -f "[l]ong[.][0-9]*[.]__std720tmp__" >/dev/null'

# ---------------------------------------------------------------------------
echo "== 8. custom standard (settings from the app / --size --fps)"
V6="$WORK/v6"; mkdir -p "$V6"
gen "$V6/clip.mov" 1280x720 25 3 libx264
STD_WIDTH=1920 STD_HEIGHT=1080 STD_FPS=60 STD_AUDIO_BITRATE=128k run --yes --keep-originals "$V6" "$LOGS"
check "env settings: 1920x1080 at 60 fps"     [ "$(props "$V6/clip_1080p60.mp4" | cut -d, -f1-4)" = "h264,1920,1080,60/1" ]
check "keep-originals suffix follows setting" [ -e "$V6/clip.mov" ]
run --yes --size 854x480 --fps 24 "$V6" "$LOGS"
check "--size/--fps: 854x480 at 24 fps"       [ "$(props "$V6/clip.mp4" | cut -d, -f1-4)" = "h264,854,480,24/1" ]
check "a 1080p60 file is not 480p24-compliant" [ "$(props "$V6/clip_1080p60.mp4" | cut -d, -f2)" = 854 ]

echo "== 9. invalid settings are refused before anything changes"
V7="$WORK/v7"; mkdir -p "$V7"; cp "$WORK/full.mp4" "$V7/clip.mp4"
BEFORE="$(snapshot "$V7")"
for bad_env in "STD_WIDTH=1281" "STD_FPS=29.97" "STD_FPS=0" "STD_AUDIO_BITRATE=loud" "STD_VBR_MIN_K=9000" "STD_X264_CRF=99" "STD_NO_GROW=yes" "STD_JOBS=0" "STD_JOBS=two"; do
  env "$bad_env" "$SCRIPT" --yes "$V7" "$LOGS" >"$WORK/out.txt" 2>&1; r=$?
  check "refuses $bad_env (exit 2)"           [ "$r" = 2 ]
done
check "nothing changed by refused runs"       [ "$BEFORE" = "$(snapshot "$V7")" ]
check "no lock left by refused runs"          [ ! -d "$LOGS/.standardize.lock" ]

echo "== 10. machine-readable events (STD_EVENTS=1, used by the app)"
STD_EVENTS=1 run --yes "$V7" "$LOGS"
ev() { grep -q "^@@$1" "$WORK/out.txt"; }
check "START event"                           ev "START"
check "SCAN events"                           ev "SCAN"
check "PLAN event (1 to convert)"             grep -q $'^@@PLAN\t1\t1\t' "$WORK/out.txt"
check "FILE event"                            ev "FILE"
check "PROG events"                           ev "PROG"
check "RESULT CONVERTED"                      grep -q $'^@@RESULT\t1\tCONVERTED\t' "$WORK/out.txt"
check "SUMMARY event"                         ev "SUMMARY"
check "DONE complete"                         grep -q $'^@@DONE\tcomplete\t' "$WORK/out.txt"
check "no terminal progress bar in event mode" not_grep " ETA [0-9]" "$WORK/out.txt"
STD_EVENTS=1 run --yes "$V7" "$LOGS"
check "DONE nothing on re-run"                grep -q $'^@@DONE\tnothing' "$WORK/out.txt"
run --yes "$V7" "$LOGS"
check "no @@ lines without STD_EVENTS"        not_grep "^@@" "$WORK/out.txt"

# ---------------------------------------------------------------------------
echo "== 11. size forecast and STD_NO_GROW (dry runs: CI has no hardware encoder)"
V8="$WORK/v8"; mkdir -p "$V8"
ffmpeg -v error -y -f lavfi -i "testsrc2=s=1920x1080:r=30" -f lavfi -i "sine=f=440" -t 6 \
  -c:v libx264 -b:v 500k -pix_fmt yuv420p -c:a aac "$V8/low.mp4"       # below the 1500 kb/s minimum
between() { [ "${1:-0}" -gt "$2" ] && [ "${1:-0}" -lt "$3" ]; }
plan_pred() { grep $'^@@PLAN' "$WORK/out.txt" | cut -f9; }
STD_EVENTS=1 run --dry-run "$V8" "$LOGS"
P_FREE=$(plan_pred)
check "plan prints the predicted size"        grep -q "Predicted new size" "$WORK/out.txt"
# 6 s x (1500 + 160) kb/s / 8 = 1 245 000 bytes
check "PLAN predicts min-bitrate size"        between "$P_FREE" 1150000 1350000
check "dry-run CSV out_bytes = prediction"    grep -q ",$P_FREE,,,no," "$(newest "$LOGS" '*.csv')"
STD_NO_GROW=1 STD_EVENTS=1 run --dry-run "$V8" "$LOGS"
P_CAP=$(plan_pred)
check "STD_NO_GROW predicts a smaller file"   between "$P_CAP" 0 $((P_FREE * 2 / 3))
check "CSV notes the capped bitrate"          grep -q "bitrate capped at source" "$(newest "$LOGS" '*.csv')"
check "mode line shows no_grow=1"             grep -q "no_grow=1" "$WORK/out.txt"

# ---------------------------------------------------------------------------
echo "== 12. example videos at size percentiles (dry run)"
V9="$WORK/v9"; mkdir -p "$V9/sub dir"
gen "$V9/a.mkv"         320x180  30 2  libx264
gen "$V9/sub dir/b.mkv" 640x360  30 4  libx264
gen "$V9/c.mkv"         1280x720 25 45 libx264
cp "$SRC/compliant.mp4" "$V9/done.mp4"                       # already standard: not an example
BEFORE="$(snapshot "$V9")"
STD_EVENTS=1 TMPDIR="$WORK" run --dry-run --encoder x264 "$V9" "$LOGS"
grep $'^@@EXAMPLE' "$WORK/out.txt" > "$WORK/examples.txt"
# nearest rank of 3 files: p50 -> 2nd by size, p75..p99 -> 3rd
check "one EXAMPLE per distinct video"        [ "$(cut -f2 "$WORK/examples.txt" | tr '\n' ' ')" = "50 75,90,95,99 " ]
check "examples are the right files"          [ "$(cut -f10 "$WORK/examples.txt" | tr '\n' '|')" = "sub dir/b.mkv|c.mkv|" ]
check "short video: whole file test-encoded"  [ "$(sed -n 1p "$WORK/examples.txt" | cut -f7)" = whole ]
check "long video: parts test-encoded"        [ "$(sed -n 2p "$WORK/examples.txt" | cut -f7)" = sample ]
check "examples change no source file"        [ "$BEFORE" = "$(snapshot "$V9")" ]
check "test-encode files removed"             [ -z "$(find "$WORK" -maxdepth 1 -name 'stdconv-sample.*')" ]
check "examples printed as text"              grep -q "p75/p90/p95/p99: .*c.mkv" "$WORK/out.txt"
EST=$(sed -n 2p "$WORK/examples.txt" | cut -f4)
run --yes --encoder x264 "$V9" "$LOGS"
REAL=$(wc -c < "$V9/c.mp4" | tr -d ' ')
check "estimate within 15 % of the real size ($EST vs $REAL)" between "$EST" $((REAL * 85 / 100)) $((REAL * 115 / 100))
gen "$V9/long.mkv" 1920x1080 60 45 libx264
TMPDIR="$WORK" "$SCRIPT" --dry-run --size 3840x2160 --encoder x264 "$V9" "$LOGS" >"$WORK/int.txt" 2>&1 &
PID=$!
for _ in $(seq 1 60); do [ -n "$(find "$WORK" -maxdepth 1 -name 'stdconv-sample.*')" ] && break; sleep 0.5; done
kill -TERM "$PID"; wait "$PID"; RC=$?
check "stop during test encodes exits 130"    [ "$RC" = 130 ]
check "stop removes the test-encode file"     [ -z "$(find "$WORK" -maxdepth 1 -name 'stdconv-sample.*')" ]
check "stop releases the lock"                [ ! -d "$LOGS/.standardize.lock" ]

# ---------------------------------------------------------------------------
echo "== 13. several videos at the same time"
V10="$WORK/v10"; mkdir -p "$V10"
# three sources with one stem: they must end up in three different files
gen "$V10/clip.mov" 640x360 25 6 libx264
gen "$V10/clip.mkv" 640x360 25 7 libx264
gen "$V10/clip.avi" 640x360 25 8 mpeg4
cp "$V2/half.mp4" "$V10/half.mp4"                            # fails validation next to good ones
gen "$V10/last.mkv" 640x360 25 3 libx264 none
# most videos running at once, from the order of FILE (+1) and RESULT (-1) events
peak() { awk -F'\t' '$1=="@@FILE"{n++; if(n>m)m=n} $1=="@@RESULT"{n--} END{print m+0, n+0}' "$WORK/out.txt"; }
secs() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null | awk '{printf "%d", $1+0.5}'; }
STD_EVENTS=1 run --yes --jobs 3 "$V10" "$LOGS"
CSV="$(newest "$LOGS" '*.csv')"
check "never more than 3 at once, all finished" [ "$(peak)" = "3 0" ]
check "exit 1: one of them failed"            [ "$(rc)" = 1 ]
check "same-stem sources give three files"    [ "$(for f in "$V10"/clip*.mp4; do secs "$f"; echo; done | sort -n | tr '\n' ' ')" = "6 7 8 " ]
check "same-stem originals deleted"           [ ! -e "$V10/clip.mov" ] && [ ! -e "$V10/clip.mkv" ] && [ ! -e "$V10/clip.avi" ]
check "the failed one is kept, unchanged"     [ "$(wc -c < "$V10/half.mp4")" = "$HALF_SIZE" ]
check "CSV: one row per video"                [ "$(grep -c ',CONVERTED,' "$CSV") $(grep -c ',FAILED_VALIDATION,' "$CSV") $(wc -l < "$CSV" | tr -d ' ')" = "4 1 6" ]
check "RESULT numbers are 1-5, once each"     [ "$(grep '^@@RESULT' "$WORK/out.txt" | cut -f2 | sort -n | tr '\n' ' ')" = "1 2 3 4 5 " ]
check "PROG names more than one video"        [ "$(grep '^@@PROG' "$WORK/out.txt" | cut -f9 | sort -u | wc -l)" -gt 1 ]
check "no temp files left"                    no_tmp_left "$V10"

V11="$WORK/v11"; mkdir -p "$V11"
gen "$V11/one.mkv" 640x360 25 3 libx264; gen "$V11/two.mkv" 640x360 25 3 libx264
STD_EVENTS=1 run --yes --jobs 1 --keep-originals "$V11" "$LOGS"
check "--jobs 1 converts one at a time"       [ "$(peak)" = "1 0" ]

for n in 1 2 3; do cp "$V5/[x] long.mp4" "$V11/long$n.mp4"; done
BEFORE="$(snapshot "$V11")"
"$SCRIPT" --yes --jobs 3 --keep-originals "$V11" "$LOGS" >"$WORK/int.txt" 2>&1 &
PID=$!
for _ in $(seq 1 120); do [ "$(find "$V11" -name '*__std720tmp__*' | wc -l)" -ge 3 ] && break; sleep 0.25; done
check "three conversions were running"        [ "$(find "$V11" -name '*__std720tmp__*' | wc -l)" -eq 3 ]
kill -TERM "$PID"; wait "$PID"; RC=$?
check "stop with three running exits 130"     [ "$RC" = 130 ]
check "stop leaves every file as it was"      [ "$BEFORE" = "$(snapshot "$V11")" ]
check "stop ends every ffmpeg"                sh -c '! pgrep -f "[l]ong[0-9][.][0-9]*[.]__std720tmp__" >/dev/null'
check "stop releases the lock"                [ ! -d "$LOGS/.standardize.lock" ]

# ---------------------------------------------------------------------------
echo
echo "Result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
