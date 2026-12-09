# vid-to-mp3 — take the sound out of videos

`vid-to-mp3.sh` converts **every video in a folder** (iPhone `.MOV`, `.mp4`, `.m4v`, any letter case)
into an MP3 and saves it in the `mp3` subfolder of that folder. It can also keep **only the parts you
choose** (for example seconds 15 to 20). The videos are not changed.

**Status:** complete. Whole videos (v1) and time ranges (v1.1); CI green; run by hand on the author's Mac.

```text
vid-to-mp3/input/            <- the target: put your videos here
├── IMG_1234.MOV
├── IMG_1235.MOV
└── mp3/                     <- created by the script
    ├── IMG_1234.mp3
    └── IMG_1235.mp3
```

`input/` is the default target. Its contents (videos and MP3s) are ignored by git, so nothing you
put there can be committed by accident; only the empty folder (`.gitkeep`) is tracked.

---

## Requirements

| Tool | Why | Install / check |
|------|-----|-----------------|
| ffmpeg | Does the conversion | `brew install ffmpeg` · check with `ffmpeg -version` |
| bash 3.2+ | The macOS system bash is enough | `bash --version` |

---

## How to run

### 1. Go to the project folder

```bash
cd ~/Projects/public-mini-projects/vid-to-mp3
```

### 2. Copy the videos into `input/`

```bash
cp ~/Downloads/IMG_1234.MOV input/
```

### 3. Run the script

```bash
./vid-to-mp3.sh                      # the default target: ~/Projects/public-mini-projects/vid-to-mp3/input
./vid-to-mp3.sh ~/Movies/trip        # any other folder; the MP3s go to ~/Movies/trip/mp3/
```

If macOS answers `permission denied`, the script has lost its executable flag: run
`chmod +x vid-to-mp3.sh` once, or start it as `bash vid-to-mp3.sh`.

Output while it runs, one line per MP3:

```text
IMG_1234.MOV -> /Users/you/Projects/public-mini-projects/vid-to-mp3/input/mp3/IMG_1234.mp3
```

---

## Take only part of a video (time ranges)

Add `-r START-END` (or `--range START-END`) to keep only that part of each video. Repeat `-r` for
several parts: each range becomes its own MP3, named after the video and the range.

```bash
# only the sound from second 15 to second 20 of one video
./vid-to-mp3.sh -r 15-20 input/IMG_1234.MOV
#   IMG_1234.MOV -> input/mp3/IMG_1234_15s-20s.mp3

# three parts of every video in input/: 1:05-1:20, from 2:00 to the end, and the first 10 seconds
./vid-to-mp3.sh -r 1:05-1:20 -r 2:00- -r -10
#   IMG_1234.MOV -> input/mp3/IMG_1234_65s-80s.mp3
#   IMG_1234.MOV -> input/mp3/IMG_1234_120s-end.mp3
#   IMG_1234.MOV -> input/mp3/IMG_1234_0s-10s.mp3
```

### Join the ranges into one MP3 (`-j`)

By default every range is its own file. Add `-j` (or `--join`) to get **one MP3 per video** with the
ranges back to back, **in the order you type them**:

```bash
# seconds 15-20 and then 1:05-1:20, as a single MP3
./vid-to-mp3.sh -r 15-20 -r 1:05-1:20 -j input/IMG_1234.MOV
#   IMG_1234.MOV -> input/mp3/IMG_1234_15s-20s_65s-80s.mp3

# the same two parts, the later one first
./vid-to-mp3.sh -r 1:05-1:20 -r 15-20 -j input/IMG_1234.MOV
#   IMG_1234.MOV -> input/mp3/IMG_1234_65s-80s_15s-20s.mp3
```

The file name lists the ranges in that order (a very long list is numbered instead). The ranges are
cut and joined in a single ffmpeg pass, so the seams are not re-encoded twice. `-j` needs at least one
`-r`; if any range starts after the end of the video, that video fails and no MP3 is written. Overlapping
ranges are allowed and the overlap is simply heard twice.

