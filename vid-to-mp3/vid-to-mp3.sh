#!/usr/bin/env bash
# Extract the audio of videos (iPhone .MOV, .mp4, .m4v) into MP3 files in the subfolder "mp3" of
# the target folder, using ffmpeg. Whole videos by default, or only the time ranges you name.
#
# Usage: vid-to-mp3.sh [-r START-END]... [-j] [target]
#   target  a folder (every video in it) or one video file; default: the input folder
#   -r      keep only START-END of each video; repeat it for several ranges, one MP3 per range.
#           Times are seconds (15, 15.5), M:SS or H:MM:SS. Leave a side empty for "from the
#           start" (-20) or "to the end" (15-).
#   -j      join all the ranges of a video into ONE MP3, in the order given (needs -r)
# Exit:  0 all converted | 1 a file failed or was skipped, or no videos found | 2 setup problem |
#        130 interrupted (Ctrl-C) | 143 terminated (kill, hang-up, Stop in the website)
set -u

DEFAULT_TARGET="$HOME/Projects/public-mini-projects/vid-to-mp3/input"
OUT_SUBFOLDER="mp3"

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

# Seconds for a time like 90, 1:30 or 1:02:03.5, trimmed to millisecond precision.
to_seconds() {
  awk -v t="$1" 'BEGIN {
    n = split(t, p, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + p[i]
    s = sprintf("%.3f", s); sub(/0+$/, "", s); sub(/\.$/, "", s); print s
  }'
}

is_time() {
  printf '%s' "$1" | grep -Eq '^[0-9]+(:[0-9]{1,2}){0,2}(\.[0-9]+)?$'
}

# ffmpeg writes to a hidden temporary name and the finished file is renamed into place, so an
# interrupted run (Stop, Ctrl-C, a kill, a power cut) can never leave a half-written "name.mp3":
# an existing MP3 is skipped on the next run, so such a file would be skipped for ever.
# The temporary name holds this run's process id, not the video's name: it is never longer than
# the MP3's own name (a file name is at most 255 bytes), and two runs on one folder never touch
# each other's file.
current_tmp=""
cleanup() {
  [ -z "$current_tmp" ] || rm -f "$current_tmp"
}

# already_there VIDEO MP3: says so and returns 0 when MP3 exists. An existing MP3 is never replaced
# (checked again after the encode, as one can appear meanwhile).
already_there() {
  [ -e "$2" ] || return 1
  echo "${1##*/}: $2 already exists, skipped" >&2
}

# starts_past_end VIDEO START LABEL: says so and returns 0 when START is past the end of the
# video; ffmpeg would write an empty MP3 and exit 0.
starts_past_end() {
  local length
  { [ -n "$2" ] && command -v ffprobe >/dev/null 2>&1; } || return 1
  length="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null)"
  printf '%s' "$length" | grep -Eq '^[0-9]+(\.[0-9]+)?$' || return 1
  awk -v s="$2" -v d="$length" 'BEGIN { exit !(s >= d) }' || return 1
  echo "${1##*/}: range $3 starts after the end of the video ($(to_seconds "$length") s)" >&2
}

# encode VIDEO MP3 FFMPEG-ARGS...: ffmpeg into the hidden temporary file, renamed to MP3 when it is
# done, then one report line; returns 1 when no MP3 was written.
# Only an earlier run with the same process id can have left a file under the temporary name; ffmpeg's
# -n would exit 0 and keep it as the result, so start clean. -vn drops the video; -q:a 2 is variable bit
# rate, about 190 kbit/s; -f mp3 because the temporary name does not end in .mp3. The output file stays
# the LAST argument.
encode() {
  local video="$1" mp3="$2" err status=0
  shift 2
  mkdir -p "${mp3%/*}"
  current_tmp="${mp3%/*}/.vid-to-mp3.$$.mp3.part"
  rm -f "$current_tmp"
  if err="$(ffmpeg -nostdin -hide_banner -loglevel error -n "$@" -vn -c:a libmp3lame -q:a 2 -f mp3 "$current_tmp" 2>&1)"; then
    # Another run or the user may have saved this MP3 while ffmpeg was encoding: keep theirs.
    if [ -e "$mp3" ]; then
      echo "${video##*/}: $mp3 already exists, skipped" >&2
      status=1
    elif err="$(mv "$current_tmp" "$mp3" 2>&1)"; then
      echo "${video##*/} -> $mp3"
    else
      echo "${video##*/}: ${err:-could not save $mp3}" >&2
      status=1
    fi
  else
    echo "${video##*/}: ${err:-ffmpeg failed}" >&2
    status=1
  fi
  rm -f "$current_tmp"
  current_tmp=""
  return "$status"
}

# convert VIDEO MP3 START END LABEL: START/END in seconds, "" for no start/end; LABEL names the
# range in messages.
convert() {
  local video="$1" mp3="$2" start="$3" end="$4" label="$5"
  already_there "$video" "$mp3" && return 1
  starts_past_end "$video" "$start" "$label" && return 1
  set --
  [ -n "$start" ] && set -- "$@" -ss "$start"
  [ -n "$end" ] && set -- "$@" -to "$end"
  encode "$video" "$mp3" "$@" -i "$video"
}

# convert_joined VIDEO MP3: one MP3 made of every range in $parsed, in the order given. Each
# range is trimmed, its clock restarted, and all are concatenated in one pass.
convert_joined() {
  local video="$1" mp3="$2" start end trim graph="" inputs="" n=0
  already_there "$video" "$mp3" && return 1
  while IFS='|' read -r start end; do
    starts_past_end "$video" "$start" "${start}-${end}" && return 1
    trim="start=$start${end:+:end=$end}"
    graph="${graph}[0:a:0]atrim=${trim},asetpts=PTS-STARTPTS[a${n}];"
    inputs="${inputs}[a${n}]"
    n=$((n + 1))
  done <<EOF_JOIN
$parsed
EOF_JOIN
  encode "$video" "$mp3" -i "$video" -filter_complex "${graph}${inputs}concat=n=${n}:v=0:a=1[out]" -map "[out]"
}

