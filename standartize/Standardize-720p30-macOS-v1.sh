#!/bin/bash
# =============================================================================
#  Standardize-720p30-macOS-v1.sh
#
#  Converts EVERY video under SOURCE_DIR (recursively) to one standard:
#      container  MP4   (+faststart)
#      video      H.264 High, 1280x720 (up- or down-scaled, aspect ratio kept,
#                 black bars added when the shape is not 16:9), 30 fps CFR,
#                 8-bit 4:2:0 (yuv420p; yuvj420p, the same sampling with a
#                 full-range flag, is accepted: VideoToolbox keeps that flag)
#      audio      AAC stereo 48 kHz 160 kb/s (videos without audio stay silent)
#
#  Safety model (originals are deleted ONLY after all checks pass):
#    1. encode to a temporary file  "<name>.<number>.__std720tmp__.mp4"
#    2. validate it with ffprobe: codec, 1280x720, 30 fps, pixel format,
#       audio present if the source had audio, duration within max(2 s, 1 %)
#       of the source, and the last 10 s decode without errors
#    3. only then: replace / rename, then delete the original
#    Any failure -> temp file removed, ORIGINAL KEPT, reason logged.
#
#  Files already compliant (mp4 + h264 + 1280x720 + 30 fps + 4:2:0 8-bit + aac)
#  are skipped, so the script can be stopped (Ctrl+C) and re-run at any time.
#
#  Usage:
#    ./Standardize-720p30-macOS-v1.sh                   scan, show plan, ask YES, run
#    ./Standardize-720p30-macOS-v1.sh --dry-run         scan + plan only, changes nothing
#    ./Standardize-720p30-macOS-v1.sh --keep-originals  write *_720p30.mp4, keep originals 
#    ./Standardize-720p30-macOS-v1.sh --encoder x264    software encoder (slower, smaller)
#    ./Standardize-720p30-macOS-v1.sh --yes             no confirmation prompt
#    ./Standardize-720p30-macOS-v1.sh --size 1920x1080 --fps 60   other standard
#    ./Standardize-720p30-macOS-v1.sh --jobs 3          convert 3 videos at the same time
#    ./Standardize-720p30-macOS-v1.sh --only-list FILE  only the videos listed in FILE
#        (one path per line, relative to the source folder, as in the CSV/events;
#         used by the app's "Retry failed")
#    ./Standardize-720p30-macOS-v1.sh [options] "/videos/dir" "/logs/dir"
#
#  The defaults below (720p30) can also be overridden with environment
#  variables, which is how the "Video Standardizer" app passes its settings:
#    STD_WIDTH STD_HEIGHT STD_FPS STD_AUDIO_BITRATE STD_VBR_FACTOR_PCT
#    STD_VBR_MIN_K STD_VBR_MAX_K STD_X264_CRF STD_JOBS
#  STD_NO_GROW=1 never sets a video bitrate above the source's (the cap comes
#    after the minimum, so a low-bitrate source is not inflated to it).
#  STD_EVENTS=1 adds machine-readable "@@" progress lines (see README).
# =============================================================================

SCRIPT_VERSION="v1.4"
SRC_ROOT="/Volumes/SSDport CH1/34"
LOG_DIR="$HOME/standartize videos"

# ---- standard ---------------------------------------------------------------
TARGET_W="${STD_WIDTH:-1280}"
TARGET_H="${STD_HEIGHT:-720}"
TARGET_FPS="${STD_FPS:-30}"
AUDIO_BITRATE="${STD_AUDIO_BITRATE:-160k}"
# Video bitrate (hardware encoder): source video bitrate x 1.25, clamped to a
# range suited to 720p30 H.264 (roughly 3-5 Mb/s is typical for this size).
VBR_FACTOR_PCT="${STD_VBR_FACTOR_PCT:-125}"
VBR_MIN_K="${STD_VBR_MIN_K:-1500}"
VBR_MAX_K="${STD_VBR_MAX_K:-5000}"
X264_CRF="${STD_X264_CRF:-20}"   # used only with --encoder x264
NO_GROW="${STD_NO_GROW:-0}"      # 1 = video bitrate never above the source's
JOBS="${STD_JOBS:-2}"            # videos converted at the same time
FREE_SPACE_RESERVE_MB=10240    # never fill the drive beyond this reserve
# Temp tag of v1.1 (1080p). Its leftovers are cleaned up and never treated as
# videos to convert.
LEGACY_TMP_TAG="__std1080tmp__"
VIDEO_EXTS="mp4 m4v mov mkv avi wmv flv f4v webm mpg mpeg mpe m2v m2ts mts ts vob 3gp 3g2 ogv asf rm rmvb divx dv mxf"

# ---- options -----------------------------------------------------------------
DRY_RUN=0; KEEP_ORIGINALS=0; ENCODER="vt"; ASSUME_YES=0; ONLY_LIST=""; POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)         DRY_RUN=1 ;;
    --keep-originals)  KEEP_ORIGINALS=1 ;;
    --yes|-y)          ASSUME_YES=1 ;;
    --encoder)         shift; ENCODER="$1" ;;
    --size)            shift; TARGET_W="${1%%x*}"; TARGET_H="${1##*x}" ;;
    --fps)             shift; TARGET_FPS="$1" ;;
    --jobs)            shift; JOBS="$1" ;;
    --only-list)       shift; ONLY_LIST="$1"; [ -n "$ONLY_LIST" ] || { echo "--only-list needs a file"; exit 2; } ;;
    -h|--help)         sed -n '2,43p' "$0"; exit 0 ;;
    -*)                echo "Unknown option: $1"; exit 2 ;;
    *)                 POSITIONAL+=("$1") ;;
  esac
  shift
done
[ ${#POSITIONAL[@]} -ge 1 ] && SRC_ROOT="${POSITIONAL[0]}"
[ ${#POSITIONAL[@]} -ge 2 ] && LOG_DIR="${POSITIONAL[1]}"
SRC_ROOT="${SRC_ROOT%/}"
case "$ENCODER" in vt|x264) ;; *) echo "--encoder must be vt or x264"; exit 2 ;; esac
if [ -n "$ONLY_LIST" ] && { [ ! -f "$ONLY_LIST" ] || [ ! -r "$ONLY_LIST" ]; }; then
  echo "Invalid setting: --only-list file not readable: $ONLY_LIST"; exit 2
fi

# ---- validate the standard (whole numbers only; sizes must be even for 4:2:0)
is_int() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
bad_param() { echo "Invalid setting: $1"; exit 2; }
if ! { is_int "$TARGET_W" && is_int "$TARGET_H" && [ "$TARGET_W" -ge 16 ] && [ "$TARGET_H" -ge 16 ] \
        && [ "$TARGET_W" -le 7680 ] && [ "$TARGET_H" -le 4320 ]; }; then
  bad_param "size ${TARGET_W}x${TARGET_H} (use e.g. 1280x720)"
fi
if [ $((TARGET_W % 2)) -ne 0 ] || [ $((TARGET_H % 2)) -ne 0 ]; then
  bad_param "size ${TARGET_W}x${TARGET_H} must use even numbers"
fi
if ! { is_int "$TARGET_FPS" && [ "$TARGET_FPS" -ge 1 ] && [ "$TARGET_FPS" -le 120 ]; }; then
  bad_param "fps $TARGET_FPS (whole number 1-120)"
fi
case "$AUDIO_BITRATE" in [0-9]*k) is_int "${AUDIO_BITRATE%k}" || bad_param "audio bitrate $AUDIO_BITRATE" ;; *) bad_param "audio bitrate $AUDIO_BITRATE (e.g. 160k)" ;; esac
if ! { is_int "$VBR_FACTOR_PCT" && [ "$VBR_FACTOR_PCT" -ge 10 ]; }; then
  bad_param "bitrate factor $VBR_FACTOR_PCT %"
