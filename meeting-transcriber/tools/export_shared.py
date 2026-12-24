#!/usr/bin/env python3
"""Writes the phone apps' shared files from mt.py, so that the iPhone and Android ports behave as mt.py does.

    python3 -I tools/export_shared.py [--out <folder>]        (default: shared/ beside this folder)

Writes made_up.json (the made-up line filter's patterns and constants), made_up_vectors.json (texts with mt.py's own
answers), languages.json (Whisper's languages by the names the Mac app shows) and core_vectors.json (inputs and mt.py's
answers for the transcript format, language choice, chunking, notes and file names). Every expected value is computed by
calling mt.py's own functions; the comments name the mt.py lines each comes from (line numbers of mt.py 1.13.2). A value
that only exists as a literal inside a function (a regex, a threshold) is copied here and checked against that
function's source at every run, so a change in mt.py stops the export instead of exporting a stale value.

The output is the same bytes on every run: keys sorted, Python's float repr, LF line ends, a final newline. The CI job
shared-files runs this and fails on any difference from the committed files. speed_contract.json, speed_vectors.json,
FORMAT.md and speedcheck/ are hand-written: this script never writes or deletes them.
Standard library only; mt.py is loaded from the folder above this one, with its data folder pointed at a temporary one.
"""
import argparse
import ast
import contextlib
import copy
import hashlib
import importlib.util
import inspect
import io
import json
import os
import re
import sys
import tempfile
import unicodedata
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent                                   # meeting-transcriber/
GENERATED = ("made_up.json", "made_up_vectors.json", "languages.json", "core_vectors.json")
GENERATED_FROM = "meeting-transcriber/mt.py (tools/export_shared.py); do not edit by hand"


