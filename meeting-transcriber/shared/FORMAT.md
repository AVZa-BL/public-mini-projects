# What the phone apps write

The iPhone and Android apps of Meeting Transcriber write transcripts, meeting folders and exports that
[`mt.py`](../mt.py) and the Mac app read without any conversion. This page is that contract. The files beside it
pin it with test vectors: every expected value in `core_vectors.json` and `made_up_vectors.json` is mt.py's own
answer, made by [`tools/export_shared.py`](../tools/export_shared.py).

Functions named below are in `mt.py`.

## 1. Transcript text

The text of a transcript is what `fmt` and `render` write and what `parse_transcript` reads.

**Speech line:** `[hh:mm:ss] [xx] text`
- `hh` has two or more digits: 100 hours is `[100:00:00]`.
- The time is the line's start, cut to a whole second (`int(t)`, not rounded).
- `xx` is a Whisper language code: one of the 100 in [`languages.json`](languages.json), `yue`, `haw` and `jw` included.
- A `?` after the code (`[de?]`) marks a guess. It is added when the line's `conf` is below 0.5 (`LOW_CONF`), or
  when the line has `guess: true` (a language outside the chosen ones that Whisper was sure of, or a chunk with no
  language probabilities). A `conf` of exactly 0.5 has no `?`. Since 1.19.0 an unlisted language that won below 0.95
  (`unlisted_sure`) is checked against the likeliest chosen one (`decode_unit` in `core_vectors.json`): when that decode
  is likelier, the line is in the chosen language with the first decision's `conf` and `guess: true`.