| You write | Meaning |
|-----------|---------|
| `15-20` | from 15 s to 20 s |
| `15.5-20.25` | fractions of a second are allowed |
| `1:05-1:20`, `1:02:03-1:02:30` | minutes:seconds and hours:minutes:seconds |
| `15-` | from 15 s to the end of the video |
| `-20` | from the start to 20 s |

Rules:

- The target can be **one video** (as above) or a **folder**; with a folder, the same ranges are
  cut from every video in it.
- With `-r`, only the ranges are written, not the whole video.
- The range is part of the MP3's name, as seconds, so ranges never overwrite each other or the
  whole-video MP3. An existing file is never overwritten (it is reported as skipped).
- An end past the end of the video is cut short at the end of the video.
- A **start** past the end of the video fails for that video, with a message; no empty MP3 is left.
- A range that cannot be used (`9-3`, `abc`, `x-5`) stops the run before any file is written (exit 2).
- Run `./vid-to-mp3.sh --help` for the short version of this page.


---

## Behaviour

- Only the files directly in the target are converted; subfolders (including `mp3`) are not searched.
- An existing MP3 is **never overwritten**. The file is reported as skipped and the run goes on. This holds
  even when the MP3 only appears while a video is being converted: the finished conversion is discarded and
  the file is reported as skipped.
- A run that is interrupted (Stop in the website, Ctrl-C, `kill`, even a power cut) **never leaves a half-written MP3**:
  ffmpeg writes to a hidden temporary file (`.vid-to-mp3.<process id>.mp3.part`) in the `mp3` folder and the finished
  file is renamed into place. A half-written `name.mp3` would be skipped for ever (an existing MP3 is never
  overwritten). The temporary name does not depend on the name of the video, so even a video whose file name is
  255 bytes long converts. A leftover `.part` file is not an MP3: the next run deletes the leftovers of runs that no
  longer exist, the website's Stop deletes the one of the run it stopped, and you can simply delete it yourself.
- Two runs on the same folder at the same time (Terminal and website) do not disturb each other: each has its own
  temporary file; the run that finishes a video first saves it and the other reports it as skipped.
- A video that cannot be converted (for example one with no audio track) is reported with
  ffmpeg's message; the run goes on with the next file.
- Quality is variable bit rate, about 190 kbit/s (`-q:a 2`). For another value, change `-q:a` in the
  script (0 is best, 9 is smallest).

| Exit code | Meaning |
|-----------|---------|
| 0 | Every video was converted |
| 1 | At least one video failed or was skipped, or the target holds no videos |
| 2 | ffmpeg is missing, the target is not a folder or a video file, or an option or range is unusable |
| 130 | Interrupted with Ctrl-C; the temporary file was removed |
| 143 | Terminated (`kill`, hang-up, Stop in the website); the temporary file was removed |

The same conversion as a single command, without the script:

```bash
ffmpeg -i IMG_1234.MOV -vn -c:a libmp3lame -q:a 2 IMG_1234.mp3
# only seconds 15 to 20 (put -ss and -to BEFORE -i):
ffmpeg -ss 15 -to 20 -i IMG_1234.MOV -vn -c:a libmp3lame -q:a 2 IMG_1234_15s-20s.mp3
```

---

## Tests

```bash
./tests/test_vid_to_mp3.sh
```

The tests build their own one-second videos with ffmpeg (and need `ffprobe`, which comes with it) and use a
stand-in ffmpeg for the cases where a conversion must still be running (Stop, kill, two runs at once), so they
touch none of your files and take a few seconds. The range tests use a 10 s video that is silent for the first
5 s and a tone for the last 5 s, so they check where a cut starts and ends, and in which order joined ranges come, not only how long they are. CI runs them,
with ShellCheck, on every change to this folder.
