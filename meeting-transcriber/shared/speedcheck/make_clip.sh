#!/usr/bin/env bash
# Makes the phone apps' speed-check clip: clip.wav (30 s, 16 kHz, mono, 16-bit PCM) and clip.txt (its sentences).
#   shared/speedcheck/make_clip.sh [<output folder>]          (default: this script's folder)
# Needs espeak-ng and ffmpeg. Run once; the clip is committed and tools/export_shared.py never makes it again.
#
# Layout: three stretches of 9 s, English, German and Russian, each followed by 1 s of silence. A stretch is three
# sentences, each one espeak-ng call (its default 175 words a minute), with 0.3 s of silence between them, then silence
# up to 9 s. 0.3 s is below mt.py's 700 ms split (GRANULARITY "normal"), and every stretch has at least 2 s of silence
# after its speech, so mt.py's chunking gives one chunk per language: three language detections, as in a short
# multilingual meeting. The speech is synthetic: it measures speed only, never accuracy.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
out=${1:-$here}
mkdir -p "$out"
command -v espeak-ng > /dev/null || { echo "espeak-ng is needed (apt-get install espeak-ng, brew install espeak-ng)" >&2; exit 1; }
command -v ffmpeg > /dev/null || { echo "ffmpeg is needed" >&2; exit 1; }

RATE=16000
STRETCH_S=9
SILENCE_S=1
PAUSE_SAMPLES=4800                 # 0.3 s
BYTES_PER_SAMPLE=2

# lang|espeak-ng voice|sentence; three per language, in the order they are spoken.
SENTENCES=(
  "en|en-us|Good morning, everyone."
  "en|en-us|Let us start with the budget for the next quarter."
  "en|en-us|Then we look at the plan for the new office."
  "de|de|Danke, das passt gut so."
  "de|de|Wir sprechen morgen noch einmal über die Termine."
  "de|de|Die Kosten schicke ich euch heute Abend."
  "ru|ru|Хорошо, я подготовил все цифры."
  "ru|ru|Давайте обсудим сроки на следующей неделе."
  "ru|ru|Отчёт я пришлю вам завтра утром."
)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

zeros() { head -c "$(( $1 * BYTES_PER_SAMPLE ))" /dev/zero; }
seconds() { awk -v n="$1" -v r="$RATE" 'BEGIN { printf "%.2f", n / r }'; }

: > "$work/all.raw"
: > "$work/lines.txt"
stretch_samples=$(( STRETCH_S * RATE ))
position=0                         # samples written so far
previous=""
for entry in "${SENTENCES[@]}"; do
  IFS='|' read -r lang voice text <<< "$entry"
  if [ -n "$previous" ] && [ "$lang" != "$previous" ]; then
    # close the stretch of the previous language: silence up to 9 s, then 1 s
    used=$(( position % ((STRETCH_S + SILENCE_S) * RATE) ))
    [ "$used" -le "$stretch_samples" ] || { echo "the $previous sentences last more than $STRETCH_S s" >&2; exit 1; }
    zeros $(( stretch_samples - used + SILENCE_S * RATE )) >> "$work/all.raw"
    position=$(( position + stretch_samples - used + SILENCE_S * RATE ))
  elif [ -n "$previous" ]; then
    zeros "$PAUSE_SAMPLES" >> "$work/all.raw"
    position=$(( position + PAUSE_SAMPLES ))
  fi
  espeak-ng -v "$voice" -w "$work/s.wav" "$text"
  ffmpeg -v error -y -i "$work/s.wav" -af aresample="$RATE" -ac 1 -fflags +bitexact -f s16le -c:a pcm_s16le "$work/s.raw"
  samples=$(( $(wc -c < "$work/s.raw") / BYTES_PER_SAMPLE ))
  printf '%s\t%s\t%s\t%s\n' "$(seconds "$position")" "$lang" "$voice" "$text" >> "$work/lines.txt"
  cat "$work/s.raw" >> "$work/all.raw"
  position=$(( position + samples ))
  previous=$lang
done
used=$(( position % ((STRETCH_S + SILENCE_S) * RATE) ))
[ "$used" -le "$stretch_samples" ] || { echo "the $previous sentences last more than $STRETCH_S s" >&2; exit 1; }
zeros $(( stretch_samples - used + SILENCE_S * RATE )) >> "$work/all.raw"

total=$(( $(wc -c < "$work/all.raw") / BYTES_PER_SAMPLE ))
[ "$total" -eq $(( 3 * (STRETCH_S + SILENCE_S) * RATE )) ] || { echo "the clip has $total samples, not 30 s" >&2; exit 1; }

ffmpeg -v error -y -f s16le -ar "$RATE" -ac 1 -i "$work/all.raw" -map_metadata -1 -fflags +bitexact -flags:a +bitexact \
  -c:a pcm_s16le "$out/clip.wav"
size=$(wc -c < "$out/clip.wav")
[ "$size" -eq $(( 44 + total * BYTES_PER_SAMPLE )) ] || { echo "clip.wav has $size bytes: not a plain 44-byte header" >&2; exit 1; }

espeak_version=$(espeak-ng --version | sed -n 's/.*text-to-speech: \([^ ]*\).*/\1/p')
ffmpeg_version=$(ffmpeg -version | sed -n '1s/^ffmpeg version \([^ ]*\).*/\1/p')
sha=$(sha256sum "$out/clip.wav" | cut -d' ' -f1)
{
  echo "# The phone apps' speed-check clip: clip.wav, 30 s, 16 kHz, mono, 16-bit PCM, made by make_clip.sh"
  echo "# (espeak-ng $espeak_version, ffmpeg $ffmpeg_version). Do not edit: run make_clip.sh again."
  echo "# Three stretches of 9 s (English, German, Russian), each followed by 1 s of silence; synthetic speech, for timing only."
  echo "# start_s is where the sentence's synthesized audio begins (espeak-ng's own short silence before the voice included)."
  printf '# start_s\tlang\tvoice\ttext\n'
  cat "$work/lines.txt"
  echo "# sha256 of clip.wav: $sha"
} > "$out/clip.txt"
echo "$out/clip.wav ($total samples, sha256 $sha)"
echo "$out/clip.txt"
