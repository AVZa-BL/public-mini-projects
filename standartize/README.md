# standartize — batch video standardizer (720p / 30 fps / MP4)

`Standardize-720p30-macOS-v1.sh` walks a folder tree, converts **every video
of any format** to one standard, checks each result, and only then deletes the
original. It prints live progress in Terminal and writes detailed logs.

There are two ways to use it:

* **Video Standardizer.app**: a Mac app where you pick the folder, choose the
  resolution, frame rate, quality and what happens to the originals, then
  watch the progress live. See [The app](#the-app-video-standardizer).
* **The script in Terminal**, as described below.

720p30 is the default standard. The app, `--size`/`--fps`, or `STD_*`
environment variables can choose another one (see [Other standards](#other-standards)).

| Property   | Standard                                                                  |
|------------|---------------------------------------------------------------------------|
| Container  | MP4 (`+faststart`, so playback starts before the whole file is read)      |
| Video      | H.264 High, **1280×720**, **30 fps constant**, 8-bit 4:2:0 (`yuv420p`; `yuvj420p`, the same sampling with a full-range flag, is accepted) |
| Scaling    | Upscales smaller and downscales larger sources, keeping the aspect ratio. Non-16:9 video (e.g. portrait) is centred with black bars. |
| Audio      | AAC stereo, 48 kHz, 160 kb/s. Sources without audio stay silent.          |
| Metadata   | Global metadata and the file's modification date are kept. Subtitles, data tracks and chapters are dropped. |

Input formats: `mp4 m4v mov mkv avi wmv flv f4v webm mpg mpeg mpe m2v m2ts mts ts vob 3gp 3g2 ogv asf rm rmvb divx dv mxf`
(case-insensitive).

---

## Requirements

| Tool | Why | Install / check |
|------|-----|-----------------|
| macOS (Apple Silicon or Intel) | Uses the Apple hardware H.264 encoder (`h264_videotoolbox`) | — |
| ffmpeg + ffprobe ≥ 5.1 | Encoding and probing | `brew install ffmpeg` · check with `ffmpeg -version` |
| bash 3.2+ | The macOS system bash is enough | `bash --version` |

If the hardware encoder is missing, the script falls back to `libx264` by
itself. It also runs on Linux, which is how CI tests it.

---

## How to run

The program is the shell script **`Standardize-720p30-macOS-v1.sh`**. This
README is documentation only; starting it instead of the script
(`./README.md …`) ends with `zsh: permission denied`.

### 1. Go to the folder that holds the script

Every command below is typed in that folder. From any other folder a relative
path like `standartize/Standardize-720p30-macOS-v1.sh` points nowhere and you
get `No such file or directory`.

```bash
cd ~/Projects/public-mini-projects/standartize      # wherever you cloned public-mini-projects
ls Standardize-720p30-macOS-v1.sh         # must print the file name
```

The script is committed as executable, so **no `chmod` is needed** after
`git clone` or `git pull`. If the `.sh` file itself still answers
`permission denied`, run `chmod +x Standardize-720p30-macOS-v1.sh` once, or
start it through bash: `bash Standardize-720p30-macOS-v1.sh …`.

### 2. Preview first (changes nothing)

```bash
./Standardize-720p30-macOS-v1.sh --dry-run
```

Without arguments the script uses the two folders set at the top of the file:

| Variable   | Default                           | Meaning                                              |
|------------|-----------------------------------|------------------------------------------------------|
| `SRC_ROOT` | `/Volumes/SSDport CH1/34`         | Source folder, scanned recursively                   |
| `LOG_DIR`  | `~/standartize videos`  | Where the logs, the CSV plan and the run lock are written |

The dry run prints the plan (file count, total duration and size, rough time
estimate) and writes `standardize_<run-id>.csv` to the log folder with one
`DRYRUN_*` row per video. Open that CSV and check the list before the real run.

It then shows **example videos by size**: the real files at the 50th, 75th, 90th, 95th and 99th percentile (nearest
rank) of the videos to convert, in the folder and its subfolders, each with an estimated output size for the chosen
settings:

```
  Example videos by size (percentiles of the 5 to convert; now -> estimated, from short test encodes):
    p50: 44.1 MB -> ~44.8 MB  (+2%, range 43.1 MB - 45.8 MB)  test.mp4
    p75: 70.0 MB -> ~80.4 MB  (+15%, range 55.0 MB - 89.1 MB)  sub dir/mandel.mkv
    p90/p95/p99: 125.5 MB -> ~53.3 MB  (-57%, range 149.8 KB - 125.7 MB)  mixed.mp4
```

* **How:** five 4-second parts, spread evenly over the video, are encoded with exactly the settings of a real run
  (a video under 40 s is encoded whole), into a temp file outside the source folder that is deleted at once. The
  result is scaled to the full length; audio is added at the chosen bitrate.
* **Range:** the size if the whole video were like its least or most demanding part. It is not a confidence interval.
* **Measured error:** the three files above came out at 44.9, 75.6 and 50.1 MB (estimates 0 %, +6 % and +6 % off;
  x264 on Linux, synthetic videos). The Mac's hardware encoder has not been compared yet.
* **Small folders:** one video can stand for several percentiles; it is listed once.
* The *Predicted new size* total stays the quick bitrate-based figure for all files, so it can differ from the examples.

### 3. Real run

```bash
./Standardize-720p30-macOS-v1.sh
```

It shows the same plan and waits at `Type YES to start:`. Type `YES` in
capitals; anything else cancels. It then converts the videos, two at a time by default, and deletes
each original only after its output has passed validation (see below). You can
stop with **Ctrl+C** at any time and re-run later: finished files are skipped.

### Other source or log folders

Pass them as two positional arguments, **source first, log folder second**,
and quote any path that contains spaces:

```bash
./Standardize-720p30-macOS-v1.sh --dry-run "/Volumes/SSDport CH1/34" "$HOME/standartize videos"
./Standardize-720p30-macOS-v1.sh           "/Volumes/SSDport CH1/34" "$HOME/standartize videos"
```

Options and folders may appear in any order; only the first two non-option
arguments are used.

### Options

| Option | Effect |
|--------|--------|
| `--dry-run` | Scan and plan only. No file is created, changed or deleted. |
| `--yes`, `-y` | Skip the `Type YES` confirmation (for unattended runs). |
| `--keep-originals` | Write `<name>_720p30.mp4` next to each original and delete nothing. |
| `--encoder x264` | Use the software encoder (`libx264`, CRF 20). It is slower (speed on your Mac not measured) and usually makes smaller files. |
| `--size WxH` | Another output size, e.g. `--size 1920x1080` (see [Other standards](#other-standards)). |
| `--fps N` | Another frame rate, e.g. `--fps 60`. |
| `--jobs N` | Convert `N` videos at the same time, 1–16 (default 2; see [Several videos at once](#several-videos-at-once)). |
| `--only-list FILE` | Process only the videos listed in `FILE`, one path per line, relative to the source folder (as in the CSV and events). Unlisted videos are not scanned or touched. Used by the app's **Retry failed**. Example: `grep ',FAILED_' run.csv \| cut -d'"' -f2 \| sed "s#^$SRC/##" > retry.txt` |
| `-h`, `--help` | Show the built-in help. |

### Other standards

The defaults are 1280×720 at 30 fps. To use a different standard:

```bash
./Standardize-720p30-macOS-v1.sh --size 1920x1080 --fps 60 --dry-run "/videos" "/logs"
```

All settings can also come from environment variables. The app uses these:

| Variable | Default | Meaning |
|----------|---------|---------|
| `STD_WIDTH`, `STD_HEIGHT` | `1280`, `720` | Output size; even numbers, 16–7680 × 16–4320 |
| `STD_FPS` | `30` | Output frame rate; whole number 1–120 |
| `STD_AUDIO_BITRATE` | `160k` | AAC bitrate |
| `STD_VBR_FACTOR_PCT` | `125` | Hardware encoder: output bitrate = source bitrate × this % … |
| `STD_VBR_MIN_K`, `STD_VBR_MAX_K` | `1500`, `5000` | … limited to this range in kb/s |
| `STD_X264_CRF` | `20` | Quality for `--encoder x264` (0–51, lower = better and larger) |
| `STD_JOBS` | `2` | Videos converted at the same time, 1–16 (`--jobs`) |
| `STD_NO_GROW` | `0` | `1`: the video bitrate is never above the source's, even below `STD_VBR_MIN_K`, so a low-bitrate source is not inflated (x264: caps `-maxrate`). The new file can still be slightly bigger, because audio is re-encoded at the chosen bitrate. |

The plan also prints **Predicted new size**: duration × (video + audio
bitrate) per file. With the hardware encoder it is close, since the bitrate is
set; with x264 (constant quality) it is rough. A dry run writes each file's
prediction into the CSV's `out_bytes` column.
| `STD_EVENTS` | `0` | `1` = print machine-readable progress lines (below) |

Invalid values (odd sizes, `29.97` fps, `9000`–`5000` kb/s…) stop the script
with exit code 2 before anything is touched. The "already standard" check, the
validation and the `name_<height>p<fps>.mp4` suffix all follow the chosen
standard.

### Several videos at once

```bash
./Standardize-720p30-macOS-v1.sh --jobs 3 "/videos" "/logs"
```

Two videos are converted at the same time by default; `--jobs 1` is one after the other. In the app, set **At the same time**.

* **Safety is the same:** each video has its own temp file and is checked on its own. Replacing and deleting originals is still
  done one file at a time.
* **Same-named sources** (`clip.mov` + `clip.mkv`) get different names; the one that finishes first gets `clip.mp4`.
* **Disk space:** a video starts only if there is room for it, for those already running, and for the 10 GB reserve.
  If running videos are in the way, it waits for them.
* **How many:** more is faster only until the encoder, the processor or the drive is the limit. x264 already uses all processor
  cores for one video, so it gains less. To find the best number for your Mac, time the same folder with
  `--keep-originals` and different `--jobs` values.

### Common errors

| Message | Cause | Fix |
|---------|-------|-----|
| `zsh: permission denied: …/standartize/README.md` | The README was started instead of the script (easy to do when dragging a file into Terminal). | Run `./Standardize-720p30-macOS-v1.sh` instead. |
| `No such file or directory` from `chmod` or `./Standardize…` | Terminal is in another folder, so the relative path points nowhere. | `cd ~/Projects/public-mini-projects/standartize` first, or use the full path to the script. |
| `Source folder not found: … (is the SSD connected?)` | The source drive is not mounted. | Plug it in and check with `ls /Volumes`. |
| `Missing tool: ffmpeg` (or `ffprobe`) | ffmpeg is not installed or not on `PATH`. | `brew install ffmpeg`, then `ffmpeg -version`. |
| `Another run is already active (PID …)` | A second run on the same log folder; `<log dir>/.standardize.lock` is held. | Wait for it to finish or stop it with `kill <PID>` (the script cleans up on `kill`). A lock left by a crashed run is cleared automatically. |
| `h264_videotoolbox not available - falling back to libx264` | Not an error: the hardware encoder is missing (Linux, CI), the software encoder is used. | — |
| Exit code `1` **before** any file was processed (no `Plan` shown, no new `standardize_*.csv`) | A pre-flight check failed; the reason is the red message printed just before the script stopped (one of the rows above). | Fix that message's cause and re-run. There is no CSV to inspect yet. |
| Exit code `1` **after** the run summary | At least one file failed; its original was kept. | `grep -E ',FAILED_' "<log dir>/standardize_<run-id>.csv"` lists them with the reason. |

---

## What you see while it runs

```
Plan
  Video files found      : 2120
  To convert             : 2112  (36d 01:37:41 of video, 726.0 GB)
  Already compliant/skip : 3
  Unreadable (kept as-is): 5
  Rough time estimate    : 4d 00:10:51  (assumes ~9x real time; refined live)
  Originals              : DELETED after each output passes validation
Type YES to start: YES

[37/2112] AR/The Sharok/589188_720p_of---thesharok8.mp4
  h264/aac  1280x720  30.000  00:24:31  331 MB  ->  1280x720 30fps h264 @ 3736k (hw)
  [###########-------------]  48.2%  00:11:49/00:24:31  9.0x  file ETA 00:01:24  | all 37/2112 1.8% ETA 3d 22:10:05
  OK  331 MB -> 412 MB  in 00:02:43 (9.0x)  original: replaced  -> AR/The Sharok/589188_720p_of---thesharok8.mp4
```

* **Per file:** progress bar, position / duration, encoding speed and time left. With several videos running, one line shows
  the overall bar and then `#number percent speed` for each of them.
* **Overall:** file counter, percentage by video duration, and time left
  based on the average speed so far.
* The script keeps the Mac awake (`caffeinate`) while it runs.

---

## The app (Video Standardizer)

A native macOS app (SwiftUI, macOS 13+) in [`app/`](app/). It runs the same
script, bundled inside the app, so every safety rule below applies unchanged.

**Window:**

| Area | What it does |
|------|--------------|
| **Target** | *Videos*: the folder to convert. Use **Choose…** or drop a folder on the window. *Logs*: where the `.log`/`.csv` go (default `~/Library/Logs/Video Standardizer`). |
| **Parameters** | Resolution (480p · 720p · 1080p · 1440p · 4K), frame rate (24 · 25 · 30 · 50 · 60), encoder (hardware / x264), **At the same time** (1–8 videos at once, `STD_JOBS`), video quality (bitrate rule and range, or the x264 CRF slider), audio bitrate, **Size** (*Never above the source bitrate*, `STD_NO_GROW=1`), and originals (delete after checks / keep as `name_720p30.mp4`). Choosing a resolution or frame rate resets the bitrate range to a sensible default (+50 % above 30 fps). All settings are remembered. |
| **Preview** | Dry run: scans and shows the plan (to convert, already standard, unreadable, predicted size of the new files, estimated time), then **example videos** at the 50/75/90/95/99th size percentile with their estimated output size under the selected settings (see [Preview first](#2-preview-first-changes-nothing)). Changes nothing. |
| **Start** | Converts. With *Delete originals* it asks for confirmation first. |
| **Progress** | Scan progress, then an overall bar (files, % of total video time, time left), every video in progress with its own bar, speed and time left, ✓/✗ counters, failures grouped by cause with what to do about each (see *Reason codes* below), a list of finished files with sizes or the reason for a failure, unreadable files (also after real runs), and **Open Log / Open CSV / Show Logs Folder / ffmpeg Errors**. *Script output* shows the raw text. The Dock icon shows the overall %. |
| **Retry failed** | After a run with failures, runs again on only the failed files (current settings; the list is saved as `retry_failed_<time>.txt` in the log folder and passed with `--only-list`). |
| **Stop** (⌘.) | Stops after cleaning up: videos in progress keep their originals and their half-written copies are deleted. **Start** again continues where it stopped. Quitting during a run asks first and does the same. |

**Build and install** (needs only the Xcode Command Line Tools, `xcode-select --install`):

```bash
cd ~/Projects/public-mini-projects/standartize/app
./build_app.sh --arch arm64 --install    # builds and copies it to ~/Applications
open ~/Applications/"Video Standardizer.app"
```

If the app was open while you installed, quit it (⌘Q) and open it again: `open` only brings the running old copy to
the front. The window shows the version and commit it was built from, under the settings summary.

`./build_app.sh` without `--arch` builds a universal (Apple silicon + Intel)
app; `--zip` also writes a zip you can copy to another Mac. The app is signed
ad hoc, so on another Mac the first launch needs right-click → **Open**.

**Which version is running?** *Video Standardizer → About Video Standardizer* shows e.g. `Version 1.1.8 (4767baf)`: the last
number is the count of commits that changed `standartize/`, so it rises with every change, and the code in brackets is the
commit it was built from. The number comes from `app/VERSION` plus git.

**How it works:** the app starts the bundled script with `--yes` and
`STD_EVENTS=1` and passes the parameters as the `STD_*` variables above. It
reads one event line per step:

| Event (tab-separated after `@@`) | Fields |
|-------|--------|
| `START` | version, width, height, fps, encoder, dry_run, keep_originals, log_dir, source |
| `SCAN` | index, total, path |
| `PLAN` | total, convert, skip, broken, video_seconds, bytes, estimate_seconds, predicted_bytes |
| `BROKEN` | path |
| `EXAMPLE` | percentiles ("90,95,99"), bytes, estimated_bytes, low_bytes, high_bytes, method (`sample` · `whole` · `bitrate` = no test encode possible), duration_s, "codec/audio,WxH,fps", path (dry run only) |
| `FILE` | index, count, duration_s, bytes, "codec/audio,WxH,fps", path |
| `PROG` | file_%, position_s, duration_s, speed_x, overall_%, overall_eta_s, file_eta_s, index (of the `FILE` line; one `PROG` line per running video) |
| `RESULT` | index, status, src_bytes, out_bytes, elapsed_s, speed_x, original_deleted, path, reason, reason_code |
| `SUMMARY` | converted, failed, skipped, broken, bytes_in, bytes_out, elapsed_s, log, csv, error_log |
| `DONE` | dryrun · nothing · empty · complete · stopped · cancelled, log, csv |

Paths are relative to the source folder. Without `STD_EVENTS=1` the script
prints exactly as before.

**Reason codes** (last `RESULT` field and last CSV column, empty for converted
files; the run summary also prints failures "by reason"):

| Code | Status | Meaning |
|------|--------|---------|
| `encode` | `FAILED_ENCODE` | ffmpeg exited with an error (often a damaged or unusual source) |
| `nospace` | `FAILED_NOSPACE` | not enough free space for the new file plus the 10 GB reserve |
| `duration` | `FAILED_VALIDATION` | the output's length differs from the source's (often a cut-off source) |
| `decode_tail` | `FAILED_VALIDATION` | the last 10 s of the output do not decode cleanly |
| `audio` | `FAILED_VALIDATION` | the source had audio, the output has none |
| `format` | `FAILED_VALIDATION` | wrong codec, size, frame rate or pixel format, or the output is unreadable |
| `replace` | `FAILED_REPLACE` | the checked output could not be moved into place |
| `unreadable` | `FAILED_UNREADABLE` (CSV only) | the source has no decodable video stream; never touched |

---

## How each file is handled

```
scan ─► already standard? ──yes──► SKIP (never touched)
          │no
          ▼
   encode to "<name>.<number>.__std720tmp__.mp4"   (up to --jobs videos at once)
          │
          ▼
   validate ──fail──► delete temp file, KEEP ORIGINAL, log reason
          │pass
          ▼
   source was .mp4 ?  ──yes──► replace original in place (atomic rename)
          │no
          ▼
   rename to "<name>.mp4" (or "<name>_720p30.mp4" if that name is taken)
   then delete the original (+ its "._" AppleDouble file)
```

### Validation (all must pass before an original is deleted)

1. ffmpeg exited with code 0 and the output is not empty.
2. Video codec is `h264`, size is exactly `1280×720`, frame rate is 30 ± 0.05 fps, pixel format is `yuv420p` or `yuvj420p`.
3. If the source had audio, the output has an AAC audio track.
4. Output duration is within **max(2 s, 1 %)** of the source duration.
   This catches truncated or damaged sources.
5. The **last 10 seconds** of the output decode with no errors.

### "Already standard" (skipped)

A file is skipped when it is `.mp4` + `h264` + `1280×720` + 8-bit 4:2:0 + `30.00 fps` +
`yuv420p` or `yuvj420p` + (AAC or no audio) + no rotation flag. So a re-run only processes
what is still left.

### Bitrate policy (hardware encoder)

`output video bitrate = source video bitrate × 1.25`, limited to **1.5–5 Mb/s**,
with a peak of 1.5× and a buffer of 2×. For H.264 at 1280×720 and 30 fps,
about 3–5 Mb/s is a common target, so 5 Mb/s is the ceiling; low-bitrate
sources stay small instead of being inflated.
You can change this with `VBR_FACTOR_PCT`, `VBR_MIN_K` and `VBR_MAX_K` at the top
of the script.

---

## Safety features

| Situation | Behaviour |
|-----------|-----------|
| **Ctrl+C**, closing the window, or `kill` | every running ffmpeg is stopped (by PID), the partial temp files are deleted, the originals stay, exit code `130`. Re-run to continue. |
| Script crashed / Mac lost power | The next run deletes leftover `*.__std720tmp__.mp4` files (and `*.__std1080tmp__.mp4` from v1.1; only its own) before starting. |
| Two runs at the same time | Blocked by a lock (`<log dir>/.standardize.lock`). A stale lock from a dead process is cleared automatically. |
| Unreadable / corrupt source | Listed in the plan, logged as `FAILED_UNREADABLE`, never touched. |
| Low disk space | Before each file the script checks that there is room for the expected output, those of the videos already running, and a **10 GB reserve**. If running videos are in the way it waits for them; if there is still no room, the file is skipped (`FAILED_NOSPACE`). |
| Drive disconnected mid-run | Detected before the next file; the run stops cleanly. |
| Name collision (`a.mkv` + `a.mp4`) | The converted `a.mkv` becomes `a_720p30.mp4`; nothing is overwritten. |
| Temp files from **other/older** scripts (`*__standardizing__*`) | Listed in the plan as leftovers and ignored. Review and delete them by hand. |
| `._*` AppleDouble files, hidden folders (`.Trashes`, `.Spotlight-V100`) | Ignored. |

---

## Logs (in the log folder)

Each run creates three files named after its start time, e.g. `standardize_20260925_222407.*`:

| File | Content |
|------|---------|
| `.log` | Human-readable history: plan, every START / OK / FAIL line with timestamps, summary. |
| `.csv` | One row per video (open in Excel/Numbers). Columns: `time, status, source, output, src_codec, src_resolution, src_fps, src_duration_s, src_bytes, out_bytes, elapsed_s, speed_x, original_deleted, reason, reason_code` |
| `_ffmpeg-errors.log` | Full ffmpeg error output for every failed file (only created when something fails). |

`status` values: `CONVERTED`, `SKIPPED_COMPLIANT`, `FAILED_UNREADABLE`,
`FAILED_ENCODE`, `FAILED_VALIDATION`, `FAILED_NOSPACE`, `FAILED_REPLACE`, and
`DRYRUN_*` rows in dry-run mode.

`original_deleted`: `yes` (the original was a different file and is now deleted),
`replaced` (an `.mp4` overwritten in place), or `no`.

Example: list every failure after a run:

```bash
grep -E ',FAILED_' "$HOME/standartize videos/standardize_<run-id>.csv"
```

---

## Performance (measured, 2026-09-25, Apple Silicon MacBook Pro, ffmpeg 8.1.2)

| Case | Speed |
|------|-------|
| 720p30 → 1080p30, hardware encoder (v1.1) | ~9× real time (2-min sample in 13.5 s; 5-min synthetic clip at 8.8–9.0×) |

These numbers were measured with v1.1, whose target was 1080p; the example
output above also comes from such a run, so its output size differs at 720p.
The 720p target has not been timed on a Mac yet. Encoding fewer pixels
should not be slower, but decoding large (1080p/4K) sources costs the same,
so treat 9× as a rough starting estimate.

Estimate: `total video duration ÷ 9`. For example, 866 h of video ≈ 4 days.
This is uncertain: speed depends on the source codec and resolution, the drive's
read speed, and the Mac's temperature. The live overall ETA uses the speed
actually measured during the run.

---

## Testing

```bash
./tests/test_standardize.sh        # from the standartize folder; works from any folder

# app core (event parser, run state, settings → arguments); macOS or Linux with Swift
swiftc -o /tmp/core-tests app/Sources/Core/*.swift app/Tests/CoreTests/main.swift && /tmp/core-tests
```

The test builds small synthetic videos with ffmpeg in a temp folder (1080p,
4K60, portrait without audio, MKV/AVI/MOV, a name collision, unicode and `[ ]`
in paths, a corrupt file, a truncated file) and checks 110+ behaviours:
dry-run immutability, conversion results, deletion rules, skip logic, re-run
no-op, validation failure, `--keep-originals`, the lock, interruption
cleanup, several videos at once, custom standards (`STD_*`, `--size`, `--fps`), refusal of invalid
settings, and the app's event lines. It takes about 3 minutes. The app's core
tests (30 checks) need no ffmpeg. CI runs it with ShellCheck on every push
(`.github/workflows/standartize.yml`), together with the app's core tests and
an icon check. The app itself is built and tried on a Mac: `build_app.sh`
ends with a `--self-test` of the built bundle.

---

## Known limitations

* **Downscaling to 720p loses detail** from 1080p and 4K sources, and
  originals are deleted by default. Use `--keep-originals` if you may need
  full resolution later. Upscaling smaller sources to 720p adds no detail.
* **Upgrading from v1.1 (1080p target):** videos it produced are 1080p, so
  this version converts them again to 720p (in place, keeping their names;
  a `name_1080p30.mp4` copy keeps its now-misleading name).
* The app's frame rates are whole numbers (24/25/30/50/60); 29.97 and 23.976
  are not offered.
* In the app, *Keep originals* writes the new files into the same folders. A
  later run at another resolution treats those copies as videos too.
* Only the first video and first audio track are kept. Multi-language audio
  and subtitles are dropped.
* Audio is always downmixed to stereo.
* Rotated phone videos (rotation flag) are re-encoded upright; ffmpeg applies
  the rotation automatically.
* Validation checks the whole duration and the last 10 seconds, not every
  frame, because a full decode would double the run time.