fi
if ! { is_int "$VBR_MIN_K" && is_int "$VBR_MAX_K" && [ "$VBR_MIN_K" -ge 100 ] && [ "$VBR_MAX_K" -ge "$VBR_MIN_K" ]; }; then
  bad_param "bitrate range ${VBR_MIN_K}-${VBR_MAX_K} kb/s"
fi
if ! { is_int "$X264_CRF" && [ "$X264_CRF" -le 51 ]; }; then
  bad_param "x264 CRF $X264_CRF (0-51)"
fi
case "$NO_GROW" in 0|1) ;; *) bad_param "STD_NO_GROW=$NO_GROW (0 or 1)" ;; esac
if ! { is_int "$JOBS" && [ "$JOBS" -ge 1 ] && [ "$JOBS" -le 16 ]; }; then
  bad_param "jobs $JOBS (videos at the same time, 1-16)"
fi
AUDIO_K="${AUDIO_BITRATE%k}"
STD_TAG="${TARGET_H}p${TARGET_FPS}"   # e.g. "720p30": suffix of --keep-originals outputs
TMP_TAG="__std${TARGET_H}tmp__"

# ---- machine-readable events for the app (STD_EVENTS=1): "@@KIND<TAB>field..."
EVENTS="${STD_EVENTS:-0}"
emit() { [ "$EVENTS" = 1 ] || return 0; local IFS=$'\t'; printf '@@%s\n' "$*"; }

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.homebrew/bin:$PATH"
export LC_NUMERIC=C

# ---- colours (only on a real terminal) -----------------------------------------
if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_D=$'\033[2m'; C_BOLD=$'\033[1m'; C_0=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_D=""; C_BOLD=""; C_0=""
fi

# ---- pre-flight ------------------------------------------------------------------
for t in ffmpeg ffprobe awk find df stat; do
  command -v "$t" >/dev/null 2>&1 || { echo "${C_R}Missing tool: $t  (install ffmpeg with: brew install ffmpeg)${C_0}"; exit 1; }
done
[ -d "$SRC_ROOT" ] || { echo "${C_R}Source folder not found: $SRC_ROOT  (is the SSD connected?)${C_0}"; exit 1; }
mkdir -p "$LOG_DIR" || { echo "${C_R}Cannot create log folder: $LOG_DIR${C_0}"; exit 1; }
if [ "$ENCODER" = "vt" ] && ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q h264_videotoolbox; then
  echo "${C_Y}h264_videotoolbox not available - falling back to libx264${C_0}"; ENCODER="x264"
fi

# single-instance lock (two parallel runs on the same folder would collide)
LOCK_DIR="$LOG_DIR/.standardize.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
  if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
    echo "${C_R}Another run is already active (PID $oldpid). Stop it first, or wait until it finishes.${C_0}"; exit 1
  fi
  rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" || { echo "Cannot create lock $LOCK_DIR"; exit 1; }
fi
echo $$ > "$LOCK_DIR/pid"
# NOTE: no EXIT trap - bash 3.2 runs it in sub-shells too. Released explicitly at each exit.
release_lock() { rm -rf "$LOCK_DIR"; }
SAMPLE_PID=""; SAMPLE_OUT=""     # test encode of an example video (dry run), stopped and removed on Ctrl+C
# shellcheck disable=SC2317,SC2329  # invoked only via the trap below; not dead code
stop_before_run() {
  trap - INT TERM HUP
  if [ -n "$SAMPLE_PID" ]; then kill -KILL "$SAMPLE_PID" 2>/dev/null; wait "$SAMPLE_PID" 2>/dev/null; fi
  [ -n "$SAMPLE_OUT" ] && rm -f "$SAMPLE_OUT"
  echo; echo "Stopped before converting anything."; emit DONE stopped; release_lock; exit 130
}
trap stop_before_run INT TERM HUP

RUN_ID="$(date +%Y%m%d_%H%M%S)"
LOG="$LOG_DIR/standardize_${RUN_ID}.log"
CSV="$LOG_DIR/standardize_${RUN_ID}.csv"
ERRLOG="$LOG_DIR/standardize_${RUN_ID}_ffmpeg-errors.log"
: > "$LOG"
echo "time,status,source,output,src_codec,src_resolution,src_fps,src_duration_s,src_bytes,out_bytes,elapsed_s,speed_x,original_deleted,reason,reason_code" > "$CSV"

# ---- helpers ---------------------------------------------------------------------
ts()   { date '+%Y-%m-%d %H:%M:%S'; }
log()  { echo "[$(ts)] $*" >> "$LOG"; }
say()  { log "$*"; echo "$*"; }
csvq() { local s="${1//\"/\"\"}"; printf '"%s"' "$s"; }
csv_row() { # status src out codec res fps dur sbytes obytes elapsed speed deleted reason [reason_code]
  { printf '%s,%s,' "$(ts)" "$1"; csvq "$2"; printf ','; csvq "$3"; printf ',%s,%s,%s,%s,%s,%s,%s,%s,%s,' "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}"; csvq "${13}"; printf ',%s\n' "${14:-}"; } >> "$CSV"
}
fmt_hms() { local s=${1:-0}; [ "$s" -lt 0 ] 2>/dev/null && s=0
  local d=$((s/86400)) h=$(((s%86400)/3600)) m=$(((s%3600)/60)) x=$((s%60))
  if [ $d -gt 0 ]; then printf '%dd %02d:%02d:%02d' $d $h $m $x; else printf '%02d:%02d:%02d' $h $m $x; fi; }
human() { awk -v b="${1:-0}" 'BEGIN{split("B KB MB GB TB",u," ");i=1;while(b>=1024&&i<5){b/=1024;i++};printf (i==1?"%d %s":"%.1f %s"),b,u[i]}'; }
if [ "$(uname -s)" = "Darwin" ]; then
  fsize() { stat -f %z "$1" 2>/dev/null || echo 0; }
else
  fsize() { stat -c %s "$1" 2>/dev/null || echo 0; }
fi
lc()    { echo "$1" | tr '[:upper:]' '[:lower:]'; }
relp()  { echo "${1#"$SRC_ROOT"/}"; }

