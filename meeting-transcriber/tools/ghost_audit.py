"""Meeting Transcriber: find the lines of your latest meetings that Whisper may have made up, and the translations that
may hold text the speaker never said. Read-only: it reads transcript.json and the recorded audio of each meeting, and
writes only into the folder given with --out (never into the app's data folder).

Run on the Mac, in Terminal, from the meeting-transcriber folder, while no recording is running (it uses the app's own
Python, which has numpy and faster-whisper's speech detector):
  "$HOME/Library/Application Support/Meeting Transcriber/venv/bin/python" -I tools/ghost_audit.py --out ~/Desktop/ghost-audit
--out must be a new or empty folder: the audit never replaces a file there (lines.csv may hold your labels).

Options:
  --last 10         the newest N meetings (default 10; 0 = all)
  --data DIR        the app's data folder (default ~/Library/Application Support/Meeting Transcriber/data)
  --no-audio        skip the check of the audio under each line (faster, but the strongest sign is lost)
  --clips           also write a short .wav of each doubtful line (up to 200) into <out>/clips, to listen to
  --show 60         how many doubtful lines summary.txt lists (default 60)
  --me NAME --them NAME   the names a call's two sides have in your transcripts (default You and Them). A side with
                    another name is put on the track it is louder on, and stderr says which.
  --score FILE      after you filled in lines.csv's 'label' column (real, made_up, wrong_words, unsure) and, where a line
                    has translations, its 'tr_label' column (ok, bad): how often each sign was right, and the upper
                    bound of how often it would hide real speech

What it writes into --out (all of it holds your meetings' names, words or audio: keep it to yourself; only what
--score prints, which is counts, is meant to be shared):
  summary.txt   the counts, then the most doubtful lines with their signs and translations
  lines.csv     every spoken line with its signs, for labelling (open it in Numbers or Excel)
  clips/        with --clips: the doubtful lines' audio, from the track each line was checked on, named by its place
                in summary.txt

A sign is a reason for doubt, not proof. Strength: no-speech 3; loop, dup, repeat3 2; the rest 1; translation signs
count only for the order of the list. The numbers below come from the labelled test lines in
tests/data/screen_cases.jsonl: 177 made-up lines that today's filter still shows and 165 real ones, read sentences on
synthetic audio, not conversation. So '0 real' there says little about back-channels, repeated agenda items or several
people saying the same thing.
  no-speech     the speech detector hears no speech under the line (the strongest sign; not measurable on the test lines)
  quiet         the line is 25 dB or more below the track's usual speech level
  loop          one word 5 times, or a 2-4 word phrase 3 times, back to back (6 made-up, 0 real)
  fast          more than 20 letters a second (20 made-up, 0 real; real lines reach 19.3, so it is weak)
  dup           the same text (3+ words) as the same voice's line before it within 10 s (22 made-up, 0 real)
  repeat3       the same text (3+ words) 3 times from one voice within a minute (21 made-up, 0 real, 1 unsure)
  repeat3-far   the same, spread over up to 10 minutes (weak: a speaker may come back to an agenda item)
  lang-island   a language the meeting otherwise does not use (under 5 % of its speech and under 3 different texts),
                unlike the lines on both sides of it
  lang?         Whisper was unsure of the language ([xx?] in the transcript); shown, not counted as doubt alone
Translation signs (each per target language):
  tr-newline    the translation has line breaks: in the .txt file the extra lines stand without a time
  tr-label      it starts with a label such as "Translation:"
  tr-framing    it starts as an assistant's reply ("Here is the translation", "I cannot translate", ...)
  tr-longer     3 times longer than the source or more (and over 25 letters): text was added
  tr-shorter    under a third of a long source: text was left out (a number in digits counts as a word)
  tr-loop       a loop at least 2 repeats longer than any repeat in the source
  tr-script     mostly not in the target language's script (e.g. Cyrillic in a Vietnamese file); capitalised names
                copied from the source are not counted
  tr-same       the same translation (7+ words or 22+ letters) for 3 or more different source lines
  tr-stale      a live translation of an earlier version of the line
"""
import argparse
import collections
import csv
import io
import json
import math
import re
import struct
import sys
import unicodedata
import wave
from pathlib import Path

RATE = 16000
DUP_S, REPEAT_S = 10.0, 600.0
FAST_LPS = 20.0
QUIET_DB = 25.0
NO_SPEECH_P = 0.35          # Silero's own "speech has ended" threshold (faster-whisper: 0.5 - 0.15)
MARGIN_S = 0.5              # around a line, for the speech check: Whisper's times can be off by a little
STRENGTH = {"no-speech": 3, "loop": 2, "repeat3": 2, "dup": 2, "fast": 1, "lang-island": 1, "repeat3-far": 1, "quiet": 1}


# ---------- text ----------
def norm(text):
    return re.sub(r"\W+", " ", unicodedata.normalize("NFKC", text).casefold()).strip()


