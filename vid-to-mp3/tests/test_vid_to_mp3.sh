#!/usr/bin/env bash
# Behavioural tests: build tiny videos with ffmpeg, run the script on them, check the MP3s.
set -u

script="$(cd "$(dirname "$0")/.." && pwd)/vid-to-mp3.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

expect() { # description, actual, expected
  if [ "$2" = "$3" ]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1: expected '$3', got '$2'"
    failures=$((failures + 1))
  fi
}

make_video() { # path, audio|silent: a 1 s video, with a 440 Hz tone when audio
  if [ "$2" = audio ]; then
    ffmpeg -loglevel error -f lavfi -i color=c=blue:s=64x64:d=1 \
      -f lavfi -i sine=frequency=440:duration=1 -pix_fmt yuv420p "$1"
  else
    ffmpeg -loglevel error -f lavfi -i color=c=blue:s=64x64:d=1 -pix_fmt yuv420p "$1"
  fi
}

# 1. The output is an audio-only MP3 of the source length; a space and an upper-case extension
#    in the name, as on an iPhone, are handled.
t1="$work/one"
mkdir "$t1"
make_video "$t1/IMG 0001.MOV" audio
bash "$script" "$t1" >/dev/null 2>&1
expect "converted file lands in the mp3 subfolder" "$(ls "$t1/mp3")" "IMG 0001.mp3"
expect "output has one stream, an mp3 audio stream" \
  "$(ffprobe -v error -show_entries stream=codec_name,codec_type -of csv=p=0 "$t1/mp3/IMG 0001.mp3")" \
  "mp3,audio"
duration="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$t1/mp3/IMG 0001.mp3")"
expect "output has the source duration (1 s +/- 0.1)" \
  "$(awk -v d="$duration" 'BEGIN { print (d > 0.9 && d < 1.1) ? "yes" : "no" }')" "yes"

# 2. A folder with a silent video (sorts first, so the run must carry on after its failure), a
#    good video and a non-video: only the good one converts, the failure is reported, the
#    non-video is ignored.
t2="$work/many"
mkdir "$t2"
make_video "$t2/a.MOV" silent
make_video "$t2/b.mov" audio
echo "not a video" >"$t2/notes.txt"
out="$(bash "$script" "$t2" 2>&1)"
rc=$?
expect "exit code is 1 when a file fails" "$rc" "1"
expect "only the video with sound is converted" "$(ls "$t2/mp3")" "b.mp3"
expect "the failing file is named" "$(printf '%s' "$out" | grep -c 'a.MOV')" "1"
expect "non-video files are ignored" "$(printf '%s' "$out" | grep -c 'notes.txt')" "0"

# 3. An existing MP3 is never overwritten, and the skip is reported.
echo old >"$t2/mp3/b.mp3"
out="$(bash "$script" "$t2" 2>&1)"
expect "existing mp3 is left untouched" "$(cat "$t2/mp3/b.mp3")" "old"
expect "the skip is reported" "$(printf '%s' "$out" | grep -c 'b.mp3 already exists')" "1"

# A stand-in ffmpeg for the tests that need an encode that is still going on: it writes its tag (or some
# bytes) to its output file, announces itself, and then waits until it is released, like a long encode.
# Every run gets its own STUB_STARTED / STUB_RELEASE files and STUB_TAG.
stub="$work/stub"
mkdir "$stub"
cat >"$stub/ffmpeg" <<'STUB'
#!/bin/bash
for last; do :; done            # the last argument is the output file
echo "${STUB_TAG:-partial-data}" >"$last"
touch "$STUB_STARTED"
waited=0
while [ ! -e "$STUB_RELEASE" ] && [ "$waited" -lt 200 ]; do sleep 0.1; waited=$((waited + 1)); done
[ -e "$STUB_RELEASE" ]
STUB
chmod +x "$stub/ffmpeg"

wait_for() { # file: wait until it exists (at most 10 s)
  local _
  for _ in $(seq 1 100); do [ -e "$1" ] && return 0; sleep 0.1; done
  return 1
}