# probe_file PATH -> sets P_* globals; returns 1 if no readable video stream
probe_file() {
  P_VCODEC=""; P_W=0; P_H=0; P_FPS=0; P_PIX=""; P_VBR=0; P_ROT=0; P_ACODEC=""; P_DUR=0; P_FBR=0
  local out k v afr="" rfr=""
  out=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name,width,height,avg_frame_rate,r_frame_rate,pix_fmt,bit_rate:stream_side_data=rotation:stream_tags=rotate \
        -of default=nw=1 "$1" 2>/dev/null)
  while IFS='=' read -r k v; do
    case "$k" in
      codec_name) P_VCODEC="$v" ;;
      width)  P_W="$v" ;;
      height) P_H="$v" ;;
      avg_frame_rate) afr="$v" ;;
      r_frame_rate)   rfr="$v" ;;
      pix_fmt)  P_PIX="$v" ;;
      bit_rate) [ "$v" != "N/A" ] && P_VBR="$v" ;;
      rotation|TAG:rotate) [ -n "$v" ] && [ "$v" != "N/A" ] && P_ROT="${v%.*}" ;;
    esac
  done <<< "$out"
  P_FPS=$(awk -v a="$afr" -v r="$rfr" 'function f(x,  p){split(x,p,"/"); if(p[2]+0==0) return 0; return p[1]/p[2]}
          BEGIN{v=f(a); if(v<=0||v>240) v=f(r); printf "%.3f", v}')
  P_ACODEC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$1" 2>/dev/null | head -1)
  out=$(ffprobe -v error -show_entries format=duration,bit_rate -of default=nw=1 "$1" 2>/dev/null)
  while IFS='=' read -r k v; do
    case "$k" in
      duration) [ "$v" != "N/A" ] && P_DUR="$v" ;;
      bit_rate) [ "$v" != "N/A" ] && P_FBR="$v" ;;
    esac
  done <<< "$out"
  [ -n "$P_VCODEC" ] && [ "${P_W:-0}" -gt 0 ] 2>/dev/null
}

# yuvj420p is yuv420p with the "full range" colour flag set. The sampling is
# identical; the hardware encoder preserves the flag, so it must be accepted,
# otherwise such files are re-encoded on every run and always fail validation.
pix_is_420_8bit() { case "$1" in yuv420p|yuvj420p) return 0 ;; *) return 1 ;; esac; }

is_compliant() { # uses P_* and extension ($1)
  [ "$(lc "$1")" = "mp4" ] || return 1
  [ "$P_VCODEC" = "h264" ] && [ "$P_W" = "$TARGET_W" ] && [ "$P_H" = "$TARGET_H" ] || return 1
  pix_is_420_8bit "$P_PIX" || return 1
  case "$P_ROT" in 0|""|-0) ;; *) return 1 ;; esac
  case "$P_ACODEC" in aac|"") ;; *) return 1 ;; esac
  awk -v f="$P_FPS" -v t="$TARGET_FPS" 'BEGIN{exit !(f>t-0.01 && f<t+0.01)}'
}

# ---- encoder settings (shared by the real encode and the dry run's test encodes)
VF="scale=w=${TARGET_W}:h=${TARGET_H}:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos,pad=${TARGET_W}:${TARGET_H}:(ow-iw)/2:(oh-ih)/2:color=black,setsar=1,fps=${TARGET_FPS},format=yuv420p"
set_vopts() { # video_kbps capped(0|1) -> VOPTS
  if [ "$ENCODER" = "vt" ]; then
    VOPTS=(-c:v h264_videotoolbox -allow_sw 1 -profile:v high -b:v "$1k" -maxrate "$(($1*3/2))k" -bufsize "$(($1*2))k")
  else
    local x264max=$((VBR_MAX_K*3/2)); [ "$2" = 1 ] && x264max=$1   # STD_NO_GROW: cap at the source rate
    VOPTS=(-c:v libx264 -preset medium -crf "$X264_CRF" -profile:v high -level:v 4.1 -maxrate "${x264max}k" -bufsize "$((x264max*2))k")
  fi
  VOPTS+=(-g $((TARGET_FPS*2)))
}

# ---- example videos (dry run) --------------------------------------------------------
EXAMPLE_PCTS="50 75 90 95 99"
SAMPLE_PARTS=5; SAMPLE_PART_S=4      # 5 parts x 4 s, spread evenly over the video
# estimate_example K: test-encodes parts of video K with the chosen settings (video
# only, to a temp file outside the source folder) and scales the result to its full length.
#   -> EX_EST EX_LOW EX_HIGH (bytes) EX_METHOD
#   sample  = from the test-encoded parts; low/high = the smallest/largest part's bitrate
#   whole   = the video is short, so all of it was test-encoded
#   bitrate = no usable test encode; the bitrate-based prediction
estimate_example() {
  local k="$1" f="${FILES[$(($1-1))]}" ak=0 j parts=$SAMPLE_PARTS graph="" labels="" got inputs=()
  EX_EST=${PRED[$k]}; EX_LOW=$EX_EST; EX_HIGH=$EX_EST; EX_METHOD="bitrate"
  [ "${DUR[$k]}" -gt 0 ] || return 0
  [ "${HASAUD[$k]}" = 1 ] && ak=$AUDIO_K
  if [ "${DUR[$k]}" -lt $((SAMPLE_PARTS * SAMPLE_PART_S * 2)) ]; then
    parts=1; inputs=(-i "$f")
  else
    for ((j=0;j<parts;j++)); do
      inputs+=(-ss "$(awk -v d="${DURF[$k]}" -v j="$j" -v n="$parts" -v s="$SAMPLE_PART_S" 'BEGIN{printf "%.3f", d*(2*j+1)/(2*n)-s/2}')" -t "$SAMPLE_PART_S" -i "$f")
    done
  fi
  for ((j=0;j<parts;j++)); do
    graph="${graph}[${j}:v:0]setpts=PTS-STARTPTS,${VF}[v${j}];"; labels="${labels}[v${j}]"
  done
  set_vopts "${VBK[$k]}" "${CAPK[$k]}"
  SAMPLE_OUT="$(mktemp "${TMPDIR:-/tmp}/stdconv-sample.XXXXXX")" || { SAMPLE_OUT=""; return 0; }
  ffmpeg -nostdin -hide_banner -v error -y "${inputs[@]}" \
    -filter_complex "$graph${labels}concat=n=$parts:v=1:a=0[v]" -map '[v]' -fps_mode cfr "${VOPTS[@]}" \
    -f mp4 "$SAMPLE_OUT" 2>/dev/null &
  SAMPLE_PID=$!
  if wait "$SAMPLE_PID"; then
    # packet sizes -> bytes per second of video, overall and per part; a test
    # encode with under half of the expected frames is not trusted
    got=$(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,size -of csv=p=0 "$SAMPLE_OUT" 2>/dev/null |
      awk -F, -v fps="$TARGET_FPS" -v d="${DURF[$k]}" -v ak="$ak" -v n="$parts" -v s="$SAMPLE_PART_S" '
        { p=(n>1)? int($1/s+0.0001) : 0; if(p>=n) p=n-1; b[p]+=$2; c[p]++; B+=$2; C++ }
        END{ want=(n>1)? n*s*fps : d*fps
             if (C==0 || C<want/2) exit 1
             a=ak*1000/8; lo=-1; hi=0
             for(p in b) if(c[p]>=fps/2 || n==1){ r=b[p]*fps/c[p]; if(lo<0||r<lo) lo=r; if(r>hi) hi=r }
             printf "%.0f %.0f %.0f", d*(B*fps/C+a), d*(lo+a), d*(hi+a) }') \
      && read -r EX_EST EX_LOW EX_HIGH <<< "$got" \
      && { [ "$parts" -gt 1 ] && EX_METHOD="sample" || EX_METHOD="whole"; }
  fi
  SAMPLE_PID=""; rm -f "$SAMPLE_OUT"; SAMPLE_OUT=""
}
# The videos at the 50th...99th percentile by size among those to convert
# (nearest rank, so each is a real file). In a small folder one video can
# stand for several percentiles; it is then listed once.
show_examples() {
  local sorted p rank k pcts="" prev="" note pct
  [ "$N_CONVERT" -gt 0 ] || return 0
  sorted=$(for ((k=1;k<=TOTAL;k++)); do [ "${ACTION[$k]}" = CONVERT ] && echo "$(fsize "${FILES[$((k-1))]}") $k"; done | sort -n -k1,1 -k2,2)
  say "  Example videos by size (percentiles of the $N_CONVERT to convert; now -> estimated, from short test encodes):"
  for p in $EXAMPLE_PCTS end; do
    k=""
    if [ "$p" != end ]; then
      rank=$(( (p * N_CONVERT + 99) / 100 ))
      k=$(printf '%s\n' "$sorted" | sed -n "${rank}p" | cut -d' ' -f2)
    fi
    if [ -n "$prev" ] && [ "$k" != "$prev" ]; then
      estimate_example "$prev"
      local sb; sb=$(fsize "${FILES[$((prev-1))]}")
      case "$EX_METHOD" in
        sample) note="range $(human "$EX_LOW") - $(human "$EX_HIGH")" ;;
        whole)  note="whole video test-encoded" ;;
        *)      note="from the bitrate only, no test encode possible" ;;
      esac
      pct=$(awk -v a="$sb" -v b="$EX_EST" 'BEGIN{if(a>0) printf "%+.0f%%, ", (b-a)/a*100}')
      say "    p${pcts//,//p}: $(human "$sb") -> ~$(human "$EX_EST")  ($pct$note)  $(relp "${FILES[$((prev-1))]}")"
      emit EXAMPLE "$pcts" "$sb" "$EX_EST" "$EX_LOW" "$EX_HIGH" "$EX_METHOD" "${DUR[$prev]}" "${INFO[$prev]}" "$(relp "${FILES[$((prev-1))]}")"
      pcts=""
    fi
    pcts="${pcts:+$pcts,}$p"; prev="$k"
  done
}