def letters(text):
    """Letters, with Han, kana and Hangul at a weight of 2.5 (one such character is a syllable or more: Japanese and
    Chinese text has a half to a third of the characters of its English translation)."""
    n = 0.0
    for ch in text:
        if ch.isalpha():
            n += 2.5 if "぀" <= ch <= "ヿ" or "㐀" <= ch <= "鿿" or "가" <= ch <= "힯" else 1.0
    return n


def looped(words):
    """One word 5 times, or a 2-4 word phrase 3 times, back to back ('да, да, да, да' is not a loop)."""
    for n, times in ((1, 5), (2, 3), (3, 3), (4, 3)):
        for s in range(len(words) - n * times + 1):
            unit = words[s:s + n]
            if all(words[s + k * n:s + (k + 1) * n] == unit for k in range(1, times)):
                return True
    return False


def max_run(words):
    """The most times a 1-4 word unit comes back to back."""
    best = 1
    for n in (1, 2, 3, 4):
        for s in range(len(words) - n + 1):
            k = 1
            while words[s + k * n:s + (k + 1) * n] == words[s:s + n]:
                k += 1
            best = max(best, k)
    return best


SCRIPTS = {"LATIN": "Latin", "CYRILLIC": "Cyrillic", "ARABIC": "Arabic", "HEBREW": "Hebrew", "GREEK": "Greek",
           "THAI": "Thai", "DEVANAGARI": "Devanagari", "HANGUL": "Hangul", "HIRAGANA": "Kana", "KATAKANA": "Kana",
           "CJK": "Han"}
EXPECT = {
    "Cyrillic": "russian ukrainian belarusian bulgarian serbian macedonian kazakh kyrgyz mongolian tajik tatar bashkir "
                "ru uk be bg sr mk kk ky mn tg tt ba",
    "Latin": "english vietnamese german french spanish italian portuguese polish dutch turkish indonesian czech swedish "
             "norwegian danish finnish romanian hungarian croatian slovak slovenian lithuanian latvian estonian malay "
             "tagalog filipino swahili catalan galician basque icelandic irish welsh albanian azerbaijani uzbek "
             "en vi de fr es it pt pl nl tr id cs sv no nb da fi ro hu hr sk sl lt lv et ms tl sw ca gl eu is ga cy sq az uz",
    "Han": "chinese mandarin cantonese zh yue",
    "Japanese": "japanese ja",
    "Korean": "korean ko",
    "Arabic": "arabic persian farsi urdu pashto ar fa ur ps",
    "Hebrew": "hebrew yiddish he yi",
    "Greek": "greek el",
    "Thai": "thai th",
    "Devanagari": "hindi marathi nepali sanskrit hi mr ne sa",
}
NLLB_SCRIPT = {"Cyrl": "Cyrillic", "Latn": "Latin", "Hans": "Han", "Hant": "Han", "Jpan": "Japanese", "Kore": "Korean",
               "Hang": "Korean", "Arab": "Arabic", "Hebr": "Hebrew", "Grek": "Greek", "Thai": "Thai",
               "Deva": "Devanagari"}
ALLOWED = {"Japanese": {"Kana", "Han"}, "Korean": {"Hangul", "Han"}}


def target_name(key):
    """The language of a translation's key: 'Vietnamese' (Claude, or live), 'vie_Latn [facebook/nllb-…]',
    'vi [mlx-community/translategemma-…] business' -> 'Vietnamese', 'vie_Latn', 'vi'."""
    return key.replace(" (live)", "").split(" [", 1)[0].strip()


def tag_of(key):
    """A translation's key as one word for the signs column: 'Vietnamese', 'Vietnamese/live', 'vie_Latn/nllb',
    'vi/translategemma'."""
    name = target_name(key).replace(" ", "_")
    if key.endswith(" (live)"):
        return name + "/live"
    m = re.search(r"\[([^\]]+)\]", key)
    return name + ("/" + re.sub(r"[^a-z0-9]+", "", m.group(1).split("/")[-1].lower().split("-")[0]) if m else "")


def expected_script(target):
    """The script a translation into `target` is written in: from a name ('Vietnamese', 'Brazilian Portuguese'), a
    Whisper or TranslateGemma code ('vi', 'pt-BR', 'zh-TW') or an NLLB code ('vie_Latn'); None when it cannot be told."""
    target = target_name(target)
    m = re.search(r"_([A-Z][a-z]{3})\b", target)
    if m:
        return NLLB_SCRIPT.get(m.group(1))
    words = norm(target).split()
    for script, names in EXPECT.items():
        known = set(names.split())
        if any(w in known for w in words):
            return script
    return None