start_run() { # tag, folder: run the script with the stand-in ffmpeg in the background; its pid is left in $pid
  rm -f "$work/started-$1" "$work/release-$1"
  STUB_TAG="$1" STUB_STARTED="$work/started-$1" STUB_RELEASE="$work/release-$1" \
    PATH="$stub:$PATH" bash "$script" "$2" >"$work/out-$1" 2>&1 &
  pid=$!
  wait_for "$work/started-$1"
}

descendants() { # pid: every process below it, found with ps
  local kid
  for kid in $(ps -axo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do
    echo "$kid"
    descendants "$kid"
  done
}

stop_tree() { # pid, signal: a Stop that ends the whole run: the script first, then everything below it
  local all kid
  all="$(descendants "$1")"
  kill -s "$2" "$1"
  for kid in $all; do kill -s "$2" "$kid" 2>/dev/null; done
}

stubs_left() { # how many stand-in ffmpegs are still running (give a killed one a moment to go)
  local _ n
  for _ in $(seq 1 20); do
    n="$(pgrep -f "$stub/ffmpeg" | wc -l | tr -d ' ')"
    [ "$n" = 0 ] && break
    sleep 0.1
  done
  echo "$n"
}

# 4. A run that is stopped while ffmpeg is writing leaves no half-written MP3 behind (an existing MP3 is
#    skipped, so one would be skipped for ever), and the next run converts the file.
t4="$work/stopped"
mkdir "$t4"
make_video "$t4/long.MOV" audio
start_run stopped "$t4"
expect "the encode is under way (a partial file exists)" "$(find "$t4/mp3" -mindepth 1 | wc -l | tr -d ' ')" "1"
stop_tree "$pid" TERM
wait "$pid" 2>/dev/null
expect "a stopped run exits with 143" "$?" "143"
expect "after Stop the mp3 folder holds no file at all" "$(find "$t4/mp3" -mindepth 1 | wc -l | tr -d ' ')" "0"
expect "Stop leaves no ffmpeg running" "$(stubs_left)" "0"
bash "$script" "$t4" >/dev/null 2>&1
expect "the next run converts the file instead of skipping it" "$(ls "$t4/mp3")" "long.mp3"
expect "and the result is a real mp3" \
  "$(ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "$t4/mp3/long.mp3")" "mp3"

# 5. Even a run killed outright (no chance to clean up) leaves only a hidden temporary file, named after the
#    run's process id; it is never mistaken for a
#    finished MP3, and the next run removes it.
t5="$work/killed"
mkdir "$t5"
make_video "$t5/clip.MOV" audio
start_run killed "$t5"
stop_tree "$pid" KILL
wait "$pid" 2>/dev/null
expect "a killed run leaves no visible mp3" "$(ls "$t5/mp3")" ""
expect "only a hidden temporary file remains, named after the run" "$(ls -A "$t5/mp3")" ".vid-to-mp3.$pid.mp3.part"
expect "the kill leaves no ffmpeg running" "$(stubs_left)" "0"
bash "$script" "$t5" >/dev/null 2>&1
expect "the next run converts the file and removes the leftover" "$(ls -A "$t5/mp3")" "clip.mp3"

# 6. A failed encode leaves nothing behind either, and the output of a good run is unchanged.
t6="$work/failonly"
mkdir "$t6"
make_video "$t6/silent.MOV" silent
bash "$script" "$t6" >/dev/null 2>&1
expect "a failed encode leaves no file, visible or hidden" "$(find "$t6/mp3" -mindepth 1 | wc -l | tr -d ' ')" "0"

# 7. Two runs on one folder (Terminal and website) do not disturb each other: each writes its own hidden
#    file, the run that finishes first saves its MP3, the other reports the skip and leaves nothing.
t7="$work/twice"
mkdir "$t7"
make_video "$t7/clip.MOV" audio
start_run first "$t7"
pid1=$pid
start_run second "$t7"
pid2=$pid
expect "each run has its own temporary file" \
  "$(find "$t7/mp3" -name '.vid-to-mp3.*.mp3.part' | wc -l | tr -d ' ')" "2"
touch "$work/release-first"
wait "$pid1"
expect "the first run to finish succeeds" "$?" "0"
expect "and its MP3 is whole, not the other run's file" "$(cat "$t7/mp3/clip.mp3")" "first"
touch "$work/release-second"
wait "$pid2"
expect "the other run counts the file as skipped" "$?" "1"
expect "and says so" "$(grep -c 'clip.mp3 already exists, skipped' "$work/out-second")" "1"
expect "the first run's MP3 is not replaced" "$(cat "$t7/mp3/clip.mp3")" "first"
expect "nothing but the MP3 is left" "$(ls -A "$t7/mp3")" "clip.mp3"

# 8. An MP3 that appears while ffmpeg is encoding is not replaced when the encode finishes.
t8="$work/appears"
mkdir "$t8"
make_video "$t8/clip.MOV" audio
start_run appears "$t8"
echo precious >"$t8/mp3/clip.mp3"
touch "$work/release-appears"
wait "$pid"
expect "the run counts the file as skipped" "$?" "1"
expect "the file that appeared meanwhile is kept" "$(cat "$t8/mp3/clip.mp3")" "precious"
expect "the skip is reported" "$(grep -c 'clip.mp3 already exists, skipped' "$work/out-appears")" "1"
expect "nothing but that file is left" "$(ls -A "$t8/mp3")" "clip.mp3"

# 9. A video with a very long file name (up to the 255 bytes a name can have) converts: the temporary name does
#    not depend on the name of the video.
t9="$work/longnames"
mkdir "$t9"
stem251="$(printf '%*s' 251 '' | tr ' ' a)"
if : >"$t9/$stem251.mov" 2>/dev/null; then
  rm "$t9/$stem251.mov"
  for length in 246 251; do
    make_video "$t9/$(printf '%*s' "$length" '' | tr ' ' a).mov" audio
  done
  out="$(bash "$script" "$t9" 2>&1)"
  expect "long names: exit code 0" "$?" "0"
  expect "long names: both videos are converted" "$(find "$t9/mp3" -mindepth 1 | wc -l | tr -d ' ')" "2"
  expect "long names: no complaint" "$(printf '%s' "$out" | grep -c 'too long')" "0"
else
  echo "skip - this file system has no 255-byte file names"
fi

# 10. At the start of a run the temporary file of a run that no longer exists (killed outright) is removed;
#     that of a process that is still alive (this script, and process 1 whoever owns it) and every other
#     file stay.
t10="$work/sweep"
mkdir -p "$t10/mp3"
make_video "$t10/v.MOV" audio
dead="$(bash -c 'echo $$')"
for f in ".vid-to-mp3.$dead.mp3.part" ".vid-to-mp3.$$.mp3.part" ".vid-to-mp3.1.mp3.part" \
  ".vid-to-mp3.abc.mp3.part" ".vid-to-mp3.$dead.mp3" ".v.mp3.part" "keep.mp3"; do
  echo x >"$t10/mp3/$f"
done
bash "$script" "$t10" >/dev/null 2>&1
expect "only the leftover of a dead run is removed" "$(cd "$t10/mp3" && LC_ALL=C ls -A)" \
  "$(printf '%s\n' ".vid-to-mp3.$$.mp3.part" ".vid-to-mp3.1.mp3.part" ".vid-to-mp3.abc.mp3.part" \
    ".vid-to-mp3.$dead.mp3" ".v.mp3.part" "keep.mp3" "v.mp3" | LC_ALL=C sort)"

expect "no ffmpeg stand-in is left running" "$(stubs_left)" "0"

# 11. Ranges keep exactly the seconds asked for. The test video is 10 s: silent for 0-5 s, a tone
#    for 5-10 s, so the cut's length AND its position can be checked. Times may be seconds or
#    M:SS, a side may be left open, and each range gives its own MP3.
names_in() { # the file names in a folder, sorted, each followed by a comma ("" if none)
  local f out=""
  for f in "$1"/*; do
    [ -e "$f" ] && out="$out${f##*/},"
  done
  printf '%s' "$out"
}
duration_of() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1"; }
near() { awk -v v="$1" -v want="$2" 'BEGIN { print (v > want - 0.1 && v < want + 0.1) ? "yes" : "no" }'; }
loudness() { # loud / silent, from the mean volume of the file
  awk -v v="$(ffmpeg -nostdin -hide_banner -i "$1" -af volumedetect -f null - 2>&1 |
    sed -n 's/.*mean_volume: \(-\{0,1\}[0-9.]*\) dB.*/\1/p')" 'BEGIN { print (v != "" && v > -30) ? "loud" : "silent" }'
}
rg="$work/ranges"
mkdir "$rg"
ffmpeg -loglevel error -f lavfi -i color=c=blue:s=64x64:d=10 \
  -f lavfi -i "aevalsrc=if(gt(t\,5)\,0.5*sin(2*PI*440*t)\,0):d=10:s=44100" \
  -pix_fmt yuv420p "$rg/IMG 0004.MOV"