def load_mt():
    """mt.py as a module, with no MT_* setting of this shell (they change model names, the output folder, the events) and
    a temporary data folder, so nothing is written into the repository."""
    for key in [k for k in os.environ if k.startswith("MT_")]:
        del os.environ[key]
    os.environ["MT_HOME"] = tempfile.mkdtemp(prefix="mt-export-")
    spec = importlib.util.spec_from_file_location("mt", ROOT / "mt.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


mt = load_mt()


def literal(func, text):
    """`text`, after checking that it is written in the source of `func` (a value copied out of mt.py by hand)."""
    source = inspect.getsource(func)
    if text not in source:
        sys.exit(f"export_shared.py: {text!r} is no longer in mt.py's {func.__name__}: update the export")
    return text


def number(func, text, kind=float):
    """The number written in `text`, after checking that `text` is in the source of `func` (see literal)."""
    return kind(re.search(r"-?\d+(?:\.\d+)?", literal(func, text)).group())


def default(func, name):
    return inspect.signature(func).parameters[name].default


# ---------- made_up.json ----------
def turkish_i(text):
    """U+0130 (İ) and U+0131 (ı) as i. Python's re.I equates both with i (sre's own case table); ICU, behind
    NSRegularExpression and Android's java.util.regex, does not. The phones map both in the text they match and the
    patterns are exported mapped the same way; check_written_out confirms every vector's answer at each export."""
    return text.replace("İ", "i").replace("ı", "i")


# ß and ẞ in the match key. ICU folds case fully, so with .caseInsensitive 'tschüss' matches 'Tschüß' and 'lasst'
# matches 'Laßt'; Python's re.I and Java do not. The phones write both as this private-use code point, which has no
# case and no folding, and which the exported word class counts as a word character, as Python counts ß.
SHARP_S = "\uE000"


def sharp_s(text):
    return text.replace("ß", SHARP_S).replace("ẞ", SHARP_S)


def plain(text):
    """_made_up_kind's `plain` (mt.py:3802): NFKC, runs of white space made one space, ends trimmed."""
    return re.sub(r"\s+", " ", unicodedata.normalize("NFKC", text)).strip()


def match_key(text):
    """The text a phone matches the patterns against: plain, then turkish_i, then ß and ẞ as SHARP_S. Every step maps
    one character to one, so a match ends at the same index in the key and in `plain`."""
    return sharp_s(turkish_i(plain(text)))


def check_pattern(pattern):
    """A pattern the phones can compile as it is: anchored at the start (so mt.py's re.match and a search agree) and with
    no '{' or '}' outside a {m,n} quantifier or an escape (ICU on Android refuses a bare '}')."""
    if not pattern.startswith("^"):
        sys.exit(f"export_shared.py: a made-up pattern is not anchored with ^: {pattern[:60]!r}")
    rest = re.sub(r"\\.", "", pattern)
    rest = re.sub(r"\{\d+(?:,\d*)?\}", "", rest)
    if "{" in rest or "}" in rest:
        sys.exit(f"export_shared.py: a made-up pattern has a bare brace: {pattern[:60]!r}")
    if any(c in pattern for c in ("ß", "ẞ", SHARP_S)):
        sys.exit(f"export_shared.py: a made-up pattern holds ß, ẞ or U+E000, which the match key replaces: {pattern[:60]!r}")
    return pattern


# Python's \w, \W and \b, written out for the phones. ICU (NSRegularExpression, Android's java.util.regex) and Java
# with UNICODE_CHARACTER_CLASS count combining marks (the Arabic tanween U+064B) and the joiners U+200C and U+200D as
# word characters, and ICU's \b skips marks; Python's \w is a letter (L*), a number (N*) or '_' (category_ranges checks
# this over every code point). Each class is case-sensitive, (?-i:...), because ICU adds the case partners of a set's
# members in a case-insensitive pattern, which puts U+0345 (a mark, folded to iota) into [\p{L}]. Measured on ICU 74
# (NSRegularExpression of the Swift 6.0.3 toolchain for Linux) and OpenJDK 21.
WORD_CHARS = r"\p{L}\p{N}_\uE000"                    # \uE000: SHARP_S
WORD = "(?-i:[" + WORD_CHARS + "])"                    # \w
NON_WORD = "(?-i:[^" + WORD_CHARS + "])"               # \W
NON_WORD_OR_UNDERSCORE = r"(?-i:[^\p{L}\p{N}\uE000])"  # [\W_]
BOUNDARY = f"(?:(?<={WORD})(?!{WORD})|(?<!{WORD})(?={WORD}))"   # \b


def class_end(pattern, start):
    """The index after the ']' that closes the character class opened at `start`."""
    i = start + 1
    if pattern[i:i + 1] == "^":
        i += 1
    if pattern[i:i + 1] == "]":                         # a ']' first in a class is a member
        i += 1
    while i < len(pattern) and pattern[i] != "]":
        i += 2 if pattern[i] == "\\" else 1
    if i >= len(pattern):
        sys.exit(f"export_shared.py: an unclosed character class in a made-up pattern: {pattern[start:start + 40]!r}")
    return i + 1


def written_out_class(text):
    """One character class of a pattern with \\w or \\W written out (see WORD); a class without them as it is."""
    members = re.findall(r"\\.|.", text[1:-1], re.S)
    if r"\b" in members:
        sys.exit(f"export_shared.py: \\b inside a class (a backspace) in a made-up pattern: {text!r}")
    if r"\w" not in members and r"\W" not in members:
        return text
    if text == r"[\W_]":
        return NON_WORD_OR_UNDERSCORE
    others = [m for m in members if m != r"\w"]
    caseless = all(c == c.lower() == c.upper() == c.casefold() for m in others for c in m[-1:])
    if members[0] == "^" or r"\W" in members or "-" in others[:-1] or not caseless:
        # \W with other members, a negated class, a range, or a cased member that (?-i:...) would make case-sensitive
        sys.exit(f"export_shared.py: a character class the export cannot write out for the phones: {text!r}")
    return "(?-i:[" + WORD_CHARS + "".join(others) + "])"


def written_out(pattern, written):
    r"""`pattern` with Python's \w, \W, [\W_], classes holding \w, and \b written out as the phones' engines need them;
    each replacement is added to `written` (Python's form: the phones' form)."""
    out, i = [], 0
    while i < len(pattern):
        if pattern[i] == "\\":
            token = pattern[i:i + 2]
            if token == r"\B":
                sys.exit("export_shared.py: \\B in a made-up pattern: write it out in written_out first")
            i += 2
        elif pattern[i] == "[":
            end = class_end(pattern, i)
            token, i = pattern[i:end], end
        else:
            token, i = pattern[i], i + 1
        if token in (r"\w", r"\W", r"\b"):
            phone = {r"\w": WORD, r"\W": NON_WORD, r"\b": BOUNDARY}[token]
        else:
            phone = written_out_class(token) if token.startswith("[") else token
        if phone != token:
            written[token] = phone
        out.append(phone)
    return "".join(out)


def read_back(exported, written):
    """The Python pattern an exported one was written out from: every replacement undone, the longest first."""
    for token, phone in sorted(written.items(), key=lambda item: -len(item[1])):
        exported = exported.replace(phone, token)
    return exported


def all_chars():
    """Every code point but the surrogates, as one string."""
    return "".join(chr(c) for c in range(sys.maxunicode + 1) if not 0xD800 <= c <= 0xDFFF)


def check_classes(written, ranges):
    r"""Every class written out, read by Python's re (\p{L}\p{N} as their ranges), holds the match key's form of exactly
    the characters that Python's own form holds, over every code point but SHARP_S itself (a text holding U+E000 is read
    as holding ß). \b is checked at every position of that same string, which puts each code point beside the next."""
    chars = all_chars().replace(SHARP_S, "")
    key = sharp_s(chars)                                   # one character for one: the indices stay
    for token, phone in written.items():
        want = [m.start() for m in re.finditer(token, chars, re.I)]
        got = [m.start() for m in re.finditer(phone.replace(r"\p{L}\p{N}", ranges), key, re.I)]
        if want != got:
            sys.exit(f"export_shared.py: {phone!r} does not hold what Python's {token!r} holds")


def category_ranges():
    r"""\p{L}\p{N} as a class body Python's re reads: the ranges of the code points of the categories L* and N* in this
    Python's unicodedata, after checking that they and '_' are exactly what Python's \w matches."""
    chars = all_chars()
    letters = [c for c in chars if unicodedata.category(c)[0] in "LN"]
    if set(re.findall(r"\w", chars)) != set(letters) | {"_"} or unicodedata.category(SHARP_S) != "Co":
        sys.exit("export_shared.py: Python's \\w is no longer the letters, numbers and '_': update WORD_CHARS")
    ranges, first = [], None
    for a, b in zip(letters, letters[1:] + [None]):
        first = a if first is None else first
        if b is None or ord(b) != ord(a) + 1:
            ranges.append((first, a))
            first = None
    escape = lambda c: "\\u%04x" % ord(c) if ord(c) < 0x10000 else "\\U%08x" % ord(c)
    return "".join(escape(a) if a == b else escape(a) + "-" + escape(b) for a, b in ranges)


def check_written_out(original, exported, texts, ranges):
    """The exported pattern, compiled by Python's re (\\p{L}\\p{N} as their ranges), matches the match key of every text
    exactly where mt.py's pattern matches its `plain`, or nowhere when that does not match."""
    again = re.compile(exported.replace(r"\p{L}\p{N}", ranges), original.flags)
    for text in texts:
        want, got = original.match(plain(text)), again.match(match_key(text))
        if (want.end() if want else None) != (got.end() if got else None):
            sys.exit(f"export_shared.py: the exported pattern {original.pattern[:60]!r} answers {text!r} otherwise than mt.py")
    return exported


def made_up_rules():
    lists = {   # mt.py:3509-3784, each compiled with re.I
        "always": mt.MADE_UP_ALWAYS, "media": mt.MADE_UP_MEDIA, "doubtful": mt.MADE_UP_DOUBTFUL,
        "meeting": mt.MADE_UP_MEETING, "short": mt.MADE_UP_SHORT,
    }
    for name, patterns in lists.items():
        if not all(p.flags & re.I for p in patterns):
            sys.exit(f"export_shared.py: a pattern of MADE_UP_{name.upper()} is not case-insensitive")
    caption = mt.MADE_UP_CAPTION.pattern        # mt.py:3789-3793, compiled WITHOUT re.I; its music words carry (?i:...)
    if mt.MADE_UP_CAPTION.flags & re.I or "|^" not in caption:
        sys.exit("export_shared.py: MADE_UP_CAPTION changed shape (case-insensitive, or its second branch unanchored)")
    texts = sorted({t for text in corpus() for t in (text, *mt._sentences(text))})   # what the phones match
    ranges, written = category_ranges(), {}

    def exported(compiled):
        python = check_pattern(turkish_i(compiled.pattern))
        phone = written_out(python, written)
        if read_back(phone, written) != python:
            sys.exit(f"export_shared.py: a written-out pattern does not read back as mt.py's: {python[:60]!r}")
        return check_written_out(compiled, phone, texts, ranges)

    rules = {
        "schema": 1,
        "generated_from": GENERATED_FROM,
        "flags": ("Every pattern of 'lists' is case-insensitive with Unicode case folding: Java on a JVM "
                  "CASE_INSENSITIVE|UNICODE_CASE|UNICODE_CHARACTER_CLASS; Android and NSRegularExpression (ICU) "
                  "case-insensitive only. 'caption' is case-sensitive (its music words carry (?i:...)). Python's \\w, "
                  "\\W, [\\W_] and \\b are written out, because ICU and Java count combining marks and joiners as word "
                  "characters: a word character is (?-i:[\\p{L}\\p{N}_\\uE000]), case-sensitive so that ICU adds no case "
                  "partners to the set; \\d and \\s are left as they are. Every pattern starts with ^ and must match the "
                  "whole sentence from its start. The text matched is the match key: NFKC, runs of white space made one "
                  "space, ends trimmed, then U+0130 and U+0131 replaced by 'i' (the patterns are exported with the same "
                  "replacement), and U+00DF and U+1E9E (which ICU folds to 'ss') replaced by U+E000 (no pattern holds "
                  "them)."),
        "lists": {name: [exported(p) for p in patterns] for name, patterns in lists.items()},
        "caption": exported(mt.MADE_UP_CAPTION),
        # _made_up_kind, mt.py:3800-3817
        "order": ["caption|always", "media (not when the run of non-word characters at its end, [\\W_]*$, holds a '?')",
                  "doubtful", "meeting", "short"],
        # _sentences, mt.py:3820-3830
        "sentence_split": literal(mt._sentences, r"[.!?…]+\s+|[。！？]+"),
        "initial_guard": literal(mt._sentences, r"(?:^|\s)\w$"),
        # _has_word and _cut_loops (1.16.0): a letter or digit is Python's \w without '_', after NFKC; a loop's words are
        # split as str.split splits and keyed by their letters and digits, case folded (str.casefold)
        "word_char": (literal(mt._word_key, r"[^\W_]"), literal(mt._has_word, r"[^\W_]"))[1],
        "loop_split": (literal(mt._cut_loops, "text.split()"), literal(mt._cut_loops, "_word_key(w)"),
                       literal(mt._looped, "text.split()"), literal(mt._looped, "_word_key(word)"),
                       literal(mt._word_key, ".casefold()"), "str.split")[5],
        "constants": {
            "overhang_s": mt.OVERHANG_S,                                         # mt.py:3797
            "no_duration_s": mt.NO_DURATION_S,                                   # _no_duration
            "loop_times": mt.LOOP_TIMES, "loop_keep": mt.LOOP_KEEP, "loop_words": mt.LOOP_WORDS,   # _cut_loops
            # _stretched, mt.py:3843-3852
            "stretched_min_s": number(mt._stretched, "seconds >= 5.0"),
            "stretched_factor": number(mt._stretched, "seconds >= 2.5 *"),
            "letters_per_s": number(mt._stretched, "letters / 12", int),
            "wide_per_s": number(mt._stretched, "wide / 5", int),
            "wide_chars": literal(mt._stretched, r"[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]"),
            # _failed, mt.py:3861-3867
            "failed_logprob": number(mt._failed, '["_lp"] < -1.0'),
            "failed_compression": number(mt._failed, "> 2.4"),
            # drop_repeated_outros and mark_repeated_outros, mt.py:3962 and 3973
            "repeat_times": default(mt.drop_repeated_outros, "times"),
            "low_conf": mt.LOW_CONF,                                             # mt.py:54
        },
    }
    if default(mt.mark_repeated_outros, "times") != rules["constants"]["repeat_times"]:
        sys.exit("export_shared.py: mark_repeated_outros and drop_repeated_outros count to different numbers")
    check_classes(written, ranges)
    rules["digest"] = hashlib.sha256(json.dumps([rules["lists"], rules["caption"], rules["constants"]], ensure_ascii=False,
                                                sort_keys=True).encode("utf-8")).hexdigest()
    return rules


# ---------- made_up_vectors.json ----------
# The parity corpus of the design (56 texts, every one checked through ICU 74 and OpenJDK 21 against Python's re).
CORPUS = [
    "Субтитры сделал DimaTorzok", "Субтитры создавал DimaTorzok.", "Редактор субтитров А.Синецкая Корректор А.Егорова",
    "Корректор А.Егорова", "Subtitles by the Amara.org community", "Untertitel im Auftrag des ZDF, 2020",
    "Sottotitoli creati dalla comunità Amara.org", "Napisy stworzone przez społeczność Amara.org", "ДИНАМИЧНАЯ МУЗЫКА",
    "Продолжение следует... Субтитры сделал DimaTorzok", "Thank you.", "Спасибо.", "Danke.", "Да.",
    "Субтитры к фильму мы сделаем сами.", "Продолжение следует за вступлением.", "Thank you for watching the demo, any questions?",
    "We use Amara.org for our subtitles at work.", "Редактор субтитров у нас Аня.", "Корректор нашёл три ошибки.",
    "Vielen Dank fürs Zuhören.", "Продолжение следует...", "Продолжение следует?", "Thanks for watching!", "Thanks for watching?",
    "Спасибо за внимание", "Спасибо за внимание и до новых встреч", "See you tomorrow.", "I'll see you in the next video.",
    "[Music]", "(Musik)", "♪♪", "♪ Sanfte Musik ♪", "♪ Happy birthday ♪", "♪ Happy birthday to you ♪", "*Klopfen*",
    "İzlediğiniz için teşekkür ederim", "IZLEDIĞINIZ İÇIN TEŞEKKÜR EDERIM", "ご視聴ありがとうございました", "谢谢观看",
    "시청해 주셔서 감사합니다", "شكرا على المشاهدة", "תודה שצפיתם", "Untertitelung. BR 2018", "Gut. Untertitelung. BR 2018",
    "Это был отличный доклад. Субтитры сделал DimaTorzok", "Хорошо, договорились. Продолжение следует...",
    "Vielen Dank fürs Zuschauen", "Bis zum nächsten Mal", "Subscribe to the channel", "Captions by Friday",
    "Sous-titres par Jean Dupont", "SWR 2021", "SWR 2021?", "ＴＨＡＮＫＳ ＦＯＲ ＷＡＴＣＨＩＮＧ", "Thanks  for\twatching",
]
HARVEST = ROOT / "tests" / "data" / "screen_cases.jsonl"     # 440 lines large-v3-turbo gave on noise and speech (test_mt.py)
TEST_MT = ROOT / "tests" / "test_mt.py"
# The test functions of test_mt.py whose texts are made-up line cases (their names); their parametrize lists are added.
SCREEN_TESTS = re.compile(r"made_up|outro|screen|credit|subtitle|caption|broadcaster|thank|goodbye|repl|mumbled|video|phrase")


def harvest_rows():
    with open(HARVEST, encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def test_mt_texts():
    """Every string in the parametrize lists (argument `text` or `outro`) of test_mt.py's made-up line tests, with the
    module-level lists they name resolved, in the order of the file."""
    tree = ast.parse(TEST_MT.read_text(encoding="utf-8"))
    names = {node.targets[0].id: node.value for node in tree.body
             if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)}

    def strings(node, depth=0):
        found = []
        for child in ast.walk(node):
            if isinstance(child, ast.Constant) and isinstance(child.value, str):
                found.append(child.value)
            elif isinstance(child, ast.Name) and child.id in names and depth < 3:
                found += strings(names[child.id], depth + 1)
        return found

    texts = []
    for node in tree.body:
        if not (isinstance(node, ast.FunctionDef) and SCREEN_TESTS.search(node.name)):
            continue
        for decorator in node.decorator_list:
            if not (isinstance(decorator, ast.Call) and getattr(decorator.func, "attr", "") == "parametrize"):
                continue
            first = decorator.args[0]
            arguments = [a.strip() for a in first.value.split(",")] if isinstance(first, ast.Constant) else []
            if "text" in arguments or "outro" in arguments:
                texts += strings(decorator.args[1])
    return texts


def corpus():
    """The texts of the vectors: the design's corpus, the harvested lines, test_mt.py's cases; each once, in that order."""
    seen, texts = set(), []
    for text in CORPUS + [row["text"] for row in harvest_rows()] + test_mt_texts():
        if text not in seen and text.strip():
            seen.add(text)
            texts.append(text)
    return texts


def said(text, t=0.0, end=None):
    return {"t": t, "end": t + 2.0 if end is None else end, "lang": "ru", "conf": 0.9, "text": text}


# The eight screening cases of every text: (end of the line, end of its chunk's audio, alone in its chunk), in a recording
# and in an imported file: plain; timed 27 s past its audio (overhang); with another line in the chunk; stretched over
# 29 s of near-silence inside its audio.
SCREEN_CASES = ((2.0, 2.0, True), (29.0, 2.0, True), (2.0, 2.0, False), (29.0, 30.0, True))


# _looped at its edges: one word 3 and 4 times, a phrase twice and 3 times, a phrase longer than loop_words, a loop cut
# before (loop_keep copies and "…") and one that is not, words without a letter or digit passed over, case and
# punctuation aside.
LOOP_EDGES = ["No, no, no, no", "да, да, да", "one two one two one two", "one two one two", "a b c a b c a b c",
              "a b c d a b c d a b c d", "a b c d e a b c d e a b c d e", "God God god …", "God god …", "a - a - a - a",
              "Thank you. Thank you. Thank you.", "", "… … … …", "ja ja ja …", "x … x x x", "Ok, OK, ok. OK!"]


def made_up_vectors():
    vectors = []
    for text in corpus():
        row = {"text": text, "kind": mt._made_up_kind(text), "sentences": mt._sentences(text), "screen": []}
        for context in ("recording", "media"):
            for end, audio_end, alone in SCREEN_CASES:
                others = [] if alone else [said("Und weiter.", 2.0)]
                got = mt.screen_made_up([said(text, 0.0, end), *others], audio_end, context)[0]   # mt.py:3920-3941
                row["screen"].append({"context": context, "end": end, "audio_end": audio_end, "alone": alone,
                                      "made_up": got.get("made_up"), "text": got["text"]})
        vectors.append(row)
    return vectors


# ---------- languages.json ----------
JOB_SETTINGS = ROOT / "app" / "Sources" / "Core" / "JobSettings.swift"


def app_language_names():
    """The Mac app's names for the spoken languages (JobSettings.swift, Languages.spokenAll), by Whisper code through
    mt.py's whisper_code (mt.py:1775-1788): the names a phone shows are the names the Mac shows."""
    source = JOB_SETTINGS.read_text(encoding="utf-8")
    block = re.search(r"static let spokenAll = menuOrder\(\[(.*?)\]\)", source, re.S)
    if not block:
        sys.exit("export_shared.py: Languages.spokenAll not found in JobSettings.swift")
    names = {}
    for name in re.findall(r'"([^"]+)"', block.group(1)):
        code = mt.whisper_code(name)
        if code is None or code in names:
            sys.exit(f"export_shared.py: the Mac app's language {name!r} is not one Whisper code of its own")
        names[code] = name
    return names


def languages():
    if set(mt.WHISPER_NAMES) != mt.WHISPER_LANGS or len(mt.WHISPER_LANGS) != 100:   # mt.py:1745-1771
        sys.exit("export_shared.py: WHISPER_NAMES and WHISPER_LANGS disagree")
    names = app_language_names()
    missing = [code for code in mt.WHISPER_NAMES if code not in names]
    if missing:
        sys.exit(f"export_shared.py: the Mac app has no name for {missing}")
    return {
        "schema": 1,
        "generated_from": GENERATED_FROM + "; names from app/Sources/Core/JobSettings.swift",
        "low_conf": mt.LOW_CONF,                     # mt.py:54
        "unlisted_conf": mt.UNLISTED_CONF,           # mt.py:55
        "languages": [{"code": code, "name": names[code]} for code in mt.WHISPER_NAMES],   # mt.py's order
    }


# ---------- core_vectors.json ----------
def constants():
    return {
        "rate": mt.RATE, "chunk_s": mt.CHUNK_S, "min_s": mt.MIN_S,                     # mt.py:22-24
        "granularity": {name: list(value) for name, value in mt.GRANULARITY.items()},  # mt.py:28-31: [min_s, pause_ms]
        "auto_granularity": list(mt.AUTO_GRANULARITY),                                 # mt.py:32
        "live_close_s": mt.LIVE_CLOSE_S,                                               # mt.py:33
        "split_conf": mt.SPLIT_CONF, "split_second": mt.SPLIT_SECOND,                  # mt.py:37-38
        "low_conf": mt.LOW_CONF, "unlisted_conf": mt.UNLISTED_CONF,                    # mt.py:54-55
        "unlisted_sure": mt.UNLISTED_SURE,                                             # mt.py:56
        # speech_spans, mt.py:2335-2341: Silero VAD options; min_silence is the granularity's pause
        "vad": {"max_speech_s": mt.CHUNK_S if literal(mt.speech_spans, "max_speech_duration_s=CHUNK_S") else None,
                "min_speech_ms": number(mt.speech_spans, "min_speech_duration_ms=250", int), "window_s": mt.VAD_WINDOW_S},
        "zwsp": mt.ZWSP,                                                               # mt.py:5614
        "transcript_line": mt.LINE.pattern, "note_line": mt.NOTE_LINE.pattern,         # mt.py:5615-5616
        "note_templates": note_templates(),
        "repeated_outro": mt.REPEATED,                                                 # mt.py:3959, the made_up value
        # mark_doubt: every sign with its weight, in mt.py's order (signs of one weight are written in this order)
        "doubt_signs": [[sign, weight] for sign, weight in mt.DOUBT_WEIGHTS.items()],
        "doubt_strength": mt.DOUBT_STRENGTH, "doubt_mark": mt.DOUBT_MARK,
        "fast_lps": mt.FAST_LPS, "quick_lps": mt.QUICK_LPS, "speed_min_s": mt.SPEED_MIN_S,
        "copy_s": mt.COPY_S, "repeat_s": mt.REPEAT_S, "repeat_times": mt.REPEAT_TIMES,
    }


def note_templates():
    """The notes mt.py writes for a chunk without a result, with {s} for whole seconds as round() gives them and {error}
    for the error's type and message: decode_chunk (mt.py:4076, 4086) and transcribe_lines (mt.py:2253, 2304-2305)."""
    literal(mt.decode_chunk, 'f"speech not recognised for {round(len(chunk) / RATE)} s"')
    literal(mt.transcribe_lines, 'f"chunk failed ({type(e).__name__}: {e})"')
    literal(mt.transcribe_lines, 'f"decoded {round(100 * (speech - unrecognised) / speech)} % of the speech found"')
    literal(mt.transcribe_lines, 'f" ({round(unrecognised)} s not recognised"')
    return {"not_recognised": "speech not recognised for {s} s", "chunk_failed": "chunk failed ({error})",
            "coverage": "decoded {percent} % of the speech found ({s} s not recognised)"}


def resolve_granularity_vectors():
    out = []                                                    # mt.py:45-52
    for granularity in (None, "auto", "adaptive", "coarse", "normal", "fine", "finest", "medium"):
        for spoken in ([], ["en"], ["en", "ru"], ["en", "ru", "de"]):
            row = {"granularity": granularity, "languages": spoken}
            try:
                row["result"] = mt.resolve_granularity(granularity, spoken)
            except ValueError:
                row["result"] = None
                row["error"] = True
            out.append(row)
    return out


PROBS = [
    [], [["en", 0.97], ["de", 0.02]], [["en", 0.6], ["ru", 0.3], ["de", 0.1]], [["fr", 0.75], ["en", 0.2], ["ru", 0.05]],
    [["fr", 0.7], ["en", 0.2]], [["fr", 0.69], ["en", 0.2], ["ru", 0.11]], [["fr", 0.699999], ["en", 0.3]],
    [["ja", 0.4], ["zh", 0.35], ["ko", 0.25]], [["de", 0.495], ["en", 0.405]], [["de", 0.125], ["en", 0.1]],
    [["ru", 0.285], ["uk", 0.28]], [["en", 0.005]], [["en", 0.995]], [["yue", 0.51], ["zh", 0.49]],
    [["en", 0.5], ["de", 0.5]], [["haw", 0.9], ["en", 0.1]],
]
ALLOWED = [[], ["en"], ["ru"], ["en", "ru"], ["ru", "en"], ["en", "de", "ru"], ["de", "en"], ["zh", "ko"], ["uk", "ru"]]


def choose_language_vectors():
    out = []                                                    # mt.py:1816-1829
    for probs in PROBS:
        for allowed in ALLOWED:
            lang, conf, guess = mt.choose_language([tuple(p) for p in probs], allowed)
            out.append({"probs": probs, "allowed": allowed, "lang": lang, "conf": conf, "guess": guess})
    return out


def best_allowed_vectors():
    out = []                                                    # mt.py:1807-1813; a tie goes to the first listed
    for probs in PROBS:
        for allowed in ALLOWED:
            if allowed:
                lang, conf = mt.best_allowed([tuple(p) for p in probs], allowed)
                out.append({"probs": probs, "allowed": allowed, "lang": lang, "conf": conf})
    return out


def runner_up_vectors():
    out = []                                                    # mt.py:1832-1836
    for probs in PROBS[:6]:
        for allowed in ALLOWED:
            for lang in ("en", "ru"):
                out.append({"probs": probs, "allowed": allowed, "lang": lang,
                            "result": mt.runner_up([tuple(p) for p in probs], allowed, lang)})
    return out


def looks_mixed_vectors():
    cases = [[], [["en", 1.0]], [["en", 0.99]], [["en", 0.989]], [["en", 0.99], ["de", 0.03]], [["en", 0.99], ["de", 0.031]],
             [["en", 0.995], ["de", 0.005]], [["en", 0.97], ["de", 0.02]], [["en", 0.9999], ["de", 0.0301]]]
    return [{"probs": p, "result": mt.looks_mixed([tuple(x) for x in p])} for p in cases]   # mt.py:3460-3467


class FakeEngine:
    """An engine for decode_unit: decode() returns one segment per language with the given mean log-probability (no
    segment for a language not given) and records the languages it was asked for."""
    def __init__(self, logprob):
        self.logprob, self.decoded = logprob, []

    def decode(self, state, lang):
        self.decoded.append(lang)
        return [{"logprob": self.logprob[lang], "text": lang}] if lang in self.logprob else []


def decode_unit_vectors():
    """decode_unit and retry_language (mt.py): the language decision as decoding makes it, with the forced language of a
    single spoken one (transcribe_lines: forced = the language when exactly one is listed) and the second decode of a
    decision in doubt, after which the likelier decode, by mean log-probability, is kept: an unsure line (conf below
    LOW_CONF and no guess: the runner-up) and an unlisted language that won under UNLISTED_SURE (the best listed one)."""
    cases = [
        ([["en", 0.97]], [], None, {"en": -0.2}),
        ([["en", 0.97]], ["ru"], "ru", {"ru": -0.5}),
        ([["en", 0.45], ["de", 0.4]], [], None, {"en": -0.6, "de": -0.4}),
        ([["en", 0.45], ["de", 0.4]], [], None, {"en": -0.4, "de": -0.6}),
        ([["en", 0.45], ["de", 0.4]], [], None, {"en": -0.5, "de": -0.5}),
        ([["en", 0.45]], [], None, {"en": -0.5}),
        ([["en", 0.45], ["de", 0.4]], [], None, {"en": -0.5}),
        ([["de", 0.42], ["en", 0.4], ["ru", 0.18]], ["en", "ru"], None, {"en": -0.7, "ru": -0.3}),
        ([["fr", 0.8], ["en", 0.1]], ["en", "ru"], None, {"fr": -0.3, "en": -0.2}),
        ([["fr", 0.5], ["en", 0.3], ["ru", 0.2]], ["en", "ru"], None, {"en": -0.9, "ru": -0.1}),
        ([["en", 0.3], ["ru", 0.25]], ["en", "ru"], None, {"en": -0.9, "ru": -0.1}),
        ([["en", 0.3], ["ru", 0.25]], ["en", "ru"], None, {"en": -0.1, "ru": -0.9}),
        ([["en", 0.3], ["ru", 0.25]], ["en"], "en", {"en": -0.9, "ru": -0.1}),
        ([], [], None, {"en": -0.3}),
        ([], ["de", "en"], None, {"de": -0.3}),
        ([["en", 0.5], ["de", 0.4]], [], None, {"en": -0.9, "de": -0.1}),
        ([["en", 0.495], ["de", 0.4]], [], None, {"en": -0.9, "de": -0.1}),
        # an unlisted language that won (UNLISTED_CONF or more) under UNLISTED_SURE: the best listed one is decoded too
        ([["fr", 0.8], ["en", 0.1]], ["en", "ru"], None, {"fr": -0.2, "en": -0.3}),
        ([["fr", 0.8], ["ru", 0.15]], ["en", "ru"], None, {"fr": -0.3, "ru": -0.3}),
        ([["fr", 0.7], ["en", 0.2]], ["en", "de"], None, {"fr": -0.5, "en": -0.4}),
        ([["fr", 0.944], ["de", 0.05]], ["en", "de"], None, {"fr": -0.5, "de": -0.4}),
        ([["fr", 0.949], ["de", 0.05]], ["en", "de"], None, {"fr": -0.5, "de": -0.4}),
        ([["fr", 0.95], ["en", 0.05]], ["en", "ru"], None, {"fr": -0.9, "en": -0.1}),
        ([["fr", 0.85], ["en", 0.1]], ["en", "de"], None, {"fr": -0.6}),
        ([["fr", 0.85], ["en", 0.1]], ["en", "de"], None, {"en": -0.8}),
    ]
    out = []
    for probs, allowed, forced, logprob in cases:
        engine = FakeEngine(logprob)
        _, lang, conf, guess = mt.decode_unit(engine, SimpleNamespace(probs=[tuple(p) for p in probs]), allowed, forced)
        out.append({"probs": probs, "allowed": allowed, "forced": forced, "logprob": logprob, "decoded": engine.decoded,
                    "lang": lang, "conf": conf, "guess": guess})
    return out


def group_spans_vectors():
    s = mt.RATE
    cases = [
        ([], 5, 30), ([(0, 2 * s)], 5, 30), ([(0, 2 * s), (3 * s, 4 * s)], 5, 30),
        ([(0, 4 * s), (5 * s, 6 * s), (7 * s, 8 * s)], 5, 30), ([(0, 5 * s), (6 * s, 7 * s)], 5, 30),
        ([(0, 5 * s - 1), (6 * s, 7 * s)], 5, 30), ([(0, 4 * s), (5 * s, 30 * s)], 5, 30), ([(0, 4 * s), (5 * s, 30 * s + 1)], 5, 30),
        ([(0, 1 * s), (int(1.3 * s), 2 * s), (int(2.2 * s), int(2.5 * s))], 1, 30),
        ([(0, 14 * s), (15 * s, 16 * s), (17 * s, 18 * s)], 15, 30), ([(10, 20), (30, 40)], 5, 30),
        ([(0, 9 * s), (10 * s, 19 * s), (20 * s, 29 * s)], 5, 30),
    ]
    out = []                                                    # mt.py:1287-1295
    for spans, min_s, max_s in cases:
        chunks = mt.group_spans([{"start": a, "end": b} for a, b in spans], rate=s, min_s=min_s, max_s=max_s)
        out.append({"spans": [list(x) for x in spans], "rate": s, "min_s": min_s, "max_s": max_s, "chunks": chunks})
    return out


def segment_lines_vectors():
    """segment_lines (mt.py:4006-4022): decoded segments to lines; times are rounded to 0.1 s as Python rounds."""
    cases = [
        ([{"start": 0.0, "end": 2.5, "text": " Hello."}], 0, "en", 0.98, False, None),
        ([{"start": 0.04, "end": 1.96, "text": "Ja."}, {"start": 2.0, "end": 4.0, "text": "  "}], 16000 * 61, "de", 0.41, True, None),
        ([{"start": 0.25, "end": 0.35, "text": "a"}, {"start": 0.15, "end": 0.45, "text": "b"}], 0, "ru", 0.5, False, None),
        ([{"start": 1.05, "end": 2.05, "text": "c"}], 8000, "en", 1.0, False, "Speaker 1"),
        ([{"start": 0.0, "end": 29.96, "text": "x", "logprob": -1.2, "temp": 0.4, "cr": 2.6}], 16000 * 3600, "en", 0.7, False, None),
    ]
    out = []
    for segs, a, lang, conf, guess, speaker in cases:
        lines = mt.segment_lines(copy.deepcopy(segs), a, lang, conf, guess, speaker)
        out.append({"segs": segs, "a": a, "lang": lang, "conf": conf, "guess": guess, "speaker": speaker,
                    "lines": [{k: v for k, v in line.items()} for line in lines]})
    return out


def hms_vectors():
    return [{"seconds": s, "text": mt.hms(s)} for s in (0, 0.99, 1, 59.999, 60, 3599, 3600, 3661.9, 35999, 36000, 359999, 360000)]


FMT_LINES = [
    ({"t": 4.12, "end": 8.9, "lang": "en", "conf": 0.98, "text": "Let's start with the budget."}, None),
    ({"t": 9.4, "end": 14.0, "lang": "de", "conf": 0.41, "text": "Danke, das passt."}, None),
    ({"t": 9.4, "lang": "de", "conf": 0.5, "text": "Genau 0.5."}, None),
    ({"t": 9.4, "lang": "de", "conf": 0.49, "text": "Knapp darunter."}, None),
    ({"t": 15.0, "lang": "fr", "conf": 0.91, "text": "Bonjour.", "guess": True}, None),
    ({"t": 3725.7, "lang": "ru", "conf": 0.88, "text": "Хорошо, я подготовил цифры."}, None),
    ({"t": 360000.0, "lang": "en", "conf": 1.0, "text": "A hundred hours in."}, None),
    ({"t": 2.0, "lang": "en", "conf": 0.9, "text": "<laughs> right"}, None),
    ({"t": 2.0, "lang": "en", "conf": 0.9, "text": "<laughs> right", "speaker": "Speaker 1"}, None),
    ({"t": 2.0, "lang": "en", "conf": 0.9, "text": "plain", "speaker": "Them 2"}, None),
    ({"t": 2.0, "lang": "zh", "conf": 0.3, "text": "谢谢大家。", "guess": True}, None),
    ({"t": 2.0, "lang": "en", "conf": 0.9, "text": "Hello."}, "Hallo."),
    ({"t": 2.0, "lang": "en", "conf": 0.9, "text": "Hello."}, "<Hallo>"),
    ({"t": None, "note": "Transcribed on the phone (iPhone17,2) with openai_whisper-base, WhisperKit 1.1.1"}, None),
    ({"t": 0, "note": "A header note at 0"}, None),
    ({"t": 1325.0, "note": "Paused here for 2 min 5 s (phone call)"}, None),
    ({"t": 5.5, "note": "speech not recognised for 6 s"}, None),
    ({"t": None, "lang": None, "conf": 1.0, "text": "A plain line of a loaded text"}, None),
    # a doubtful line (mark_doubt): "[doubtful: signs] " after the speaker, in every file; weaker signs write nothing
    ({"t": 7.0, "end": 9.0, "lang": "en", "conf": 0.9, "text": "Thank you for watching.", "doubt": ["copy", "repeated"],
      "doubtful": True}, None),
    ({"t": 7.0, "lang": "en", "conf": 0.9, "text": "Спасибо.", "doubt": ["no-speech"], "doubtful": True, "speaker": "Them"},
     None),
    ({"t": 7.0, "lang": "ru", "conf": 0.3, "text": "Спасибо.", "doubt": ["loop", "quick"], "doubtful": True}, "Thanks."),
    ({"t": 7.0, "lang": "en", "conf": 0.9, "text": "<laughs> ok", "doubt": ["no-speech"], "doubtful": True}, None),
    ({"t": 7.0, "lang": "en", "conf": 0.9, "text": "fine", "doubt": ["quick"]}, None),
    ({"t": 7.0, "lang": "en", "conf": 0.9, "text": "[doubtful: loop] is what I said"}, None),
    ({"t": 7.0, "lang": "en", "conf": 0.9, "text": "x", "doubtful": True}, None),
]


def fmt_vectors():
    return [{"line": line, "text": text, "out": mt.fmt(dict(line), text)} for line, text in FMT_LINES]   # mt.py:5619-5635


PARSE_TEXTS = [
    "[00:00:04] [en] Let's start with the budget.\n[00:00:09] [de?] Danke, das passt.\n",
    "# Transcribed on the phone\n# [00:20:00] Paused here for 2 min 5 s (phone call)\n[01:02:05] [ru] Хорошо.\n",
    "[00:00:02] [en] \u200b<laughs> right\n[00:00:03] [en?] <Speaker 1> <laughs> right\n[00:00:04] [en] <Them 2> plain\n",
    "  [00:00:05] [zh?] 谢谢大家。  \n\n\nplain text line\n[100:00:00] [en] A hundred hours in.\n",
    "[00:00:01] [yue] 唔該。\r\n[00:00:02] [haw?] Aloha.\r\n# [00:00:03] a note\r\n",
    "[0:00:01] [en] one digit hour\n[00:00:01] [en] [x] bracket text\n[00:00:01] [] no tag\n#not a note\n",
    "[00:00:07] [en] [doubtful: copy, repeated] Thank you for watching.\n[00:00:08] [en] <Them> [doubtful: no-speech] Да.\n"
    "[00:00:09] [en] [doubtful: no-speech] \u200b<laughs> ok\n[00:00:10] [en] \u200b[doubtful: loop] said\n"
    "[00:00:11] [en] [doubtful] x\n[00:00:12] [en] [doubtful: Loop] upper case\n[00:00:13] [en] [doubtful:loop] no space\n"
    "[00:00:14] [en] [Doubtful: loop] capital\n",
]


def parse_vectors():
    return [{"text": text, "lines": mt.parse_transcript(text)["lines"]} for text in PARSE_TEXTS]   # mt.py:5638-5660


def render_vectors():
    out = []                                                    # mt.py:5663-5665
    lines = [line for line, _ in FMT_LINES if line.get("t") is not None or "note" in line]
    out.append({"lines": lines, "texts": None, "out": mt.render({"lines": [dict(l) for l in lines]})})
    speech = [line for line, _ in FMT_LINES[:6]]
    texts = [None, "Thanks, that works.", None, "Just below.", "Hello.", "Fine, I prepared the figures."]
    out.append({"lines": speech, "texts": texts, "out": mt.render({"lines": [dict(l) for l in speech]}, texts)})
    return out


ROUND_TRIP = [
    "# Transcribed on the phone (iPhone17,2) with openai_whisper-large-v3-v20240930_626MB, WhisperKit 1.1.1\n"
    "# [00:00:00] Microphone source: UNPROCESSED\n"
    "[00:00:04] [en] Let's start with the budget.\n"
    "[00:00:09] [de?] Danke, das passt.\n"
    "[00:00:12] [en] \u200b<laughs> that is fine\n"
    "[00:00:15] [zh] 谢谢大家。\n"
    "# [00:20:00] Paused here for 2 min 5 s (phone call)\n"
    "[01:02:05] [ru] Хорошо, я подготовил цифры.\n"
    "# 3 lines that Whisper makes up on noise (subtitle credits, outros said again and again) were left out\n",
    "[00:00:01] [en] <Speaker 1> Hello.\n[00:00:02] [ru?] <Speaker 2> Привет.\n",
    "[00:00:07] [en] [doubtful: copy, repeated] Thank you for watching.\n[00:00:08] [en] <Them> [doubtful: loop, quick] Да.\n"
    "[00:00:09] [en] [doubtful: no-speech] \u200b<laughs> ok\n[00:00:10] [en] \u200b[doubtful: loop] said\n"
    "# 2 lines marked doubtful: Whisper may have made them up (the mark names the signs); kept, check them against the audio\n",
]


def round_trip_vectors():
    out = []
    for text in ROUND_TRIP:
        again = mt.render(mt.parse_transcript(text))
        if again != text:
            sys.exit("export_shared.py: a round-trip text does not come back from parse_transcript + render")
        out.append({"text": text})
    return out


DOUBT_TRACKS = [
    # copies, repeats and loops: (t, end, text) on one track, in time order
    [(1.0, 3.0, "Thank you for watching."), (4.0, 6.0, "Thank you for watching."), (7.0, 9.0, "Thank you for watching.")],
    [(1.0, 2.0, "Да, да."), (2.5, 3.5, "Да, да."), (20.0, 21.0, "Да, да.")],
    [(0.0, 2.0, "We meet on Monday then."), (11.0, 13.0, "We meet on Monday then.")],
    [(0.0, 2.0, "We meet on Monday then."), (10.0, 12.0, "we meet, on MONDAY then!")],
    [(0.0, 2.0, "ok ok ok"), (300.0, 302.0, "ok ok ok"), (599.0, 601.0, "ok ok ok"), (1300.0, 1302.0, "ok ok ok")],
    [(0.0, 2.0, "Nu uitați să vă abonați"), (300.0, 302.0, "Nu uitați să vă abonați"), (601.0, 603.0, "Nu uitați să vă abonați")],
    [(0.0, 2.0, "Nu uitați să vă abonați"), (300.0, 302.0, "Nu uitați să vă abonați"), (600.0, 602.0, "Nu uitați să vă abonați")],
    [(0.0, 2.0, "Hello there."), (1.0, 2.0, "Hello there."), (1.5, 2.5, "Hello there.")],
    [(0.0, 3.0, "No, no, no, no"), (5.0, 8.0, "да, да, да"), (10.0, 13.0, "one two one two one two"),
     (15.0, 18.0, "God God god …"), (20.0, 23.0, "a - a - a - a")],
    # speed: letters a second over speed_min_s, Han, kana and Hangul at 2.5
    [(0.0, 1.0, "abcdefghijklmnopqrstuvwxyzabcd"), (2.0, 3.0, "abcdefghijklmnopqrstuvwxyzabcde"),
     (4.0, 5.0, "abcdefghijklmnopqrst"), (6.0, 7.0, "abcdefghijklmnopqrstu"), (8.0, 8.2, "abcdefghijklmnopqrstuvwxyz"),
     (9.0, None, "abcdefghijklmnopqrstuvwxyz"), (10.0, 10.3, "abcdefg"), (11.0, 12.0, "谢谢大家谢谢大家谢谢"),
     (13.0, 14.0, "谢谢大家谢谢大家谢谢大家谢"), (15.0, 16.0, "1234567890123456789012345678901234"),
     (17.0, 18.0, "ありがとうございましたありがと")],
    [(0.0, 0.3, "abcdefghij")],                         # exactly speed_min_s (0.3 - 0.0 is 0.3; 10.3 - 10.0 is not)
    # weights add up: a copy that is also fast (4), quick and a loop (3), quick alone (1)
    [(0.0, 1.0, "Thank you, thank you all for coming."), (1.0, 2.0, "Thank you, thank you all for coming."),
     (5.0, 6.0, "no no no no no no no no no no no no"), (8.0, 9.0, "a really quick little line")],
]


def doubt_vectors():
    """mark_doubt on one phone track (no speech detector, no islands, no audio end): every line's doubt and doubtful."""
    out = []
    for track in DOUBT_TRACKS:
        lines = [{"t": t, **({"end": end} if end is not None else {}), "lang": "en", "conf": 0.9, "text": text}
                 for t, end, text in track]
        mt.mark_doubt(lines)
        out.append({"lines": [{"t": t, "end": end, "text": text} for t, end, text in track],
                    "out": [{"doubt": l.get("doubt", []), "doubtful": bool(l.get("doubtful"))} for l in lines]})
    return out


def doubt_note_vectors():
    return [{"count": n, "track": None if pos is None else pos[0], "note": mt.doubt_note(n, pos)}
            for n, pos in [(1, None), (2, None), (40, None), (1, (2, "system"))]]


def pause_note_vectors():
    cases = [(0, 1), (65, 2.5), (65, 3.5), (1200, 59.4), (1200, 59.5), (1200, 60.5), (1200, 125), (3725.9, 119.5), (36000, 3600)]
    return [{"recorded_s": r, "paused_s": p, "note": mt.pause_note(r, p)} for r, p in cases]   # mt.py:974-978


def made_up_note_vectors():
    cases = [(1, None), (2, None), (21, None), (1, (1, "mic")), (5, (2, "system"))]      # mt.py:4001-4003
    return [{"count": n, "track": None if pos is None else pos[0], "note": mt.made_up_note(n, pos)} for n, pos in cases]


def header_notes_vectors():
    cases = [["Transcribed on the phone"], ["[00:20:00] Paused here for 2 min 5 s"], ["", "  ", "[1:02:03]  late"],
             ["[00:00:05]no space"]]
    return [{"notes": n, "lines": mt.header_notes(n)} for n in cases]          # mt.py:4090-4102


def translation_name_vectors(language_names):
    out = []                                                    # mt.py:5708-5711
    for stem in ("recording", "weekly", "Встреча-2"):
        for lang in ("German", "Haitian Creole", "Brazilian Portuguese", "pt-BR", "Chinese (Traditional)", "русский",
                     "日本語", "a/b", "", "  ", "__x__"):
            out.append({"stem": stem, "language": lang, "name": mt.translation_file_name(stem, lang)})
    for lang in language_names:
        out.append({"stem": "recording", "language": lang, "name": mt.translation_file_name("recording", lang)})
    return out


def hour_stamp_vectors():
    folders = ["20261122-140512-weekly", "20261129-235959", "20260101-000000-recording-2", "20261231-230000-a-b-c",
               "20261129-140500-Встреча"]
    return [{"folder": f, "hour": mt.hour_stamp(Path(f))} for f in folders]   # mt.py:5903-5914


def data_folder_vectors():
    cases = [("weekly", 1), ("weekly", 2), ("weekly", 3), ("", 1), ("", 2), (None, 2), ("Встреча", 1)]
    return [{"stamp": "20261129-140500", "name": name, "n": n, "folder": mt._data_path(None, name, "20261129-140500", n).name}
            for name, n in cases]                                # mt.py:5813-5830


def claim_stem_vectors():
    cases = [
        ("recording", []), ("recording", ["recording.transcript.txt"]),
        ("recording", ["recording.transcript.txt", "recording-2.wav"]), ("recording", ["recording-2.transcript.txt"]),
        ("recording", ["recordings.transcript.txt"]), ("weekly", ["weekly.wav", "weekly-2.English.txt", "weekly-3.wav"]),
        ("a[1]", ["a[1].transcript.txt"]), ("a[1]", ["a1.transcript.txt"]), ("recording-2", ["recording-2.wav"]),
    ]
    out = []                                                    # mt.py:5946-5970 (no owner: another meeting's files)
    for stem, existing in cases:
        with tempfile.TemporaryDirectory() as folder:
            for name in existing:
                (Path(folder) / name).write_text("x", encoding="utf-8")
            with contextlib.redirect_stderr(io.StringIO()):
                got = mt.claim_stem(Path(folder), stem, {}, None)
        out.append({"stem": stem, "existing": existing, "result": got})
    return out


def check_name_vectors():
    """check_name (mt.py:425-435) as it is outside Windows: its Windows-only rules (windows_name_problem, used only when
    sys.platform is win32) are switched off here, so the export is the same on every platform."""
    out, windows_rule = [], mt.windows_name_problem
    mt.windows_name_problem = lambda name: None
    try:
        for name in ("weekly", "Встреча 2", "a/b", "a\\b", "a:b", "a\x00b", "", "  ", "x" * 80, "a<b>?*|\""):
            try:
                with contextlib.redirect_stderr(io.StringIO()):
                    mt.check_name(name)
                ok = True
            except SystemExit:
                ok = False
            out.append({"name": name, "ok": ok})
    finally:
        mt.windows_name_problem = windows_rule
    return out


# ---------- core_vectors.json: the made-up line screen beyond single texts ----------
def trim_vectors(texts):
    out = []                                                    # _trim_credits, mt.py:3899-3917
    for text in texts:
        if len(mt._sentences(text)) < 2:
            continue
        out.append({"text": text, "sentence_kinds": mt._sentence_kinds(text),
                    "trimmed": {f"{'over' if over else 'plain'}_{'recording' if rec else 'media'}": mt._trim_credits(text, over, rec)
                                for over in (False, True) for rec in (False, True)}})
    return out


def outro_key_vectors(texts):
    return [{"text": t, "key": mt.outro_key({"text": t}), "is_outro": mt.is_outro({"text": t})}   # mt.py:3948-3956
            for t in texts]


def repeated_outro_vectors():
    """drop_repeated_outros (mt.py:3962-3970) on one track, and mark_repeated_outros (mt.py:3973-3998) chunk by chunk."""
    tracks = [
        (["Продолжение следует...", "Продолжение следует...", "Продолжение следует..."], []),
        (["Продолжение следует...", "Да.", "Продолжение следует..."], []),
        (["Продолжение следует...", "Продолжение следует!"], ["продолжение   следует"]),
        (["Thank you.", "Thank you.", "Thank you."], []),
        (["Thanks for watching!", "THANKS FOR WATCHING", "thanks, for watching..."], []),
        (["Bis zum nächsten Mal", "Bis zum nächsten Mal", "Bis zum nächsten Mal"], []),
        (["Субтитры сделал DimaTorzok", "Thanks for watching!"], ["Thanks for watching!", "Thanks for watching!"]),
    ]
    drop = []
    for texts, left_out in tracks:
        lines = [said(t, float(i)) for i, t in enumerate(texts)]
        kept, count = mt.drop_repeated_outros(lines, left_out=[said(t) for t in left_out])
        drop.append({"texts": texts, "left_out": left_out, "kept": [l["text"] for l in kept], "dropped": count})
    chunked = [
        [["Продолжение следует..."], ["Да.", "Продолжение следует..."], ["Продолжение следует..."], ["Продолжение следует..."]],
        [["Thanks for watching!", "Thanks for watching!", "Thanks for watching!"]],
        [["Thank you."], ["Thank you."], ["Thank you."]],
        [["Продолжение следует..."], ["Продолжение следует..."], ["Хорошо."], ["Продолжение следует..."]],
    ]
    mark = []
    for chunks in chunked:
        track, everything, steps = SimpleNamespace(), [], []
        for i, texts in enumerate(chunks):
            lines = [said(t, float(10 * i + k)) for k, t in enumerate(texts)]
            withdrawn = mt.mark_repeated_outros(track, lines)
            everything += lines
            steps.append({"withdrawn": withdrawn, "made_up": [l.get("made_up") for l in everything]})
        mark.append({"chunks": chunks, "steps": steps})
    return {"drop": drop, "mark": mark}


def replay_vectors():
    """The harvested lines of test_mt.py (tests/data/screen_cases.jsonl) screened as decode_chunk screens a chunk
    (mt.py:4054-4089: screen_made_up with the chunk's audio end, and the decode's log-probability, temperature and
    compression ratio), live runs with mark_repeated_outros as the live worker does (mt.py:2479), then finished as
    transcribe_lines finishes a track (mt.py:2261-2302: screened again, made-up lines out, repeated outros out, one note)."""
    runs = {}
    for row in harvest_rows():
        runs.setdefault(row["run"], {}).setdefault(row["piece"], []).append(row)
    out = []
    for context in ("recording", "media"):
        for run, pieces in runs.items():
            live = next(iter(pieces.values()))[0]["mode"] == "live"
            track, done, vector_pieces = SimpleNamespace(), [], []
            for rows in pieces.values():
                lines = [{"t": r["t"], "end": r["end"], "lang": "x", "conf": 1.0, "text": r["text"], "_lp": r["lp"],
                          "_temp": r["temp"], "_cr": r["cr"]} for r in rows]
                screened = mt.screen_made_up(lines, rows[0]["audio_end"], context)
                withdrawn = mt.mark_repeated_outros(track, screened) if live else False
                done.append(screened)
                vector_pieces.append({
                    "audio_end": rows[0]["audio_end"],
                    "lines": [{"t": r["t"], "end": r["end"], "text": r["text"], "lp": r["lp"], "temp": r["temp"], "cr": r["cr"]}
                              for r in rows],
                    "out": [{"text": l["text"], "made_up": l.get("made_up")} for l in screened],
                    "withdrawn": withdrawn})
            kept, hidden, made = [], [], 0
            for chunk in done:                         # mt.py:2261-2264, one call per chunk as there
                again = mt.screen_made_up([dict(line) for line in chunk], context=context)
                hidden += [l for l in again if l.get("made_up")]
                kept += mt.without_made_up(again)
                made += sum(1 for l in again if l.get("made_up"))
            kept, more = mt.drop_repeated_outros(kept, left_out=hidden)
            made += more
            out.append({"run": run, "context": context, "live": live, "pieces": vector_pieces,
                        "final": {"kept": [l["text"] for l in kept], "made_up": made,
                                  "note": mt.made_up_note(made) if made else None}})
    return out


def duration_vectors():
    cases = [(12.3, 12.3), (12.3, 12.32), (12.3, 12.35), (12.3, 12.4), (12.3, 12.2), (12.3, None), (0.0, 0.0), (0.0, 0.04),
             (5.0, 0.0), (29.94, 29.98)]
    return [{"t": t, "end": end, "made_up": mt.made_up({"t": t, "end": end, "lang": "ru", "conf": 0.9, "text": "Да."}, alone=False)}
            for t, end in cases]


ABOUT = {
    "constants": "mt.py's constants of chunking and language choice; granularity: name -> [min_s, pause_ms]; vad: the Silero options (min_silence is the granularity's pause); note_templates: {s} whole seconds, {percent}, {error} '<type>: <message>'",
    "resolve_granularity": "granularity null means auto; result null with error true: an unknown name",
    "looks_mixed": "adaptive chunking: whether a chunk is cut again at the finest settings; probs best first",
    "choose_language": "probs: Whisper's [code, probability] for the chunk, best first; allowed: the languages spoken, [] for any",
    "best_allowed": "as choose_language; a tie goes to the language listed first",
    "runner_up": "the likeliest allowed language other than lang, or null",
    "decode_unit": "the decision as decoding makes it: forced is the one language listed (else null; conf 1.0, no detection); logprob: the mean log-probability a decode in that language gives (a language not given decodes to nothing); decoded: the languages decoded, in order; with conf below low_conf and no guess the runner-up (allowed has several) or Whisper's second language (allowed empty) is decoded too and the likelier kept; an unlisted language that won (a guess, allowed has several) with conf below constants.unlisted_sure: the best allowed language is decoded too and the likelier kept; conf and guess stay those of the first decision",
    "group_spans": "VAD speech spans [start, end] in samples to chunks [a, b] in samples",
    "segment_lines": "decoded segments (seconds from the chunk start a, in samples) to transcript lines; logprob, temp and cr travel as _lp, _temp, _cr for the made-up screen, which removes them",
    "hms": "the time of a line or note: whole seconds, cut, hours with two or more digits",
    "fmt": "one line of a transcript file; text, when not null, is the translated text written in place of the line's own; a doubtful line gets '[doubtful: signs] ' after the speaker, and a text starting with '[doubtful' the zero-width space",
    "parse_transcript": "a transcript text to lines; [xx?] reads back as conf 0.0, [xx] as 1.0; '[doubtful: signs] ' after the speaker reads back as doubtful true and doubt (the signs; none for '[doubtful] ')",
    "render": "the lines (and translated texts) to a file's text: LF after every line",
    "round_trip": "texts that parse_transcript then render give back byte for byte",
    "pause_note": "the note text of a pause, with its time; the phone adds ' (phone call)' or ' (another app took the microphone)'",
    "made_up_note": "the note counting the made-up lines left out (the phones have one track: track null)",
    "doubt": "mark_doubt of one track's lines (t, end, text; end null: not known) in time order, as a phone has them: each line's signs strongest first (constants.doubt_signs: weight, then that order) and doubtful (they weigh constants.doubt_strength or more); the phones compute the text signs only: loop, fast, quick, copy, copy-short, repeated, repeated-short",
    "doubt_note": "the note counting the lines marked doubtful (the phones have one track: track null)",
    "made_up.looped": "_looped of every text of the corpus: one word 4 times or a 2 to loop_words word phrase 3 times back to back (words compared as cut_loops compares them, a word without a letter or digit passed over), or loop_keep copies of one word before a cut loop's '…'",
    "made_up.letters": "_letters of every text of the corpus: str.isalpha characters, Han, kana and Hangul (U+3040-30FF, U+3400-9FFF, U+AC00-D7AF) counted 2.5",
    "header_notes": "notes given at the start: '[hh:mm:ss] text' is placed at that time, anything else at t 0",
    "translation_file_name": "<stem>.<Language>.txt for a stem and a language name",
    "hour_stamp": "the export subfolder of a meeting, from its data folder's name",
    "data_folder": "a meeting's data folder name from the start time stamp, its name (null or empty: none) and its number n in that second",
    "claim_stem": "the stem a meeting's files get in an export folder that already holds the files in existing (another meeting's)",
    "check_name": "whether mt.py accepts a name, outside Windows (the phones allow only letters, digits, space, - and _, at most 64)",
    "made_up.match_key": "the text a phone matches the made-up patterns against (see made_up.json flags)",
    "made_up.trim": "_trim_credits of a line of two or more sentences: over = timed past its chunk's audio, recording = the recording context",
    "made_up.outro_key": "what makes two outros the same when they are counted (casefold, NFKC, \\W+ as one space), and whether a text is an outro",
    "made_up.repeated": "drop: a track's lines with left_out (already hidden made-up lines that count too) to the lines kept; mark: chunk by chunk, after each the made_up value of every line so far and whether a line shown in an earlier chunk was withdrawn",
    "made_up.cut_loops": "_cut_loops of every text of the corpus: a run of the same 1 to loop_words words loop_times times or more in a row cut to loop_keep copies and the word '…' (words joined by one space then); cut is the text itself when nothing was cut",
    "made_up.duration": "made_up of 'Да.' (not alone, context media, no audio end) with these t and end: a line without duration (end given, not 0, end - t <= no_duration_s) is made up",
    "made_up.replay": "real lines Whisper gave (tests/data/screen_cases.jsonl): each piece is one chunk, screened with its audio_end, lp/temp/cr as _lp/_temp/_cr; out is the piece right after it (a live run marks repeated outros after each piece); final is the track finished: every chunk screened again without audio_end, made-up lines out, repeated outros out, one note",
}


def core_vectors(language_names):
    texts = corpus()
    return {
        "schema": 1,
        "generated_from": GENERATED_FROM,
        "about": ABOUT,
        "constants": constants(),
        "resolve_granularity": resolve_granularity_vectors(),
        "looks_mixed": looks_mixed_vectors(),
        "choose_language": choose_language_vectors(),
        "best_allowed": best_allowed_vectors(),
        "runner_up": runner_up_vectors(),
        "decode_unit": decode_unit_vectors(),
        "group_spans": group_spans_vectors(),
        "segment_lines": segment_lines_vectors(),
        "hms": hms_vectors(),
        "fmt": fmt_vectors(),
        "parse_transcript": parse_vectors(),
        "render": render_vectors(),
        "round_trip": round_trip_vectors(),
        "pause_note": pause_note_vectors(),
        "made_up_note": made_up_note_vectors(),
        "doubt": doubt_vectors(),
        "doubt_note": doubt_note_vectors(),
        "header_notes": header_notes_vectors(),
        "translation_file_name": translation_name_vectors(language_names),
        "hour_stamp": hour_stamp_vectors(),
        "data_folder": data_folder_vectors(),
        "claim_stem": claim_stem_vectors(),
        "check_name": check_name_vectors(),
        "made_up": {
            "match_key": [{"text": t, "key": match_key(t)} for t in texts],
            "trim": trim_vectors(texts),
            "outro_key": outro_key_vectors(texts),
            "repeated": repeated_outro_vectors(),
            "replay": replay_vectors(),
            "cut_loops": [{"text": t, "cut": mt._cut_loops(t)} for t in texts],
            "looped": [{"text": t, "looped": mt._looped(t)} for t in texts + LOOP_EDGES],
            "letters": [{"text": t, "letters": mt._letters(t)} for t in texts],
            "duration": duration_vectors(),
        },
    }


# ---------- writing ----------
INVISIBLE = re.compile("[\u00a0\u00ad\u061c\u180e\u2000-\u200f\u2028-\u202f\u205f-\u2064\u2066-\u206f\u3000\ue000-\uf8ff\ufeff]")


def compact(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def expanded(value):
    """Whether a list is written one item per line: when it holds objects or lists, or a long string."""
    return isinstance(value, list) and len(value) > 1 and any(
        isinstance(v, (dict, list)) or (isinstance(v, str) and len(v) >= 24) for v in value)


def dumps(value, indent=0):
    """JSON text: objects with sorted keys, one key a line; a list of records one record a line (compact); the rest
    compact. Invisible characters (U+200B and the like, and private-use ones such as SHARP_S) are written as \\u escapes,
    so a reader sees them."""
    pad, inner = " " * indent, " " * (indent + 1)
    if isinstance(value, dict) and value:
        body = ",\n".join(f"{inner}{json.dumps(k, ensure_ascii=False)}: {dumps(value[k], indent + 1)}" for k in sorted(value))
        text = "{\n" + body + "\n" + pad + "}"
    elif expanded(value):
        text = "[\n" + ",\n".join(inner + compact(v) for v in value) + "\n" + pad + "]"
    else:
        text = compact(value)
    return INVISIBLE.sub(lambda m: "\\u%04x" % ord(m.group()), text) if indent == 0 else text


def export():
    """{file name: its text}."""
    langs = languages()
    files = {
        "made_up.json": made_up_rules(),
        "made_up_vectors.json": made_up_vectors(),
        "languages.json": langs,
        "core_vectors.json": core_vectors([entry["name"] for entry in langs["languages"]]),
    }
    assert tuple(files) == GENERATED
    return {name: dumps(value) + "\n" for name, value in files.items()}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--out", default=str(ROOT / "shared"), help="the folder to write into (default: %(default)s)")
    args = parser.parse_args(argv)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name, text in export().items():
        (out / name).write_bytes(text.encode("utf-8"))
        print(out / name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