def script_share(text, script):
    """The share of the letters of `text` written in `script` (None with fewer than 8 letters)."""
    counts = collections.Counter()
    for ch in text:
        if ch.isalpha():
            counts[SCRIPTS.get(unicodedata.name(ch, "?").split(" ")[0], "other")] += 1
    total = sum(counts.values())
    if total < 8:
        return None
    ok = ALLOWED.get(script, {script})
    return sum(v for k, v in counts.items() if k in ok) / total


LABEL = re.compile(r"^\s*(translation|translated text|перевод|переклад|bản dịch|traducción|traduction|übersetzung|tradução|"
                   r"traduzione|tłumaczenie|翻译|翻譯|翻訳|번역)\s*[:：]", re.I)
FRAMING = re.compile(r"^\s*(((sure|certainly|of course)[,!.]?\s+)?here('s| is) (the|your) ([\w-]+ ){0,2}translation|as an ai|"
                     r"(i'm sorry,? (but )?)?i (cannot|can't|am unable to|'m unable to) translate (this|that|it|the)"
                     r"( text| line| sentence| request)?\s*([.,:!]|$|without|because|for you)|"
                     r"please provide (me with )?(the|a)( full| complete| original| source)? (text|line|sentence)|"
                     r"вот перевод|đây là bản dịch)", re.I)


def translation_signs(src, out, target):
    signs = []
    if not (out or "").strip():
        return ["tr-empty"]
    if "\n" in out.strip() and "\n" not in src.strip():
        signs.append("tr-newline")
    if LABEL.match(out) and not LABEL.match(src):
        signs.append("tr-label")
    if FRAMING.match(out) and not FRAMING.match(src):
        signs.append("tr-framing")
    ls, lo = letters(src), letters(out)
    lo_num = lo + 8 * len(re.findall(r"\d+(?:[.,\u00a0 ]\d{3})*", out))   # a number in digits stands for a word or two
    if lo > 25 and lo > 3 * max(ls, 1):
        signs.append("tr-longer")
    if ls >= 20 and lo_num < ls / 3:
        signs.append("tr-shorter")
    if looped(norm(out).split()) and max_run(norm(out).split()) > max_run(norm(src).split()) + 1:
        signs.append("tr-loop")
    script = expected_script(target)
    kept = set(re.findall(r"\w*[A-Z]\w*", src)) if norm(out) != norm(src) else set()   # names copied from the source
    share = script_share(" ".join(w for w in re.findall(r"\w+", out) if w not in kept), script) if script else None
    if share is not None and share < 0.5:
        signs.append("tr-script")
    return signs


# ---------- audio ----------
def pcm_layout(path):
    """(channels, start, frames) of a 16 kHz 16-bit WAV: the byte where its samples start and how many frames it holds.
    mt.py's and the app's files (WavFile, WavWriter: one 16-byte fmt chunk, data from byte 44) count to the end of the
    file, as mt.py reads them (cut_short_wav + ffmpeg -ignore_length; follow reads from byte 44): a recording cut short
    (crash, force quit) keeps the header of its last 30-s patch. Bytes after the data that start like a chunk id (an
    imported file's LIST) are not sound."""
    with wave.open(str(path), "rb") as w:
        if w.getsampwidth() != 2 or w.getframerate() != RATE:
            raise ValueError(f"{path.name} is not 16 kHz 16-bit")
        ch, n = w.getnchannels(), w.getnframes()
    with open(path, "rb") as f:
        head = f.read(44)
        if len(head) == 44 and head[36:40] == b"data" and struct.unpack("<IH", head[16:22]) == (16, 1):
            f.seek(44 + n * 2 * ch)
            after = f.read(4)
            if not (len(after) == 4 and all(48 <= c <= 57 or 65 <= c <= 90 or 97 <= c <= 122 or c == 32 for c in after)):
                n = (path.stat().st_size - 44) // (2 * ch)
            return ch, 44, n
    return ch, None, n                       # another layout: read through the wave module


def read_frames(path, layout, start, count):
    ch, offset, n = layout
    start, count = max(0, min(start, n)), max(0, min(count, n - max(0, min(start, n))))
    if offset is None:
        with wave.open(str(path), "rb") as w:
            w.setpos(start)
            return w.readframes(count)
    with open(path, "rb") as f:
        f.seek(offset + start * 2 * ch)
        return f.read(count * 2 * ch)