bash "$script" -r 6-9 -r 0:01-0:04 -r 8- -r -2 "$rg" >/dev/null 2>&1
expect "one MP3 per range, named after the range" \
  "$(names_in "$rg/mp3")" \
  "IMG 0004_0s-2s.mp3,IMG 0004_1s-4s.mp3,IMG 0004_6s-9s.mp3,IMG 0004_8s-end.mp3,"
expect "6-9 is 3 s long" "$(near "$(duration_of "$rg/mp3/IMG 0004_6s-9s.mp3")" 3)" "yes"
expect "6-9 is from the tone part" "$(loudness "$rg/mp3/IMG 0004_6s-9s.mp3")" "loud"
expect "0:01-0:04 (M:SS) is 3 s of the silent part" \
  "$(near "$(duration_of "$rg/mp3/IMG 0004_1s-4s.mp3")" 3) $(loudness "$rg/mp3/IMG 0004_1s-4s.mp3")" "yes silent"
expect "8- runs to the end (2 s)" "$(near "$(duration_of "$rg/mp3/IMG 0004_8s-end.mp3")" 2)" "yes"
expect "-2 starts at the beginning (2 s, silent)" \
  "$(near "$(duration_of "$rg/mp3/IMG 0004_0s-2s.mp3")" 2) $(loudness "$rg/mp3/IMG 0004_0s-2s.mp3")" "yes silent"