- With a known speaker (not written by the phones in version 1): `[hh:mm:ss] [xx] <Speaker 1> text`.
- A text that itself starts with `<` (Whisper's own `<laughs>`) gets U+200B, a zero-width space, in front of it when
  the line has no speaker. A reader removes it again, so it is never read as a speaker name.
- Since 1.20.0 a doubtful line (`"doubtful": true` in `transcript.json`: Whisper may have made it up; `mark_doubt`) has
  a mark after the speaker and before the text: `[hh:mm:ss] [xx] <Them> [doubtful: copy, repeated] text`, or
  `[doubtful] ` when it has no signs. A sign is ASCII small letters and `-`; the signs are joined by `, `. A mark written
  any other way (`[doubtful:loop]`, `[Doubtful: loop]`) is part of the text. A text that itself starts with
  `[doubtful` gets U+200B in front of it, as a text starting with `<` does, so it is never read as the mark.
  Translation files have the same mark on the same lines. The translator is sent the text alone, never the mark.
- Since 1.23.0 mt.py's text files fold repeated copies (`fold_repeats`): the lines of one voice with the same words
  (`outro_key`) and the sign `repeated` or `repeated-short`, each at most 600 s after the copy before it, are written
  once, as the first copy, with a note after it (`fold_note`):
  `# [hh:mm:ss] The line above comes 3 times, the last at hh:mm:ss: its 2 later copies are folded into it (transcript.json keeps every copy)`.
  Translation files fold the same lines. A reader takes it as any other note; `transcript.json` keeps every copy, and the
  vectors (`render`, `round_trip`) are unfolded. The phones do not fold in version 1.

**Note line:** `# text`, or `# [hh:mm:ss] text` for a timed note.
- In `transcript.json` an untimed note has `"t": null`. A note with `"t": 0` is timed and is written
  `# [00:00:00] text` (mt.py's own notes given with `--note` are written this way).
- Notes are never translated. Every translation file has them unchanged, at the same place.

**Encoding:** UTF-8 without a byte-order mark, LF line ends, one final LF.

**Translation file:** `<stem>.<Language>.txt`.
- `<Language>` is the English name of the target language from `languages.json`, with every run of characters
  other than letters, digits, `_` and `-` replaced by `_`, and `_` trimmed from both ends (`translation_file_name`):
  `Haitian Creole` gives `recording.Haitian_Creole.txt`.
- It has the same lines with the same times and the same **source** language tags as the transcript. Only the
  text of the speech lines is translated.

**Numbers are rounded as Python rounds them:** to the nearest value of the binary number, a tie to the even digit.
- `conf` is rounded to 2 decimals: 0.495 gives 0.49 (and so a `?`), 0.125 gives 0.12.
- Line times of decoded segments (`t`, `end`) are rounded to 0.1 s: 0.15 gives 0.1, 0.45 gives 0.5.
- The seconds of a pause note are rounded to whole seconds: 2.5 s gives 2 s, 3.5 s gives 4 s.

A port that rounds halves up gets these wrong; the vectors hold them.

### Notes the phones write

Where mt.py writes the same note, the wording is mt.py's.

| Event | Note |
|---|---|
| A pause or an interruption | `# [hh:mm:ss] Paused here for 2 min 5 s` (`pause_note`: seconds below a minute as `59 s`), then ` (phone call)` or ` (another app took the microphone)` when that was the cause |
| Made-up lines left out | `made_up_note`: `# 3 lines that Whisper makes up on noise (subtitle credits, outros said again and again) were left out` |
| Lines marked doubtful (1.20.0), after the made-up note | `doubt_note`: `# [hh:mm:ss] 2 lines marked doubtful: Whisper may have made them up (the mark names the signs); kept, check them against the audio` |
| A chunk with no text | `speech not recognised for 6 s` |
| A chunk whose decoding failed | `chunk failed (<error type>: <message>)` |
| The app was closed during a recording | `# [hh:mm:ss] The recording stopped here: the app was closed` |
| The storage ran low during a recording (below 300 MB free) | `# [hh:mm:ss] The recording stopped here: the phone's storage is almost full` |
| `audio.wav` could not be written (iPhone) | `# [hh:mm:ss] The recording stopped here: audio.wav could not be written` |
| The microphone changed during a recording | `# [hh:mm:ss] The microphone changed to <input>` |
| The recording limit (Android, mt.py's wording) | `# Recording extended: it now stops after 5 h`, `# The recording stops in 10 minutes (4 h limit)`, `# Recording stopped at the 4 h limit` |
| Engine and model | `# Transcribed on the phone (<device>) with <model>, <speech engine>, <voice detector>`. iPhone: `# Transcribed on the phone (iPhone17,2) with openai_whisper-large-v3-v20240930_626MB, WhisperKit 1.1.1, energy VAD`. Android: `# Transcribed on the phone (<device>) with ggml-large-v3-turbo-q5_0.bin, whisper.cpp 1.9.6, Silero VAD 6.2.0` |
| Microphone source (Android) | `# Microphone source: UNPROCESSED` or `# Microphone source: VOICE_RECOGNITION` |

The made-up line filter is mt.py's `screen_made_up`, run with `context = "recording"` (the phone's audio is its own
recording). Its patterns and constants are in [`made_up.json`](made_up.json).

**Signs of doubt (1.20.0).** A line the filter keeps can still be one Whisper made up. `mark_doubt` gives each kept
line its signs and their weights (`doubt_signs` in the constants of `core_vectors.json`); signs weighing 3 or more
(`doubt_strength`) make the line doubtful. A doubtful line is never left out: it is greyed in the apps and marked in
every text file. The phones work out the signs found in the text and the times, after the made-up lines are left out:

| Sign | Weight | When |
|---|---|---|
| `loop` | 2 | one word 4 times, or a phrase of 2 to 4 words 3 times, back to back (words compared as `_cut_loops` compares them), or a loop `_cut_loops` cut |
| `fast` / `quick` | 2 / 1 | over 30 / over 20 letters a second, for a line of 0.3 s or more (`_letters`: Han, kana and Hangul count 2.5) |
| `copy` / `copy-short` | 2 / 1 | the same words (`outro_key`, 2 words or more) as the line before it, at most 10 s later; `-short`: fewer than 3 different words |
| `repeated` / `repeated-short` | 2 / 1 | the same words (3 or more) 3 times within 600 s: every copy in the run; `-short`: fewer than 3 different words |

mt.py also has `no-speech` (3), `quiet`, `no-speech-audible`, `lang-island` and `past-audio` (1 each), from what the
speech detector heard and from the other decodes; a phone keeps such a sign on a line it loaded and never adds one.
The signs are listed strongest first, then in `doubt_signs` order. The vectors are `doubt`, `doubt_note` and the
`looped` and `letters` lists of `made_up`.

## 2. A meeting on the phone

Each meeting is a folder shaped like an mt.py data folder, so `mt.py list` and the Mac app list it.

```
<app storage>/data/<yyyyMMdd-HHmmss>[-<name>]/
    audio.wav          16 kHz, mono, 16-bit PCM, a 44-byte header
    transcript.json    only when the transcription is complete
    phone.json         the phone's own state (mt.py and the Mac app ignore it)
    checkpoint/        the finished chunks of a transcription that is not complete
```

- The folder name is the local time the recording began and the meeting's name: `20261129-140500-weekly`.
  A second folder of the same second and name gets `-2`, `-3`; one without a name is numbered as
  `recording-2` (`_data_path`; vectors `data_folder`).
- A name holds letters, digits, spaces, `-` and `_`, at most 64 characters. This is stricter than mt.py's own
  check (`check_name` refuses only `/`, `\`, `:` and NUL outside Windows), so every phone name is one mt.py and
  Windows accept.
- `audio.wav` is one file. Its header is rewritten every 5 s, and the file is flushed then. At start-up a folder
  whose `phone.json` still says `recording` gets its header repaired: the data size from the file size, rounded down
  to whole samples. 32,000 bytes a second: 115.2 MB an hour.

### `transcript.json`

```json
{
  "source": "phone:iPhone17,2:audio.wav",
  "whisper": "openai_whisper-large-v3-v20240930_626MB",
  "lines": [
    {"t": null, "note": "Transcribed on the phone (iPhone17,2) with openai_whisper-large-v3-v20240930_626MB, WhisperKit 1.1.1, energy VAD"},
    {"t": 4.1, "end": 8.9, "lang": "en", "conf": 0.98, "text": "Let's start with the budget."},
    {"t": 9.4, "end": 14.0, "lang": "de", "conf": 0.41, "text": "Danke, das passt.", "guess": true}
  ],
  "translations": {}
}
```

- `t` and `end` are seconds from the start of `audio.wav`, as numbers.
- `conf` is the probability of the line's language, rounded to 2 decimals; `guess` is there only when true.
- `doubt` (1.20.0) is the line's signs of doubt, strongest first, there only when it has one; `doubtful` is there only
  when true (the signs weigh 3 or more). Both are on speech lines only.
- mt.py's own `transcript.json` (1.19.0) can give a line `"island": {"lang", "conf", "text"}`: the line's first decode,
  in a language heard nowhere else on its track, before it was decoded again in the track's main language. No file but
  `transcript.json` shows it; the phones neither write nor need it, and a reader ignores keys it does not know.
- The lines are in time order; a note and speech at the same second keep their order. Untimed notes (`"t": null`)
  come first. mt.py gives its own header notes `"t": 0` instead, and never sorts a phone's lines again.
- `translations` is always `{}` on the phone: translations are in the `.txt` files.

### `phone.json`

```json
{"schema": 1, "state": "done",
 "created": "2026-11-29T14:05:00+01:00", "recorded_s": 3601.5, "limit_s": 14400,
 "spoken": ["en", "ru"], "granularity": "auto", "translate_to": ["English"],
 "model": "openai_whisper-large-v3-v20240930_626MB", "engine": "WhisperKit 1.1.1", "live": false,
 "pauses": [{"at_s": 1200.0, "length_s": 125.0, "reason": "phone call"}],
 "mic": {"source": "measurement", "voice_processing": false, "route": "Built-in Microphone"},
 "notes": ["[00:31:12] The microphone changed to Headset Microphone"],
 "jobs": [{"started": "2026-11-29T15:05:12+01:00", "model": "openai_whisper-large-v3-v20240930_626MB",
           "audio_s": 3601.5, "proc_s": 610.2, "rtf": 0.17, "thermal_max": "fair"}]}
```

- `state` is one of `recording`, `unfinished`, `transcribing`, `done`, `failed`.
- `spoken` empty means any language, recognised per chunk (the default).
- `mic.source` is `measurement` on the iPhone and `UNPROCESSED` or `VOICE_RECOGNITION` on Android.
- `notes` are what happened during the recording, in `--note` form (`[hh:mm:ss] text` is placed at that time): the
  microphone changed, the app was closed, the storage ran low. The pause notes come from `pauses`. A missing key
  means none.

### `checkpoint/`

One JSON file per finished chunk, `checkpoint/<a>-<b>.json`, for the samples `a` to `b`: the chunk's lines and
the model id. A transcription that starts again skips the chunks whose file exists with the same model, except a
chunk whose only line is a `chunk failed (...)` note: that one is decoded again, as mt.py's `Checkpoint.is_failure`
decides. With another model it starts from the beginning.

## 3. Export

The phone's export folder has the layout of the Mac app's output folder:

```
Meeting Transcriber/<yy-mm-dd hh>/<stem>.transcript.txt
Meeting Transcriber/<yy-mm-dd hh>/<stem>.<Language>.txt     one per translation
Meeting Transcriber/<yy-mm-dd hh>/<stem>.wav                the audio
```

- `<yy-mm-dd hh>` is the hour the meeting began, from its folder name: `20261122-140512-weekly` gives `26-11-22 14`
  (`hour_stamp`).
- `<stem>` is the meeting's name, or `recording` without one. When another meeting's files of that hour already use
  the stem, the next free one is taken: `recording-2`, `recording-3` (`claim_stem`; vectors `claim_stem`).

Share actions:
1. **Text files:** the transcript and every translation.
2. **Audio:** `<stem>.wav`; optionally a smaller copy (AAC in M4A, 64 kbit/s, mono) for messaging apps. mt.py
   reads both.
3. **For the Mac app:** a zip `<yyyyMMdd-HHmmss>-<name>.zip` that holds the folder `<yyyyMMdd-HHmmss>-<name>/` with
   `audio.wav` and no `transcript.json`. Unzipped into the Mac app's data folder
   (`~/Library/Application Support/Meeting Transcriber/data/`), it is listed as a recording to transcribe
   ([`Recordings.swift`](../app/Sources/Core/Recordings.swift)), and the Mac transcribes it with the rules for its own
   recordings. On the command line, as the Mac app runs it:
   `python3 mt.py transcribe "<folder>/audio.wav" --into "<folder>" --stem "<name>"`, with `recording` as the name of a
   meeting that has none. Without `--stem` the files are named after `audio.wav` (`audio.transcript.txt`); with
   `MT_OUT=<output folder>` set they land in that folder's `<yy-mm-dd hh>/`, as the Mac app's do.

## 4. The files of this folder

| File | What it is | Made by |
|---|---|---|
| [`made_up.json`](made_up.json) | the made-up line filter: patterns, their order, the constants of its signs | `tools/export_shared.py` |
| [`made_up_vectors.json`](made_up_vectors.json) | texts with mt.py's kind, sentences and eight screening cases each | `tools/export_shared.py` |
| [`languages.json`](languages.json) | Whisper's 100 languages by the names the Mac app shows; `low_conf`, `unlisted_conf` | `tools/export_shared.py` |
| [`core_vectors.json`](core_vectors.json) | inputs and mt.py's answers: language choice, chunking, the text format, notes, file and folder names, and the filter beyond single texts (trims, repeated outros, real decoded lines replayed) | `tools/export_shared.py` |
| [`speed_contract.json`](speed_contract.json) | the speed check: constants and its exact rules | by hand |
| [`speed_vectors.json`](speed_vectors.json) | inputs of the speed check and the answers its rules give | by hand |
| [`speedcheck/clip.wav`](speedcheck/clip.wav), [`clip.txt`](speedcheck/clip.txt) | the 30 s speed-check clip and its sentences | [`speedcheck/make_clip.sh`](speedcheck/make_clip.sh), once |

The generated files are never edited by hand. After a change to mt.py, run, in `meeting-transcriber/`:

```bash
python3 -I tools/export_shared.py            # writes the four generated files into shared/
python3 -m pytest tests/test_export_shared.py
```

Test vectors that hold floats are compared exactly, except the speed check's, which use the `tolerance` of
`speed_contract.json`.