class Track:
    """One recorded track (audio.wav, mic.wav or system.wav): per 32 ms frame, Silero's speech probability and the
    level in dBFS, computed in 10-minute blocks so a 4-hour recording needs little memory."""
    def __init__(self, path, model):
        self.path, self.prob, self.db = path, [], []
        self.layout = pcm_layout(path)
        ch, block = self.layout[0], 600 * RATE
        if True:
            import numpy as np
            for at in range(0, self.layout[2], block):
                raw = read_frames(path, self.layout, at, block)
                x = np.frombuffer(raw, dtype="<i2").astype("float32") / 32768.0
                if ch > 1:
                    x = x.reshape(-1, ch).mean(axis=1)
                pad = (-len(x)) % 512
                x = np.pad(x, (0, pad))
                frames = x.reshape(-1, 512)
                self.db.extend((20 * np.log10(np.sqrt((frames ** 2).mean(axis=1)) + 1e-9)).tolist())
                if model is not None:
                    self.prob.extend(np.asarray(model(x)).reshape(-1)[:len(frames)].tolist())
        self.frames = len(self.db)
        if self.prob:                       # the side's usual speech level: the median of the frames Silero calls speech
            speech = sorted(d for p, d in zip(self.prob, self.db) if p >= 0.5)
            self.speech_db = speech[len(speech) // 2] if speech else None
        else:                               # without Silero: the 90th percentile of the frames' level (weaker: a side
            loud = sorted(self.db)          # that speaks under a tenth of the time gets its noise as the reference)
            self.speech_db = loud[int(len(loud) * 0.9)] if loud else None

    def span(self, t0, t1):
        a, b = max(0, int(t0 * RATE / 512)), min(self.frames, int(math.ceil(t1 * RATE / 512)))
        return (a, b) if b > a else None

    def max_prob(self, t0, t1):
        s = self.span(t0, t1)
        return max(self.prob[s[0]:s[1]]) if s and self.prob else None

    def level(self, t0, t1):
        s = self.span(t0, t1)
        if not s:
            return None
        e = [10 ** (d / 10) for d in self.db[s[0]:s[1]]]
        return 10 * math.log10(sum(e) / len(e) + 1e-18)


def vad_model():
    """Silero's speech probability per 512-sample frame, as a function of a 1-D float32 array whose length is a multiple
    of 512: faster-whisper 1.2 takes the array as it is, 1.1 as one row of a batch; None when neither works."""
    try:
        from faster_whisper.vad import get_vad_model
        import numpy as np
        model = get_vad_model()
        probe = np.zeros(512 * 4, dtype="float32")
        for shape in ((-1,), (1, -1)):
            try:
                got = np.asarray(model(probe.reshape(shape))).reshape(-1)
            except AssertionError:
                continue
            if len(got) == 4:
                return lambda x, shape=shape: np.asarray(model(x.reshape(shape))).reshape(-1)
        raise RuntimeError("this faster-whisper's speech detector has an interface this script does not know")
    except Exception as e:
        print(f"the speech detector could not be loaded ({type(e).__name__}: {e}); the audio is checked by level only",
              file=sys.stderr)
        return None


def fw_version():
    try:
        import faster_whisper
        return faster_whisper.__version__
    except Exception:
        return "?"


# ---------- one meeting ----------
def side_of(line):
    """The side of a call a line is on ('You' or 'Them', a renamed side by its name), '' for one track."""
    return re.sub(r"\s+\d+$", "", (line.get("speaker") or "").strip())


def speaker_name(name, default):
    """mt.py's speaker_name: what --me/--them become on the lines."""
    return re.sub(r"\s+", " ", re.sub(r"[<>]", " ", name or "")).strip() or default


def call_sides(lines, tracks, me, them):
    """{side: 'mic.wav' or 'system.wav'} of a call (both files in the folder): --me/--them where they name a side, any
    other side (names set in the app, changed between meetings) to the track that is louder under its lines (your voice
    is on the microphone only; the other side is loudest in the computer's sound)."""
    by_name = {tr.path.name: tr for tr in tracks}
    if not {"mic.wav", "system.wav"} <= set(by_name):
        return {}
    me, them = speaker_name(me, "You"), speaker_name(them, "Them")
    sides = {}
    for l in lines:
        raw = (l.get("speaker") or "").strip()
        sides.setdefault(raw if raw in (me, them) else side_of(l), []).append(l)
    out = {side: ("mic.wav" if side == me else "system.wav") for side in sides if side in (me, them)}
    louder = {}                                  # an unnamed side: its median level on the microphone over the computer's sound
    for side, ls in sides.items():
        if side in out:
            continue
        d = sorted(a - b for a, b in ((by_name["mic.wav"].level(float(l["t"]), float(l.get("end") or l["t"]) + 0.3),
                                       by_name["system.wav"].level(float(l["t"]), float(l.get("end") or l["t"]) + 0.3))
                                      for l in ls) if a is not None and b is not None)
        if d:
            louder[side] = (d[(len(d) - 1) // 2] + d[len(d) // 2]) / 2
    mine = max(louder, key=louder.get) if louder and "mic.wav" not in out.values() else None   # one microphone side
    if mine is not None and louder[mine] <= 0:     # no side is louder on the microphone (only the other side spoke)
        mine = None
    for side in louder:
        out[side] = "mic.wav" if side == mine else "system.wav"
        print(f"  <{side}> is neither --me nor --them: checked on {out[side]}", file=sys.stderr)
    return out


def own_tracks(line, tracks, sides):
    """The tracks a line was heard on: its side's track in a call (call_sides), every track otherwise."""
    raw = (line.get("speaker") or "").strip()
    want = sides.get(raw) or sides.get(side_of(line))
    return [tr for tr in tracks if tr.path.name == want] or tracks


def finite(v):
    try:
        return math.isfinite(float(v))
    except (TypeError, ValueError):
        return False


def audit_meeting(folder, doc, model, use_audio, me="You", them="Them"):
    lines = [l for l in doc.get("lines", []) if isinstance(l, dict) and isinstance(l.get("text"), str) and finite(l.get("t"))
             and (l.get("end") is None or finite(l["end"]))]
    tracks = []
    if use_audio:
        for name in ("audio.wav", "mic.wav", "system.wav"):
            if (folder / name).is_file():
                try:
                    tracks.append(Track(folder / name, model))
                except Exception as e:
                    print(f"{folder.name}/{name}: {type(e).__name__}: {e}", file=sys.stderr)
        if any((folder / n).is_file() for n in ("mic.wav", "system.wav")) and \
                {tr.path.name for tr in tracks} & {"mic.wav", "system.wav"} != {"mic.wav", "system.wav"}:
            print(f"{folder.name}: a call with one track missing or unreadable: its audio is not checked", file=sys.stderr)
            tracks = []                 # a side's lines must never be judged on the other side's track
    signs = {id(l): [] for l in lines}
    info = {id(l): {} for l in lines}
    sides = call_sides(lines, tracks, me, them)
    # each line on its own
    for l in lines:
        t, end = float(l["t"]), float(l.get("end") or l["t"])
        dur = max(end - t, 0.0)
        words = norm(l["text"]).split()
        if looped(words):
            signs[id(l)].append("loop")
        if dur >= 0.3 and letters(l["text"]) / dur > FAST_LPS:
            signs[id(l)].append("fast")
        if (l.get("conf") is not None and l["conf"] < 0.5) or l.get("guess"):
            signs[id(l)].append("lang?")
        heard = own_tracks(l, tracks, sides)
        info[id(l)]["track"] = " ".join(tr.path.name for tr in heard)
        if heard:
            probs = [p for p in (tr.max_prob(t - MARGIN_S, max(end, t + 0.3) + MARGIN_S) for tr in heard) if p is not None]
            if probs:
                info[id(l)]["speech_p"] = round(max(probs), 2)
                if model is not None and max(probs) < NO_SPEECH_P:
                    signs[id(l)].append("no-speech")
            rel = [tr.level(t, max(end, t + 0.3)) - tr.speech_db for tr in heard
                   if tr.speech_db is not None and tr.level(t, max(end, t + 0.3)) is not None]
            if rel:
                info[id(l)]["level_db"] = round(max(rel), 1)
                if max(rel) <= -QUIET_DB:
                    signs[id(l)].append("quiet")
    # copies and repeats per voice ('Them 1' and 'Them 2' are two people), language islands per side
    by_side, by_voice = collections.defaultdict(list), collections.defaultdict(list)
    for l in lines:
        by_side[side_of(l)].append(l)
        by_voice[(l.get("speaker") or "").strip()].append(l)
    for voice, ls in by_voice.items():
        ls.sort(key=lambda l: float(l["t"]))
        for a, b in zip(ls, ls[1:]):
            k = norm(b["text"])
            if len(k.split()) >= 3 and k == norm(a["text"]) and float(b["t"]) - float(a["t"]) <= DUP_S:
                signs[id(b)].append("dup")
        recent = collections.defaultdict(list)
        for l in ls:
            k = norm(l["text"])
            if len(k.split()) < 3:
                continue
            recent[k] = [m for m in recent[k] if float(l["t"]) - float(m["t"]) <= REPEAT_S] + [l]
            if len(recent[k]) >= 3:     # 3 copies within a minute: strong; spread over up to 10 minutes: weak
                tag = "repeat3" if float(l["t"]) - float(recent[k][-3]["t"]) <= 60.0 else "repeat3-far"
                for m in recent[k]:
                    if tag not in signs[id(m)]:
                        signs[id(m)].append(tag)
    secs = collections.Counter()
    for l in lines:
        secs[l.get("lang")] += max(float(l.get("end") or l["t"]) - float(l["t"]), 0.5)
    total, main = sum(secs.values()) or 1.0, set()
    for lang, s in secs.most_common():
        if sum(secs[m] for m in main) / total >= 0.95:
            break
        main.add(lang)
    texts = collections.defaultdict(set)    # a language with 3 or more different texts is used, however little
    for l in lines:
        texts[l.get("lang")].add(norm(l["text"]))
    main |= {lang for lang, ts in texts.items() if len(ts) >= 3}
    for side, ls in by_side.items():
        ls.sort(key=lambda l: float(l["t"]))
        for n, l in enumerate(ls):
            lang = l.get("lang")
            prev = ls[n - 1].get("lang") if n else None
            nxt = ls[n + 1].get("lang") if n + 1 < len(ls) else None
            if lang and lang not in main and lang != prev and lang != nxt:
                signs[id(l)].append("lang-island")
    # translations: the live ones (tr) and the finished ones kept in transcript.json (index-aligned with its lines)
    tr = {id(l): {} for l in lines}                    # line -> {target: (text, by)}
    all_lines = doc.get("lines", [])
    for key, out in (doc.get("translations") or {}).items():
        if not isinstance(out, list):
            continue
        for l, text in zip(all_lines, out):
            if isinstance(l, dict) and id(l) in tr and isinstance(text, str):
                tr[id(l)][key] = (text, "" if "[" in key else "claude")
    for l in lines:
        finals = {text for text, _ in tr[id(l)].values()}
        for target, text in (l.get("tr") or {}).items():
            if not isinstance(text, str):
                continue
            if l.get("tr_of") not in (None, l["text"]):    # shown live, in no file: the final pass translated anew
                signs[id(l)].append(f"tr-stale:{tag_of(target + ' (live)')}")
            elif text not in finals:                       # the same text the final pass reused is one translation
                by = (l.get("tr_by") or {}).get(target) or ("nllb" if l.get("tr_offline") else "claude")
                tr[id(l)][f"{target} (live)"] = (text, by)
    same = collections.defaultdict(lambda: collections.defaultdict(set))
    for l in lines:
        for target, (text, _) in tr[id(l)].items():
            for s in translation_signs(l["text"], text, target):
                signs[id(l)].append(f"{s}:{tag_of(target)}")
            k = norm(text)
            if len(k.split()) >= 7 or letters(text) >= 22:
                same[target][k].add(norm(l["text"]))
    for l in lines:
        for target, (text, _) in tr[id(l)].items():
            if len(same[target].get(norm(text), ())) >= 3:
                signs[id(l)].append(f"tr-same:{tag_of(target)}")
    rows = []
    for l in lines:
        s = list(dict.fromkeys(signs[id(l)]))
        strength = sum(STRENGTH.get(x, 0) for x in s if ":" not in x)       # the spoken line's own signs only
        strength -= STRENGTH["dup"] if "dup" in s and "repeat3" in s else 0      # one copy is one piece of evidence
        rows.append({"meeting": folder.name, "t": l["t"], "end": l.get("end"), "side": side_of(l), "lang": l.get("lang"),
                     "conf": l.get("conf"), "text": l["text"], "signs": " ".join(s), "strength": strength,
                     "speech_p": info[id(l)].get("speech_p", ""), "level_db": info[id(l)].get("level_db", ""),
                     "track": info[id(l)].get("track", ""),
                     "translations": " || ".join(f"{tag_of(k)}{' by ' + by if by else ''}: {v.strip()}".replace("\n", " ⏎ ")
                                                 for k, (v, by) in tr[id(l)].items()), "label": "", "tr_label": ""})
    return rows, tracks


def hms(t):
    t = int(float(t))
    return f"{t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}"


def write_clip(row, tracks, dest):
    t, end = float(row["t"]), float(row["end"] or row["t"])
    end = min(max(end, t), t + 60.0)        # an end before t, or far after it, must not copy the whole recording
    own = [tr for tr in tracks if tr.path.name in row["track"].split()] or tracks      # the line's own track
    best = max(own, key=lambda tr: tr.level(t, max(end, t + 0.3)) or -999)
    raw = read_frames(best.path, best.layout, max(0, int((t - 1.0) * RATE)), int((end - t + 2.0) * RATE))
    ch = best.layout[0]
    with wave.open(str(dest), "wb") as o:
        o.setnchannels(ch); o.setsampwidth(2); o.setframerate(RATE); o.writeframes(raw)


# ---------- scoring labels ----------
def upper_bound(k, n, alpha=0.05):
    """One-sided 95 % upper bound of a proportion k/n (Clopper-Pearson, by bisection)."""
    if n == 0 or k >= n:
        return 1.0
    c = math.lgamma(n + 1)                  # in log space: math.comb(n, i) overflows a float from n = 1030
    cdf = lambda p: sum(math.exp(c - math.lgamma(i + 1) - math.lgamma(n - i + 1) + i * math.log(p) + (n - i) * math.log1p(-p))
                        for i in range(k + 1))
    lo, hi = k / n, 1.0
    for _ in range(60):
        mid = (lo + hi) / 2
        lo, hi = (mid, hi) if cdf(mid) > alpha else (lo, mid)
    return hi


def score(path):
    """The labels of lines.csv against the signs. `label` (the spoken line): real, made_up, wrong_words (real speech, the
    words misheard), unsure. `tr_label` (its translations): ok, bad (text added, a reply instead of a translation, left in
    the original, a line the speaker never said). Blank and unsure are left out."""
    try:
        text = Path(path).expanduser().read_bytes().decode("utf-8-sig")
    except UnicodeDecodeError:
        sys.exit(f"{path} is not UTF-8: in Numbers use File > Export To > CSV (Unicode UTF-8); in Excel save as 'CSV UTF-8'")
    try:                                    # only the delimiter is guessed: a sample without "" would turn doubled quotes off
        delimiter = csv.Sniffer().sniff(text[:4096], delimiters=",;\t").delimiter
    except csv.Error:
        delimiter = ","
    rows = list(csv.DictReader(io.StringIO(text), delimiter=delimiter))
    if not rows or "label" not in rows[0] or "signs" not in rows[0]:
        sys.exit(f"{path}: no 'label' and 'signs' columns: save it as CSV (UTF-8) from Numbers or Excel")
    for r in rows:                          # 'Made up', 'made-up ', 'Real' -> made_up, real
        for col in ("label", "tr_label"):
            r[col] = re.sub(r"[\s-]+", "_", (r.get(col) or "").strip().casefold())
    odd = collections.Counter(r["label"] for r in rows if r["label"] not in ("", "real", "made_up", "wrong_words", "unsure"))
    odd.update(r["tr_label"] for r in rows if r["tr_label"] not in ("", "ok", "bad"))
    if odd:
        print(f"labels not understood, left out: {sum(odd.values())} cells ({len(odd)} different spellings)")
    lab = [r for r in rows if r.get("label") in ("real", "made_up", "wrong_words")]
    print(f"SPOKEN LINES: {len(lab)} labelled (real, made_up or wrong_words)")
    by = collections.defaultdict(collections.Counter)
    for r in lab:
        names = {x for x in r["signs"].split() if ":" not in x and x != "lang?"}
        for x in names | ({"(any sign)"} if names else {"(no sign)"}):
            by[x][r["label"]] += 1
    print(f"  {'sign':12} {'lines':>6} {'made_up':>8} {'wrong_words':>12} {'real':>5}   would hide real speech, at most (95 %)")
    for x, c in sorted(by.items(), key=lambda kv: (kv[0] == "(no sign)", -sum(kv[1].values()))):
        n, loss = sum(c.values()), c["real"] + c["wrong_words"]
        bound = "-  (its made_up count: the made-up lines no sign caught)" if x == "(no sign)" else f"{upper_bound(loss, n):6.1%}"
        print(f"  {x:12} {n:6} {c['made_up']:8} {c['wrong_words']:12} {c['real']:5}   {bound}")
    print("  A sign may hide lines only when that bound is 1 % or less: 0 real or wrong_words among 300 or more lines.")
    tl = [r for r in rows if r.get("tr_label") in ("ok", "bad")]
    print(f"TRANSLATIONS: {len(tl)} labelled (ok or bad)")
    tby = collections.defaultdict(collections.Counter)
    for r in tl:
        names = {x.split(":")[0] for x in r["signs"].split() if x.startswith("tr-")}
        for x in names | ({"(any sign)"} if names else {"(no sign)"}):
            tby[x][r["tr_label"]] += 1
    print(f"  {'sign':12} {'lines':>6} {'bad':>5} {'ok':>5}   flags a good translation, at most (95 %)")
    for x, c in sorted(tby.items(), key=lambda kv: (kv[0] == "(no sign)", -sum(kv[1].values()))):
        n = sum(c.values())
        bound = "-  (its bad count: the bad translations no sign caught)" if x == "(no sign)" else f"{upper_bound(c['ok'], n):6.1%}"
        print(f"  {x:12} {n:6} {c['bad']:5} {c['ok']:5}   {bound}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--data", default=str(Path.home() / "Library/Application Support/Meeting Transcriber/data"))
    ap.add_argument("--out")
    ap.add_argument("--last", type=int, default=10)
    ap.add_argument("--no-audio", action="store_true")
    ap.add_argument("--clips", action="store_true")
    ap.add_argument("--show", type=int, default=60)
    ap.add_argument("--score")
    ap.add_argument("--me", default="You")
    ap.add_argument("--them", default="Them")
    a = ap.parse_args()
    if a.score:
        return score(a.score)
    if not a.out:
        ap.error("--out is required, e.g. --out ~/Desktop/ghost-audit")
    data, out = Path(a.data).expanduser().resolve(), Path(a.out).expanduser().resolve()
    if out == data or data in out.parents:
        ap.error("--out must lie outside the data folder: this audit never writes there")
    if not data.is_dir():
        ap.error(f"no data folder at {data} (give it with --data)")
    taken = [n for n in ("lines.csv", "summary.txt", "clips") if (out / n).exists() or (out / n).is_symlink()]
    if taken:                               # never replace a file: your labels, your notes, a link
        ap.error(f"{out} already holds {', '.join(taken)}: give a new folder with --out")
    import time
    stamp = lambda p: p.name[:15] if re.match(r"\d{8}-\d{6}", p.name) else \
        time.strftime("%Y%m%d-%H%M%S", time.localtime((p / "transcript.json").stat().st_mtime))
    folders = sorted((p.parent for p in data.glob("*/transcript.json")), key=lambda p: (stamp(p), p.name))
    if not folders:
        ap.error(f"no meeting (<folder>/transcript.json) in {data}: give the app's data folder with --data")
    if a.last:
        folders = folders[-a.last:]
    model = None if a.no_audio else vad_model()
    out.mkdir(parents=True, exist_ok=True)
    rows, per_meeting, tracks_of = [], [], {}
    for folder in folders:
        print(f"{folder.name} ...", file=sys.stderr, flush=True)
        try:
            doc = json.loads((folder / "transcript.json").read_text(encoding="utf-8"))
            got, tracks = audit_meeting(folder, doc, model, not a.no_audio, a.me, a.them)
        except Exception as e:
            print(f"{folder.name}: skipped, transcript.json unreadable or of an unexpected shape ({type(e).__name__}: {e})",
                  file=sys.stderr)
            continue
        tracks_of[folder.name] = tracks if a.clips else []
        rows.extend(got)
        per_meeting.append((folder.name, len(got), sum(1 for r in got if r["strength"] >= 2),
                            sum(1 for r in got if any(":" in s for s in r["signs"].split())),
                            ", ".join(sorted(f"{tr.path.name} {tr.frames * 512 // RATE} s" for tr in tracks))
                            or "no audio checked"))
    fields = ["meeting", "t", "end", "side", "lang", "conf", "text", "signs", "strength", "speech_p", "level_db", "track",
              "translations", "label", "tr_label"]
    with open(out / "lines.csv", "w", encoding="utf-8", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)
    base = collections.Counter(s.split(":")[0] for r in rows for s in r["signs"].split())
    rank = lambda r: r["strength"] + len({x.split(":")[0] for x in r["signs"].split() if ":" in x})
    doubtful = sorted((r for r in rows if rank(r) > 0), key=lambda r: (-rank(r), r["meeting"], float(r["t"])))
    from_suspect = sum(1 for r in rows if r["translations"] and r["strength"] >= 2)
    tr_lines = sum(1 for r in rows if r["translations"])
    detector = (f"Silero (faster-whisper {fw_version()})" if model is not None
                else "off (level only)" if not a.no_audio else "off")
    text = ["PRIVATE: this file, lines.csv and the clips hold your meetings' names, words and audio. Do not send them;",
            "share only what --score prints (counts).", "",
            f"SUMMARY: {len(per_meeting)} meeting(s), {len(rows)} spoken lines; "
            f"{sum(1 for r in rows if r['strength'] >= 2)} with a strong sign (2 or more), {len(doubtful)} with any sign",
            f"  speech detector: {detector}",
            "  signs: " + ", ".join(f"{k} {v}" for k, v in base.most_common()),
            f"  translated lines: {tr_lines}; of them from a source line with a strong sign: {from_suspect}",
            "", "PER MEETING (lines, strong, with a translation sign, audio checked):"]
    text += [f"  {m}: {n} lines, {s} strong, {t} translation signs ({au})" for m, n, s, t, au in per_meeting]
    text += ["", f"MOST DOUBTFUL LINES (up to {a.show}; speech_p = the speech detector's highest probability under the "
             "line, level = dB against the side's usual speech):"]
    for r in doubtful[:a.show]:
        text.append(f"  {r['meeting']} [{hms(r['t'])}] [{r['lang']}] {('<' + r['side'] + '> ') if r['side'] else ''}"
                    f"{r['text'][:140]}")
        text.append(f"      signs: {r['signs']}; speech_p {r['speech_p']}, level {r['level_db']}")
        if r["translations"] and any(":" in s for s in r["signs"].split()):
            text.append(f"      translations: {r['translations'][:300]}")
    (out / "summary.txt").write_text("\n".join(text) + "\n", encoding="utf-8")
    if a.clips:
        (out / "clips").mkdir(exist_ok=True)
        n = 0
        for place, r in enumerate(doubtful, 1):        # the place in summary.txt's order makes each name unique
            tracks = tracks_of.get(r["meeting"]) or []
            if not tracks or n >= 200:
                continue
            write_clip(r, tracks, out / "clips" / f"{place:03d}_{r['meeting']}_{hms(r['t']).replace(':', '')}.wav")
            n += 1
    print("\n".join(text[3:8]))
    print(f"written: {out / 'summary.txt'}, {out / 'lines.csv'}" + (f", {out / 'clips'}" if a.clips else ""))
    print("These files hold your meetings: do not send them; send only what --score prints.")


if __name__ == "__main__":
    main()