# 12. Bad ranges: a start past the end of the video would make ffmpeg write an empty MP3 and
#    report success, so it must fail; unusable ranges stop the run before any file is touched.
rb="$work/bad"
mkdir "$rb"
cp "$rg/IMG 0004.MOV" "$rb/a.mov"
out="$(bash "$script" -r 50-60 "$rb" 2>&1)"
rc=$?
expect "a start past the end of the video fails" "$rc" "1"
expect "...and says so" "$(printf '%s' "$out" | grep -c 'starts after the end')" "1"
expect "...and leaves no MP3 behind" "$(names_in "$rb/mp3")" ""
bash "$script" -r 9-3 "$rb" >/dev/null 2>&1
expect "a reversed range is a setup error (exit 2)" "$?" "2"
bash "$script" -r x-5 "$rb" >/dev/null 2>&1
expect "a range that is not a time is a setup error (exit 2)" "$?" "2"
bash "$script" -r 1:00-1:05 "$rb" >/dev/null 2>&1
expect "1:00 means one minute: past the end of this 10 s video" "$?" "1"
bash "$script" -r "" "$rb" >/dev/null 2>&1
expect "an empty range is a setup error, not a whole-video conversion (exit 2)" "$?" "2"
bash "$script" -r "" -r 6-8 "$rb" >/dev/null 2>&1
expect "an empty range among others is refused too (exit 2)" "$?" "2"
expect "setup errors write nothing" "$([ -d "$rb/mp3" ] && echo yes || echo no)" "no"

# 13. A single video can be named instead of a folder; its neighbours are left alone.
rs="$work/single"
mkdir "$rs"
cp "$rg/IMG 0004.MOV" "$rs/one.MOV"
cp "$rg/IMG 0004.MOV" "$rs/two.MOV"
bash "$script" -r 6-9 "$rs/one.MOV" >/dev/null 2>&1
expect "a file target converts only that file" "$(ls "$rs/mp3")" "one_6s-9s.mp3"