# ---- collect files -----------------------------------------------------------------
FIND_EXT=()
for e in $VIDEO_EXTS; do
  [ ${#FIND_EXT[@]} -gt 0 ] && FIND_EXT+=(-o)
  FIND_EXT+=(-iname "*.$e")
done

echo
echo "${C_BOLD}Video standardizer $SCRIPT_VERSION  ->  MP4 / H.264 / ${TARGET_W}x${TARGET_H} / ${TARGET_FPS} fps / AAC${C_0}"
say  "Source : $SRC_ROOT"
say  "Logs   : $LOG_DIR"
say  "Mode   : encoder=$ENCODER  dry_run=$DRY_RUN  keep_originals=$KEEP_ORIGINALS  no_grow=$NO_GROW  jobs=$JOBS"
say  "Target : ${TARGET_W}x${TARGET_H} ${TARGET_FPS} fps, audio $AUDIO_BITRATE, video $( [ "$ENCODER" = vt ] && echo "${VBR_MIN_K}-${VBR_MAX_K} kb/s (${VBR_FACTOR_PCT}% of source)" || echo "CRF $X264_CRF")"
emit START "$SCRIPT_VERSION" "$TARGET_W" "$TARGET_H" "$TARGET_FPS" "$ENCODER" "$DRY_RUN" "$KEEP_ORIGINALS" "$LOG_DIR" "$SRC_ROOT"
echo

# Remove temp files left by an interrupted earlier run of THIS script (never anything else)
if [ $DRY_RUN -eq 0 ]; then
  while IFS= read -r -d '' f; do
    rm -f "$f" && say "Removed stale temp file from an interrupted run: $(relp "$f")"
  done < <(find "$SRC_ROOT" -type f \( -name "*.${TMP_TAG}.mp4" -o -name "*.${LEGACY_TMP_TAG}.mp4" \) ! -name '._*' -print0 2>/dev/null)
fi

FILES=()
while IFS= read -r -d '' f; do FILES+=("$f"); done < <(
  find "$SRC_ROOT" \( -type d -name '.*' ! -path "$SRC_ROOT" -prune \) -o \
       \( -type f \( "${FIND_EXT[@]}" \) ! -name '._*' ! -name "*.${TMP_TAG}.mp4" ! -name "*.${LEGACY_TMP_TAG}.mp4" ! -name '*__standardizing__*' -print0 \) 2>/dev/null | sort -z)

# --only-list: keep only the listed videos (exact relative paths; bash 3.2 has
# no associative arrays, so one grep per file: fine for the sizes involved)
if [ -n "$ONLY_LIST" ]; then
  KEEP=()
  for f in ${FILES[@]+"${FILES[@]}"}; do
    grep -Fxq -- "$(relp "$f")" "$ONLY_LIST" && KEEP+=("$f")
  done
  say "Only list : $ONLY_LIST (${#KEEP[@]} of $(grep -c . "$ONLY_LIST") listed file(s) found)"
  FILES=(${KEEP[@]+"${KEEP[@]}"})
fi

ORPHANS=()
while IFS= read -r -d '' f; do ORPHANS+=("$f"); done < <(find "$SRC_ROOT" -type f -name '*__standardizing__*' ! -name '._*' -print0 2>/dev/null)

TOTAL=${#FILES[@]}
if [ "$TOTAL" -eq 0 ]; then
  if [ -n "$ONLY_LIST" ]; then say "None of the listed videos were found."; else say "No video files found."; fi
  emit DONE empty; release_lock; exit 0
fi

# ---- scan (probe every file once) ----------------------------------------------------
ACTION=(); DUR=(); INFO=(); VBK=(); HASAUD=(); DURF=(); PRED=(); CAPK=()
N_CONVERT=0; N_SKIP=0; N_BROKEN=0; CONVERT_MEDIA_S=0; CONVERT_BYTES=0; PRED_BYTES=0
i=0
for f in "${FILES[@]}"; do
  i=$((i+1))
  [ -t 1 ] && printf '\r\033[KScanning %d/%d  %s' "$i" "$TOTAL" "$(relp "$f" | cut -c1-70)"
  emit SCAN "$i" "$TOTAL" "$(relp "$f")"
  ext="${f##*.}"
  if ! probe_file "$f"; then
    ACTION[$i]="BROKEN"; DUR[$i]=0; DURF[$i]=0; PRED[$i]=0; INFO[$i]="unreadable (no decodable video stream)"; N_BROKEN=$((N_BROKEN+1)); continue
  fi
  d=$(awk -v d="$P_DUR" 'BEGIN{printf "%d", d+0.5}')
  DUR[$i]=$d; DURF[$i]="$P_DUR"
  [ -n "$P_ACODEC" ] && HASAUD[$i]=1 || HASAUD[$i]=0
  INFO[$i]="${P_VCODEC}/${P_ACODEC:-noaudio},${P_W}x${P_H},${P_FPS}"
  # video bitrate for the encoder (kb/s)
  vk=$(( ${P_VBR:-0} / 1000 ))
  [ "$vk" -le 0 ] && vk=$(( ${P_FBR:-0} / 1000 - 160 ))
  srck=$vk                                   # source video kb/s (<= 0: unknown)
  [ "$vk" -le 0 ] && vk=4000
  vk=$(( vk * VBR_FACTOR_PCT / 100 ))
  [ "$vk" -lt "$VBR_MIN_K" ] && vk=$VBR_MIN_K
  [ "$vk" -gt "$VBR_MAX_K" ] && vk=$VBR_MAX_K
  # "never bigger": cap at the source's bitrate AFTER the minimum (floor 100 kb/s)
  CAPK[$i]=0
  if [ "$NO_GROW" = 1 ] && [ "$srck" -gt 0 ] && [ "$vk" -gt "$srck" ]; then
    vk=$srck; [ "$vk" -lt 100 ] && vk=100; CAPK[$i]=1
  fi
  VBK[$i]=$vk
  # predicted output size: duration x (video + audio) bitrate; rough for x264 (CRF)
  ak=0; [ "${HASAUD[$i]}" = 1 ] && ak=$AUDIO_K
  PRED[$i]=$(awk -v d="$P_DUR" -v v="$vk" -v a="$ak" 'BEGIN{printf "%d", d*(v+a)*1000/8}')
  base="${f%.*}"
  if is_compliant "$ext"; then
    ACTION[$i]="SKIP"; N_SKIP=$((N_SKIP+1))
  elif [ $KEEP_ORIGINALS -eq 1 ] && [ -e "${base}_${STD_TAG}.mp4" ]; then
    ACTION[$i]="SKIP"; N_SKIP=$((N_SKIP+1)); INFO[$i]="${INFO[$i]} (standardized copy exists)"
  else
    ACTION[$i]="CONVERT"; N_CONVERT=$((N_CONVERT+1))
    CONVERT_MEDIA_S=$((CONVERT_MEDIA_S + d)); CONVERT_BYTES=$((CONVERT_BYTES + $(fsize "$f"))); PRED_BYTES=$((PRED_BYTES + PRED[$i]))
  fi
done
[ -t 1 ] && printf '\r\033[K'

# ---- plan -----------------------------------------------------------------------------
[ "$ENCODER" = "vt" ] && EST_SPEED=9 || EST_SPEED=2
EST_S=$(( CONVERT_MEDIA_S / EST_SPEED ))
echo "${C_BOLD}Plan${C_0}"
say "  Video files found      : $TOTAL"
say "  To convert             : $N_CONVERT  ($(fmt_hms $CONVERT_MEDIA_S) of video, $(human $CONVERT_BYTES))"
say "  Already compliant/skip : $N_SKIP"
say "  Unreadable (kept as-is): $N_BROKEN"
say "  Rough time estimate    : $(fmt_hms $EST_S)  (assumes ~${EST_SPEED}x real time; refined live)"
NET=$((PRED_BYTES - CONVERT_BYTES))
if [ "$NET" -ge 0 ]; then NET_TXT="$(human $NET) more"; else NET_TXT="$(human $((-NET))) less"; fi
say "  Predicted new size     : $(human $CONVERT_BYTES) -> ~$(human $PRED_BYTES)  ($NET_TXT$( [ "$ENCODER" = x264 ] && echo "; rough: x264 sizes vary with the picture"))"
if [ $KEEP_ORIGINALS -eq 1 ]; then say "  Originals              : KEPT (outputs named *_${STD_TAG}.mp4)"
else say "  Originals              : ${C_Y}DELETED after each output passes validation${C_0}"; fi
emit PLAN "$TOTAL" "$N_CONVERT" "$N_SKIP" "$N_BROKEN" "$CONVERT_MEDIA_S" "$CONVERT_BYTES" "$EST_S" "$PRED_BYTES"
if [ $N_BROKEN -gt 0 ]; then
  echo "  ${C_Y}Unreadable files (will not be touched):${C_0}"
  for ((k=1;k<=TOTAL;k++)); do [ "${ACTION[$k]}" = "BROKEN" ] && say "    - $(relp "${FILES[$((k-1))]}")" && emit BROKEN "$(relp "${FILES[$((k-1))]}")"; done
fi
if [ ${#ORPHANS[@]} -gt 0 ]; then
  echo "  ${C_Y}Leftover temp files from an OLDER script (ignored, not deleted - review manually):${C_0}"
  for o in "${ORPHANS[@]}"; do say "    - $(relp "$o")  ($(human "$(fsize "$o")"))"; done
fi
echo

if [ $DRY_RUN -eq 1 ]; then
  show_examples
  for ((k=1;k<=TOTAL;k++)); do
    f="${FILES[$((k-1))]}"
    pred=""; [ "${ACTION[$k]}" = CONVERT ] && pred="${PRED[$k]}"   # out_bytes = predicted size
    csv_row "DRYRUN_${ACTION[$k]}" "$f" "" "${INFO[$k]%%,*}" "$(echo "${INFO[$k]}" | cut -d, -f2)" "$(echo "${INFO[$k]}" | cut -d, -f3)" "${DUR[$k]}" "$(fsize "$f")" "$pred" "" "" "no" "$( [ "${CAPK[$k]:-0}" = 1 ] && echo "bitrate capped at source")"
  done
  say "Dry run finished - nothing was changed. Plan saved to: $CSV"
  emit DONE dryrun "$LOG" "$CSV"
  release_lock; exit 0
fi
if [ $N_CONVERT -eq 0 ]; then say "Nothing to convert - all videos already match the standard."; emit DONE nothing "$LOG" "$CSV"; release_lock; exit 0; fi

if [ $ASSUME_YES -eq 0 ]; then
  printf '%s' "${C_BOLD}Type YES to start: ${C_0}"
  read -r answer
  [ "$answer" = "YES" ] || { say "Cancelled by user."; emit DONE cancelled; release_lock; exit 0; }
fi

# keep the Mac awake while this script runs
command -v caffeinate >/dev/null 2>&1 && caffeinate -dims -w $$ >/dev/null 2>&1 &

# ---- parallel conversion: state ---------------------------------------------------------
# Up to JOBS videos are converted at once, each in a "slot". A worker (background
# sub-shell) only encodes to its own temp file and validates it. Everything that
# touches originals, target names, the CSV and the counters happens in this main
# shell, one file at a time, so parallel videos cannot race for the same name.
# (bash 3.2 has no "wait -n": finished workers are found by polling.)
S_K=(); S_PID=(); S_TMP=(); S_IDX=(); S_NEED=(); S_BYTES=()   # per slot; S_K=0: free
for ((s=1;s<=JOBS;s++)); do S_K[$s]=0; done
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stdconv.XXXXXX")" || { say "Cannot create a temp folder."; release_lock; exit 1; }
ACTIVE=0; NEXT_K=1; STOP_STARTING=0; HOLD_LOGGED=0
N_OK=0; N_FAIL=0; BYTES_IN=0; BYTES_OUT=0; FAIL_CODES=""
RUN_START=$(date +%s); DONE_MEDIA_S=0; IDX=0
summary() {
  local el=$(( $(date +%s) - RUN_START ))
  echo
  echo "${C_BOLD}Summary${C_0}"
  say "  Converted OK : $N_OK"
  say "  Failed (originals kept): $N_FAIL"
  [ -n "$FAIL_CODES" ] && say "    by reason: $(printf '%s' "$FAIL_CODES" | tr ' ' '\n' | grep . | sort | uniq -c | awk '{printf "%s%s %d", (NR>1?", ":""), $2, $1}')"
  say "  Skipped (already standard): $N_SKIP   Unreadable: $N_BROKEN"
  say "  Size of converted originals: $(human $BYTES_IN)  ->  new files: $(human $BYTES_OUT)"
  say "  Elapsed: $(fmt_hms $el)"
  say "  Log : $LOG"
  say "  CSV : $CSV"
  [ -s "$ERRLOG" ] && say "  ffmpeg errors: $ERRLOG"
  emit SUMMARY "$N_OK" "$N_FAIL" "$N_SKIP" "$N_BROKEN" "$BYTES_IN" "$BYTES_OUT" "$el" "$LOG" "$CSV" "$( [ -s "$ERRLOG" ] && echo "$ERRLOG")"
}

# ---- interruption handling ------------------------------------------------------------
# shellcheck disable=SC2317,SC2329  # invoked only via the trap below; not dead code
workers_alive() {
  local s
  for ((s=1;s<=JOBS;s++)); do
    [ "${S_K[$s]}" -ne 0 ] && kill -0 "${S_PID[$s]}" 2>/dev/null && return 0
  done
  return 1
}
# shellcheck disable=SC2317,SC2329  # invoked only via the trap below; not dead code
on_interrupt() {
  trap - INT TERM HUP
  local s child
  echo
  # every worker stops its own ffmpeg on TERM; after 5 s both are killed (by PID, not by name)
  for ((s=1;s<=JOBS;s++)); do [ "${S_K[$s]}" -ne 0 ] && kill -TERM "${S_PID[$s]}" 2>/dev/null; done
  for _ in 1 2 3 4 5 6 7 8 9 10; do workers_alive || break; sleep 0.5; done
  for ((s=1;s<=JOBS;s++)); do
    [ "${S_K[$s]}" -ne 0 ] || continue
    if kill -KILL "${S_PID[$s]}" 2>/dev/null; then
      child=$(cat "$WORK_DIR/$s.pid" 2>/dev/null)
      [ -n "$child" ] && kill -KILL "$child" 2>/dev/null
    fi
    wait "${S_PID[$s]}" 2>/dev/null
    rm -f "${S_TMP[$s]}" && log "Removed partial temp file ${S_TMP[$s]}"
  done
  say "${C_Y}Interrupted. Files in progress were left untouched (originals kept). Re-run the script to continue.${C_0}"
  summary; emit DONE stopped "$LOG" "$CSV"; rm -rf "${WORK_DIR:?}"; release_lock; exit 130
}
trap on_interrupt INT TERM HUP

# ---- worker: encode + validate one video (runs in a background sub-shell) ------------------
# Writes "$WORK_DIR/SLOT.result": status, reason code, elapsed seconds, reason (one per line).
convert_worker() { # slot k tmp
  local slot="$1" k="$2" tmp="$3" src="${FILES[$(($2-1))]}" child="" rc t0 el status reason="" code="" tailerr
  local err="$WORK_DIR/$1.err" tail_out="$WORK_DIR/$1.tail"
  trap '[ -n "$child" ] && { kill -TERM "$child" 2>/dev/null; wait "$child" 2>/dev/null; }; exit 143' TERM HUP
  t0=$(date +%s)
  # in the background + wait, so a stop request is handled immediately
  ffmpeg -nostdin -hide_banner -v error -y -i "$src" \
      -map 0:v:0 -map '0:a:0?' -map_metadata 0 -map_chapters -1 -sn -dn \
      -vf "$VF" -fps_mode cfr "${VOPTS[@]}" -tag:v avc1 \
      -c:a aac -b:a "$AUDIO_BITRATE" -ac 2 -ar 48000 -af "aresample=async=1" \
      -max_muxing_queue_size 4096 -movflags +faststart \
      -progress pipe:1 -nostats "$tmp" >"$WORK_DIR/$slot.progress" 2>"$err" &
  child=$!; echo "$child" > "$WORK_DIR/$slot.pid"
  wait "$child"; rc=$?; child=""
  el=$(( $(date +%s) - t0 )); [ $el -lt 1 ] && el=1

  # reason code: a short, stable name for the kind of failure (last RESULT
  # field and last CSV column): encode nospace duration decode_tail format audio replace
  if [ "$rc" -ne 0 ] || [ ! -s "$tmp" ]; then
    reason="ffmpeg exit code $rc: $(tail -3 "$err" | tr '\n' ' ' | cut -c1-300)"
    status="FAILED_ENCODE"; code="encode"
  else
    # ---- validation ----
    status="FAILED_VALIDATION"; code="format"
    if ! probe_file "$tmp"; then reason="output unreadable"
    elif [ "$P_VCODEC" != "h264" ]; then reason="output codec $P_VCODEC"
    elif [ "$P_W" != "$TARGET_W" ] || [ "$P_H" != "$TARGET_H" ]; then reason="output size ${P_W}x${P_H}"
    elif ! awk -v f="$P_FPS" -v t="$TARGET_FPS" 'BEGIN{exit !(f>t-0.05 && f<t+0.05)}'; then reason="output fps $P_FPS"
    elif ! pix_is_420_8bit "$P_PIX"; then reason="output pix_fmt $P_PIX"
    elif [ "${HASAUD[$k]}" = "1" ] && [ "$P_ACODEC" != "aac" ]; then reason="audio missing in output"; code="audio"
    elif ! awk -v a="${DURF[$k]}" -v b="$P_DUR" 'BEGIN{ if(a<=0) exit !(b>1); d=a-b; if(d<0)d=-d; tol=a*0.01; if(tol<2)tol=2; exit !(d<=tol)}'; then
      reason="duration mismatch: source ${DURF[$k]}s vs output ${P_DUR}s"; code="duration"
    else
      ffmpeg -nostdin -hide_banner -v error -sseof -10 -i "$tmp" -f null - >"$tail_out" 2>&1 &
      child=$!; echo "$child" > "$WORK_DIR/$slot.pid"
      wait "$child"; rc=$?; child=""
      if [ "$rc" -ne 0 ] || [ -s "$tail_out" ]; then
        tailerr=$(head -3 "$tail_out")
        reason="end of output does not decode cleanly: $tailerr"; code="decode_tail"
      else status="OK"; code=""; fi
    fi
  fi
  printf '%s\n%s\n%s\n%s\n' "$status" "$code" "$el" "$(printf '%s' "$reason" | tr '\t\r\n' '   ')" > "$WORK_DIR/$slot.part"
  mv -f "$WORK_DIR/$slot.part" "$WORK_DIR/$slot.result"
}

# ---- main shell: start, watch and finish videos ---------------------------------------------
clear_line() { [ "$EVENTS" = 1 ] || printf '\r\033[K'; }

# start_next SLOT: starts the next video to convert in a free slot.
# returns 1 when nothing (more) can start right now
start_next() {
  local slot="$1" k src dir name base src_bytes vk tmp info avail_kb own_kb need_kb s
  while [ "$NEXT_K" -le "$TOTAL" ] && [ "${ACTION[$NEXT_K]}" != CONVERT ]; do NEXT_K=$((NEXT_K+1)); done
  [ "$NEXT_K" -le "$TOTAL" ] || return 1
  if [ ! -d "$SRC_ROOT" ]; then
    clear_line; say "${C_R}Source folder disappeared (drive disconnected?). Stopping.${C_0}"; STOP_STARTING=1; return 1
  fi
  k=$NEXT_K; src="${FILES[$((k-1))]}"
  if [ ! -f "$src" ]; then
    log "Vanished before processing: $src"
    IDX=$((IDX+1)); NEXT_K=$((k+1)); DONE_MEDIA_S=$((DONE_MEDIA_S + DUR[$k])); return 0
  fi
  dir="$(dirname "$src")"; name="$(basename "$src")"; base="${name%.*}"
  src_bytes=$(fsize "$src"); vk=${VBK[$k]}; info="${INFO[$k]}"

  # free-space guard: this video + what the running ones may still write + the reserve.
  # If running videos may be in the way, wait for them instead of failing this one.
  avail_kb=$(df -Pk "$dir" | awk 'NR==2{print $4}')
  own_kb=$(( DUR[$k] * (vk + 200) * 13 / 80 )); need_kb=$(( own_kb + FREE_SPACE_RESERVE_MB * 1024 ))
  for ((s=1;s<=JOBS;s++)); do [ "${S_K[$s]}" -ne 0 ] && need_kb=$((need_kb + S_NEED[$s])); done
  if [ "${avail_kb:-0}" -lt "$need_kb" ] && [ "$ACTIVE" -gt 0 ]; then
    [ "$HOLD_LOGGED" = "$k" ] || log "Waiting for running videos to finish before starting $src (free space: avail_kb=$avail_kb need_kb=$need_kb)"
    HOLD_LOGGED=$k; return 1
  fi

  IDX=$((IDX+1)); NEXT_K=$((k+1))
  clear_line; echo
  echo "${C_BOLD}[$IDX/$N_CONVERT]${C_0} ${C_B}$(relp "$src")${C_0}"
  echo "  ${C_D}${info//,/  }  $(fmt_hms "${DUR[$k]}")  $(human "$src_bytes")  ->  ${TARGET_W}x${TARGET_H} ${TARGET_FPS}fps h264 $( [ "$ENCODER" = vt ] && echo "@ ${vk}k (hw)" || echo "crf $X264_CRF (x264)")${C_0}"
  log "START [$IDX/$N_CONVERT] $src | $info | dur=${DUR[$k]}s | ${src_bytes}B"
  emit FILE "$IDX" "$N_CONVERT" "${DUR[$k]}" "$src_bytes" "$info" "$(relp "$src")"

  if [ "${avail_kb:-0}" -lt "$need_kb" ]; then
    echo "  ${C_R}SKIPPED - not enough free space ($(human $((avail_kb*1024))) free)${C_0}"
    log "FAIL nospace $src avail_kb=$avail_kb need_kb=$need_kb"
    csv_row "FAILED_NOSPACE" "$src" "" "${info%%,*}" "$(echo "$info"|cut -d, -f2)" "$(echo "$info"|cut -d, -f3)" "${DUR[$k]}" "$src_bytes" "" "" "" "no" "free space below requirement" nospace
    emit RESULT "$IDX" FAILED_NOSPACE "$src_bytes" 0 0 0 no "$(relp "$src")" "free space below requirement" nospace
    N_FAIL=$((N_FAIL+1)); FAIL_CODES="$FAIL_CODES nospace"; DONE_MEDIA_S=$((DONE_MEDIA_S + DUR[$k])); return 0
  fi

  # the number keeps the temp files of same-named sources (clip.mov + clip.mkv) apart
  tmp="$dir/$base.$k.$TMP_TAG.mp4"
  set_vopts "$vk" "${CAPK[$k]:-0}"
  for s in result part pid progress err tail; do rm -f "${WORK_DIR:?}/${slot:?}.$s"; done
  S_TMP[$slot]="$tmp"; S_IDX[$slot]=$IDX; S_NEED[$slot]=$own_kb; S_BYTES[$slot]=$src_bytes
  convert_worker "$slot" "$k" "$tmp" &
  S_PID[$slot]=$!; S_K[$slot]=$k; ACTIVE=$((ACTIVE+1))
}

# finish_slot SLOT: moves a validated output into place (or drops a failed one) and records it
finish_slot() {
  local slot="$1" k="${S_K[$1]}" tmp="${S_TMP[$1]}" idx="${S_IDX[$1]}" src_bytes="${S_BYTES[$1]}"
  local src dir name base ext target n status="" code="" el="" reason="" speed out_bytes=0 deleted info cr1 cr2 cr3
  wait "${S_PID[$slot]}" 2>/dev/null
  if [ -f "$WORK_DIR/$slot.result" ]; then
    { IFS= read -r status; IFS= read -r code; IFS= read -r el; IFS= read -r reason; } < "$WORK_DIR/$slot.result"
  else
    status="FAILED_ENCODE"; code="encode"; reason="the conversion process ended unexpectedly"
  fi
  [ -n "$el" ] || el=1
  src="${FILES[$((k-1))]}"; dir="$(dirname "$src")"; name="$(basename "$src")"; base="${name%.*}"; ext="${name##*.}"
  info="${INFO[$k]}"
  speed=$(awk -v d="${DUR[$k]}" -v e="$el" 'BEGIN{printf "%.1f", d/e}')

  if [ "$status" = "OK" ]; then
    # The target name is chosen only now, in this one shell: a name taken by another
    # video of this run already exists on disk, so same-stem sources never share a target.
    if [ $KEEP_ORIGINALS -eq 1 ]; then target="$dir/${base}_${STD_TAG}.mp4"
    elif [ "$(lc "$ext")" = "mp4" ]; then target="$src"
    else
      target="$dir/$base.mp4"
      [ -e "$target" ] && target="$dir/${base}_${STD_TAG}.mp4"
    fi
    if [ "$target" != "$src" ]; then
      n=2; while [ -e "$target" ]; do target="$dir/${base}_${STD_TAG}_$n.mp4"; n=$((n+1)); done
    fi
    out_bytes=$(fsize "$tmp")
    touch -r "$src" "$tmp" 2>/dev/null
    deleted="no"
    if [ "$target" = "$src" ]; then
      if mv -f "$tmp" "$src"; then deleted="replaced"; else status="FAILED_REPLACE"; reason="could not replace original"; code="replace"; fi
    else
      if mv "$tmp" "$target" && [ -s "$target" ]; then
        if [ $KEEP_ORIGINALS -eq 0 ]; then
          rm -f "$src" && deleted="yes"
          rm -f "$dir/._$name" 2>/dev/null
        fi
      else status="FAILED_REPLACE"; reason="could not move output into place"; code="replace"; fi
    fi
  fi

  cr1="${info%%,*}"; cr2="$(echo "$info"|cut -d, -f2)"; cr3="$(echo "$info"|cut -d, -f3)"
  clear_line
  if [ "$status" = "OK" ]; then
    N_OK=$((N_OK+1)); BYTES_IN=$((BYTES_IN + src_bytes)); BYTES_OUT=$((BYTES_OUT + out_bytes))
    echo "  ${C_G}OK${C_0}  [$idx/$N_CONVERT] $(human "$src_bytes") -> $(human "$out_bytes")  in $(fmt_hms "$el") (${speed}x)  original: $deleted  -> $(relp "$target")"
    log "OK $src -> $target | ${out_bytes}B | ${el}s | original=$deleted"
    csv_row "CONVERTED" "$src" "$target" "$cr1" "$cr2" "$cr3" "${DUR[$k]}" "$src_bytes" "$out_bytes" "$el" "$speed" "$deleted" ""
    emit RESULT "$idx" CONVERTED "$src_bytes" "$out_bytes" "$el" "$speed" "$deleted" "$(relp "$target")" ""
  else
    rm -f "$tmp"
    N_FAIL=$((N_FAIL+1)); FAIL_CODES="$FAIL_CODES $code"
    echo "  ${C_R}FAILED${C_0} [$idx/$N_CONVERT] $(relp "$src") ($status) - original kept. $reason"
    log "$status $src | $reason"
    { echo "===== [$(ts)] $status  $src"; echo "reason: $reason"; cat "$WORK_DIR/$slot.err" 2>/dev/null; echo; } >> "$ERRLOG"
    csv_row "$status" "$src" "" "$cr1" "$cr2" "$cr3" "${DUR[$k]}" "$src_bytes" "" "$el" "$speed" "no" "$reason" "$code"
    emit RESULT "$idx" "$status" "$src_bytes" 0 "$el" "$speed" no "$(relp "$src")" "$reason" "$code"
  fi
  DONE_MEDIA_S=$((DONE_MEDIA_S + DUR[$k]))
  S_K[$slot]=0; ACTIVE=$((ACTIVE-1))
}

# live progress of all running videos (reads the end of each ffmpeg -progress file):
# one PROG event per video, or one line in the terminal
show_progress() {
  local s
  for ((s=1;s<=JOBS;s++)); do
    [ "${S_K[$s]}" -ne 0 ] || continue
    echo "slot=${S_IDX[$s]} ${DURF[${S_K[$s]}]}"
    tail -n 30 "$WORK_DIR/$s.progress" 2>/dev/null
  done | awk -F= -v done="$DONE_MEDIA_S" -v total="$CONVERT_MEDIA_S" -v wall="$(( $(date +%s) - RUN_START ))" \
      -v fin="$((N_OK + N_FAIL))" -v nf="$N_CONVERT" -v G="$C_G" -v Z="$C_0" -v D="$C_D" -v ev="$EVENTS" '
    function hms(s,  d,h,m){ if(s<0)s=0; s=int(s); d=int(s/86400); h=int((s%86400)/3600); m=int((s%3600)/60);
                             return (d>0? sprintf("%dd %02d:%02d:%02d",d,h,m,s%60) : sprintf("%02d:%02d:%02d",h,m,s%60)) }
    function bar(p,  w,i,b){ w=24; b=""; for(i=0;i<w;i++) b=b (i<int(p*w)?"#":"-"); return G "[" b "]" Z }
    $1=="slot" { n++; split($2,a," "); idx[n]=a[1]; dur[n]=(a[2]>0)?a[2]:1; pos[n]=0; spd[n]=0; next }
    $1=="out_time_us" && $2 ~ /^[0-9]/ { pos[n]=$2/1000000 }
    $1=="speed" { v=$2; gsub(/[x ]/,"",v); if (v ~ /^[0-9]/) spd[n]=v+0 }
    END{
      if (n==0) exit
      for(i=1;i<=n;i++){ if(pos[i]>dur[i]) pos[i]=dur[i]; sum+=pos[i]; sspd+=spd[i] }
      gdone=done+sum; gp=(total>0)? gdone/total*100 : 0; if(gp>100) gp=100
      rate=(wall>60 && gdone>0)? gdone/wall : sspd
      geta=(rate>0)? (total-gdone)/rate : 0
      for(i=1;i<=n;i++){
        p=pos[i]/dur[i]; feta=(spd[i]>0)? (dur[i]-pos[i])/spd[i] : 0
        if (ev==1) printf "@@PROG\t%.2f\t%d\t%d\t%.2f\t%.3f\t%d\t%d\t%d\n", p*100, pos[i], dur[i], spd[i], gp, geta, feta, idx[i]
        else many=many sprintf("  #%d %.0f%% %.1fx", idx[i], p*100, spd[i])
      }
      if (ev==1) exit
      if (n==1) printf "\r\033[K  %s %5.1f%%  %s/%s  %4.1fx  file ETA %s  %s| all %d/%d %.1f%% ETA %s%s",
                       bar(p), p*100, hms(pos[1]), hms(dur[1]), spd[1], hms(feta), D, idx[1], nf, gp, hms(geta), Z
      else printf "\r\033[K  %s all %.1f%%  done %d/%d  ETA %s %s|%s%s", bar(gp/100), gp, fin, nf, hms(geta), D, many, Z
    }'
}

# ---- main loop ------------------------------------------------------------------------
tick=0
while :; do
  for ((s=1;s<=JOBS;s++)); do
    if [ "${S_K[$s]}" -ne 0 ] && { [ -f "$WORK_DIR/$s.result" ] || ! kill -0 "${S_PID[$s]}" 2>/dev/null; }; then finish_slot "$s"; fi
  done
  for ((s=1;s<=JOBS;s++)); do
    while [ "$STOP_STARTING" -eq 0 ] && [ "${S_K[$s]}" -eq 0 ]; do start_next "$s" || break 2; done
  done
  [ "$ACTIVE" -gt 0 ] || break
  [ $((tick % 2)) -eq 0 ] && show_progress
  tick=$((tick+1))
  sleep 0.25
done

# record skipped / broken files in the CSV as well
for ((k=1;k<=TOTAL;k++)); do
  f="${FILES[$((k-1))]}"
  case "${ACTION[$k]}" in
    SKIP)   csv_row "SKIPPED_COMPLIANT" "$f" "$f" "" "" "" "${DUR[$k]}" "$(fsize "$f")" "" "" "" "no" "${INFO[$k]}" ;;
    BROKEN) csv_row "FAILED_UNREADABLE" "$f" "" "" "" "" "" "$(fsize "$f")" "" "" "" "no" "${INFO[$k]}" unreadable ;;
  esac
done

trap - INT TERM HUP
summary
rm -rf "${WORK_DIR:?}"
emit DONE complete "$LOG" "$CSV"
release_lock
# non-zero exit when any conversion failed, so --yes automation can detect it
if [ "$N_FAIL" -gt 0 ]; then exit 1; fi
exit 0
