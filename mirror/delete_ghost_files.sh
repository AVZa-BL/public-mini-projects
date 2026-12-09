#!/bin/bash
# Run on LINUX with the drive mounted. Deletes the 4 entries macOS cannot open.
# Usage:  bash delete_ghost_files.sh "/media/$USER/SSDport CH1/34"   (and again for the AZ drive)
set -u
root=${1:?usage: $0 <path to the 34 folder>}
del() {
  local dir=$1 pattern=$2 f found=0
  for f in "$root/$dir"/$pattern; do
    [ -e "$f" ] || continue
    found=1; rm -f -- "$f" && echo "DELETED: $f"
  done
  [ "$found" = 1 ] || echo "NOT FOUND: $root/$dir/$pattern"
}
del "AR" "7. Karim Yoav and *ngel Luis Elices.mp4"
del "_standardize_logs/ffmpeg_2026-08-18_01-01-40" "00011_7._Karim_Yoav_and_*ngel_Luis_Elices.log"
del "_standardize_logs/ffmpeg_2026-08-18_11-45-22" "00023_7._Karim_Yoav_and_*ngel_Luis_Elices.log"
del "_standardize_logs/ffmpeg_2026-08-30_09-14-29" "00024_7._Karim_Yoav_and_*ngel_Luis_Elices.log"