# 14. Ranges are written through the same temporary file as whole videos: a ranged run that is stopped while
#     ffmpeg is writing leaves no MP3 at all: at most the hidden temporary file, which the next run removes.
#     (The stand-in ffmpeg writes to its LAST argument, as the real one is called.)
rt="$work/ranged-stopped"
mkdir "$rt"
cp "$rg/IMG 0004.MOV" "$rt/long.MOV"
rm -f "$work/started-rt" "$work/release-rt"
STUB_TAG=rt STUB_STARTED="$work/started-rt" STUB_RELEASE="$work/release-rt" \
  PATH="$stub:$PATH" bash "$script" -r 1-3 "$rt" >"$work/out-rt" 2>&1 &
pid=$!
wait_for "$work/started-rt"
expect "a ranged encode writes the hidden temporary file, named after the run" "$(ls -A "$rt/mp3")" ".vid-to-mp3.$pid.mp3.part"
stop_tree "$pid" TERM
wait "$pid" 2>/dev/null
expect "a stopped ranged run exits with 143" "$?" "143"
expect "after Stop the mp3 folder holds no file at all" "$(find "$rt/mp3" -mindepth 1 | wc -l | tr -d ' ')" "0"
expect "no ffmpeg stand-in is left running after the ranged Stop" "$(stubs_left)" "0"

# 15. --join: one MP3 per video with the ranges back to back, in the order given. The silent
#    range (1-3) and the tone range (6-8) tell the order apart.
part_loudness() { # file start length: loud / silent for that part of the file
  ffmpeg -nostdin -loglevel error -y -ss "$2" -t "$3" -i "$1" "$work/part.wav" && loudness "$work/part.wav"
}
jn="$work/join"
mkdir "$jn"
cp "$rg/IMG 0004.MOV" "$jn/a.MOV"
bash "$script" -r 1-3 -r 6-8 --join "$jn" >/dev/null 2>&1
expect "joined ranges make one MP3, named after all of them" "$(names_in "$jn/mp3")" "a_1s-3s_6s-8s.mp3,"
joined="$jn/mp3/a_1s-3s_6s-8s.mp3"
expect "the joined length is the sum of the ranges (4 s)" "$(near "$(duration_of "$joined")" 4)" "yes"
expect "ranges are joined in the order given (silent, then tone)" \
  "$(part_loudness "$joined" 0.2 1.5) $(part_loudness "$joined" 2.2 1.5)" "silent loud"
bash "$script" -r 6-8 -r 1-3 -j "$jn" >/dev/null 2>&1
expect "the reverse order gives the reverse result (tone, then silent)" \
  "$(part_loudness "$jn/mp3/a_6s-8s_1s-3s.mp3" 0.2 1.5) $(part_loudness "$jn/mp3/a_6s-8s_1s-3s.mp3" 2.2 1.5)" "loud silent"
bash "$script" -r 1-3 -r 50-60 -j "$jn" >/dev/null 2>&1
expect "a joined range starting past the end fails the whole video" \
  "$? $([ -e "$jn/mp3/a_1s-3s_50s-60s.mp3" ] && echo file || echo none)" "1 none"
bash "$script" -j "$jn" >/dev/null 2>&1
expect "--join without any -r is a setup error (exit 2)" "$?" "2"

# 16. A joined run is written through the temporary file as well: stopped while ffmpeg is writing, it leaves
#     no file at all.
jt="$work/joined-stopped"
mkdir "$jt"
cp "$rg/IMG 0004.MOV" "$jt/long.MOV"
rm -f "$work/started-jt" "$work/release-jt"
STUB_TAG=jt STUB_STARTED="$work/started-jt" STUB_RELEASE="$work/release-jt" \
  PATH="$stub:$PATH" bash "$script" -r 1-3 -r 6-8 -j "$jt" >"$work/out-jt" 2>&1 &
pid=$!
wait_for "$work/started-jt"
expect "a joined encode writes the hidden temporary file, named after the run" "$(ls -A "$jt/mp3")" ".vid-to-mp3.$pid.mp3.part"
stop_tree "$pid" TERM
wait "$pid" 2>/dev/null
expect "a stopped joined run exits with 143" "$?" "143"
expect "after Stop the mp3 folder holds no file at all" "$(find "$jt/mp3" -mindepth 1 | wc -l | tr -d ' ')" "0"
expect "no ffmpeg stand-in is left running after the joined Stop" "$(stubs_left)" "0"

[ "$failures" -eq 0 ] || exit 1