ranges=""
join=0
target=""
while [ $# -gt 0 ]; do
  case "$1" in
    -r | --range)
      if [ $# -lt 2 ]; then
        echo "$1 needs a range, e.g. $1 15-20" >&2
        exit 2
      fi
      # An empty value (say -r "$RANGE" with RANGE unset) would leave no range at all and convert
      # the whole video, so it is refused here, before the ranges are collected.
      if [ -z "$2" ]; then
        echo "bad range '': write START-END, e.g. 15-20, 1:05-1:20, 15- or -20" >&2
        exit 2
      fi
      ranges="${ranges}${ranges:+$'\n'}$2"
      shift 2
      ;;
    -j | --join)
      join=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$target" ]; then
        echo "only one target, got '$target' and '$1'" >&2
        exit 2
      fi
      target="$1"
      shift
      ;;
  esac
done
target="${target:-$DEFAULT_TARGET}"
if [ "$join" = 1 ] && [ -z "$ranges" ]; then
  echo "--join joins ranges, so give at least one -r, e.g. -r 15-20 -r 30-40 --join" >&2
  exit 2
fi

# Check every range before touching a file: "start|end" lines in seconds, end empty = to the end.
parsed=""
parsed_count=0
if [ -n "$ranges" ]; then
  while IFS= read -r spec; do
    case "$spec" in
      *-*-* | -) start="?" ;;
      *-*) start="${spec%%-*}" ;;
      *) start="?" ;;
    esac
    end="${spec#*-}"
    if [ "$start" = "?" ] || { [ -n "$start" ] && ! is_time "$start"; } ||
      { [ -n "$end" ] && ! is_time "$end"; }; then
      echo "bad range '$spec': write START-END, e.g. 15-20, 1:05-1:20, 15- or -20" >&2
      exit 2
    fi
    start="$(to_seconds "${start:-0}")"
    if [ -n "$end" ]; then
      end="$(to_seconds "$end")"
      if ! awk -v s="$start" -v e="$end" 'BEGIN { exit !(s < e) }'; then
        echo "bad range '$spec': the start must be before the end" >&2
        exit 2
      fi
    fi
    parsed="${parsed}${parsed:+$'\n'}${start}|${end}"
    parsed_count=$((parsed_count + 1))
  done <<EOF_RANGES
$ranges
EOF_RANGES
fi

if [ -f "$target" ]; then
  folder="${target%/*}"
  [ "$folder" = "$target" ] && folder="."
elif [ -d "$target" ]; then
  folder="$target"
else
  echo "$target is not a folder or a video file" >&2
  exit 2
fi
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "ffmpeg not found; install it first (brew install ffmpeg)" >&2
  exit 2
fi

out_dir="$folder/$OUT_SUBFOLDER"
found=0
failed=0

trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM HUP

# A run killed outright (SIGKILL, a power cut) leaves its temporary file behind: remove those of runs
# that are gone. ps tells whether a process exists; kill -0 would call one of another user gone.
if [ -d "$out_dir" ] && command -v ps >/dev/null 2>&1; then
  for stale in "$out_dir"/.vid-to-mp3.*.mp3.part; do
    [ -f "$stale" ] || continue
    owner="${stale##*/}"
    owner="${owner#.vid-to-mp3.}"
    owner="${owner%.mp3.part}"
    case "$owner" in
      '' | *[!0-9]*) continue ;;
    esac
    ps -p "$owner" >/dev/null 2>&1 || rm -f "$stale"
  done
fi

# run_video VIDEO: the whole video, or one MP3 per range, named after the video and the range.
run_video() {
  local video="$1" name stem start end endlabel label labels=""
  found=$((found + 1))
  name="${video##*/}"
  stem="${name%.*}"
  if [ -z "$parsed" ]; then
    convert "$video" "$out_dir/$stem.mp3" "" "" "" || failed=$((failed + 1))
    return
  fi
  while IFS='|' read -r start end; do
    endlabel="${end:+${end}s}"
    label="${start}s-${endlabel:-end}"
    if [ "$join" = 0 ]; then
      convert "$video" "$out_dir/${stem}_${label}.mp3" "$start" "$end" "${start}-${end}" ||
        failed=$((failed + 1))
    else
      labels="${labels}${labels:+_}${label}"
    fi
  done <<EOF_PARSED
$parsed
EOF_PARSED
  if [ "$join" = 1 ]; then
    # A very long list of ranges would not fit in a file name: number it instead.
    [ "${#labels}" -gt 120 ] && labels="${parsed_count}-ranges-$(printf '%s' "$labels" | cksum | cut -d' ' -f1)"
    convert_joined "$video" "$out_dir/${stem}_${labels}.mp3" || failed=$((failed + 1))
  fi
}

if [ -f "$target" ]; then
  run_video "$target"
else
  for video in "$target"/*; do
    [ -f "$video" ] || continue
    lower="$(printf '%s' "${video##*/}" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
      *.mov | *.mp4 | *.m4v) run_video "$video" ;;
    esac
  done
fi

if [ "$found" -eq 0 ]; then
  echo "no videos (.mov, .mp4, .m4v) in $target" >&2
  exit 1
fi
if [ "$failed" -ne 0 ]; then
  exit 1
fi
