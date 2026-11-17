"""The phone apps' shared files (shared/): the generated ones are what tools/export_shared.py makes from mt.py now, their
shapes are what the apps read, a sample of their answers is checked against mt.py again, the hand-written speed-check
vectors give what the rules of speed_contract.json give, and the speed-check clip is 30 s of 16 kHz mono 16-bit PCM."""
import array
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import unicodedata
import wave
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent          # meeting-transcriber/
SHARED = ROOT / "shared"
EXPORTER = ROOT / "tools" / "export_shared.py"
GENERATED = ("made_up.json", "made_up_vectors.json", "languages.json", "core_vectors.json")
sys.path.insert(0, str(ROOT))
import mt  # noqa: E402

ZWSP = chr(0x200B)


def load(name):
    return json.loads((SHARED / name).read_text(encoding="utf-8"))


# ---------- the generated files are a fresh export ----------
def test_the_committed_files_equal_a_fresh_export(tmp_path):
    """The CI job shared-files does the same with git diff; this also runs on every platform the tests run on. -I as there:
    the exporter must not need this folder on sys.path, nor any setting of the environment."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MT_", "PYTHON"))}
    done = subprocess.run([sys.executable, "-I", str(EXPORTER), "--out", str(tmp_path)], capture_output=True, text=True,
                          env=env, timeout=300)
    assert done.returncode == 0, done.stderr
    assert sorted(p.name for p in tmp_path.iterdir()) == sorted(GENERATED), "the exporter writes these four files only"
    for name in GENERATED:
        fresh, committed = (tmp_path / name).read_bytes(), (SHARED / name).read_bytes()
        assert fresh == committed, f"shared/{name} is not what mt.py gives now: run python3 -I tools/export_shared.py"


def test_the_exporter_writes_the_same_bytes_twice(tmp_path):
    for out in ("a", "b"):
        subprocess.run([sys.executable, "-I", str(EXPORTER), "--out", str(tmp_path / out)], check=True, capture_output=True,
                       timeout=300)
    for name in GENERATED:
        assert (tmp_path / "a" / name).read_bytes() == (tmp_path / "b" / name).read_bytes(), name


@pytest.mark.parametrize("name", GENERATED + ("speed_contract.json", "speed_vectors.json"))
def test_every_json_file_is_utf8_with_lf_and_one_final_newline(name):
    data = (SHARED / name).read_bytes()
    assert not data.startswith(b"\xef\xbb\xbf") and b"\r" not in data and data.endswith(b"\n") and not data.endswith(b"\n\n")
    json.loads(data.decode("utf-8"))


def test_line_ends_stay_lf_in_every_checkout():
    rules = (SHARED / ".gitattributes").read_text(encoding="utf-8")
    for pattern in ("*.json text eol=lf", "*.md text eol=lf", "*.txt text eol=lf", "*.sh text eol=lf", "*.wav binary"):
        assert pattern in rules


# ---------- made_up.json ----------
# The phones' forms of Python's word classes (made_up.json 'flags'): case-sensitive sets of letters, numbers, '_' and
# U+E000, the match key's ß.
SHARP_S = chr(0xE000)
WORD = r"(?-i:[\p{L}\p{N}_\uE000])"
NON_WORD = r"(?-i:[^\p{L}\p{N}_\uE000])"
NON_WORD_OR_UNDERSCORE = r"(?-i:[^\p{L}\p{N}\uE000])"
BOUNDARY = f"(?:(?<={WORD})(?!{WORD})|(?<!{WORD})(?={WORD}))"


def read_back(pattern):
    """An exported pattern with the written-out classes read back as Python's \\b, [\\W_], \\W, \\w and [\\w...]."""
    for phone, python in ((BOUNDARY, r"\b"), (NON_WORD_OR_UNDERSCORE, r"[\W_]"), (NON_WORD, r"\W"), (WORD, r"\w")):
        pattern = pattern.replace(phone, python)
    return re.sub(r"\(\?-i:\[\\p\{L\}\\p\{N\}_\\uE000([^\]]*)\]\)", lambda m: "[\\w" + m.group(1) + "]", pattern)


def letters_and_numbers():
    """\\p{L}\\p{N} as Python's re reads a class body: the code points of the categories L* and N*, as ranges."""
    ranges, first, last = [], None, None
    for c in range(sys.maxunicode + 1):
        if unicodedata.category(chr(c))[0] in "LN":
            if last is not None and c == last + 1:
                last = c
                continue
            if first is not None:
                ranges.append((first, last))
            first = last = c
    ranges.append((first, last))
    escape = lambda c: "\\u%04x" % c if c < 0x10000 else "\\U%08x" % c
    return "".join(escape(a) if a == b else escape(a) + "-" + escape(b) for a, b in ranges)


def compile_as_a_phone(pattern, flags, ranges):
    return re.compile(pattern.replace(r"\p{L}\p{N}", ranges), flags)


def match_key(text):
    """made_up.json's match key: NFKC, white space collapsed, ends trimmed, the Turkish i as i, ß and ẞ as U+E000."""
    key = re.sub(r"\s+", " ", unicodedata.normalize("NFKC", text)).strip().replace(chr(0x130), "i").replace(chr(0x131), "i")
    return key.replace("ß", SHARP_S).replace("ẞ", SHARP_S)


def kind_by_the_rules(rules, compiled, text):
    """made_up.json's 'order', as a phone applies it, in Python: the match key, the caption and 'always', 'media' unless
    the sentence asks, then 'doubtful', 'meeting', 'short'."""
    key = match_key(text)
    if not key:
        return None
    if compiled["caption"].search(key) or any(p.search(key) for p in compiled["always"]):
        return "always"
    asked = "?" in re.search(r"[\W_]*$", key).group()
    for kind in ("media", "doubtful", "meeting", "short"):
        if kind == "media" and asked:
            continue
        if any(p.search(key) for p in compiled[kind]):
            return kind
    return None


def test_made_up_json_has_the_schema_the_apps_read():
    rules = load("made_up.json")
    assert set(rules) == {"schema", "generated_from", "flags", "lists", "caption", "order", "sentence_split", "initial_guard",
                          "word_char", "loop_split", "constants", "digest"}
    assert rules["word_char"] == r"[^\W_]" and rules["loop_split"] == "str.split"
    assert rules["schema"] == 1 and "do not edit by hand" in rules["generated_from"]
    assert set(rules["lists"]) == {"always", "media", "doubtful", "meeting", "short"}
    assert all(rules["lists"][k] and all(isinstance(p, str) and p.startswith("^") for p in rules["lists"][k]) for k in rules["lists"])
    assert set(rules["constants"]) == {"overhang_s", "stretched_min_s", "stretched_factor", "letters_per_s", "wide_per_s",
                                       "wide_chars", "failed_logprob", "failed_compression", "repeat_times", "low_conf",
                                       "no_duration_s", "loop_times", "loop_keep", "loop_words"}
    assert (rules["constants"]["no_duration_s"], rules["constants"]["loop_times"], rules["constants"]["loop_keep"],
            rules["constants"]["loop_words"]) == (mt.NO_DURATION_S, mt.LOOP_TIMES, mt.LOOP_KEEP, mt.LOOP_WORDS)
    assert re.fullmatch(r"[0-9a-f]{64}", rules["digest"])


def test_made_up_json_is_mt_pys_filter_with_the_turkish_i_mapped_and_the_word_classes_written_out():
    rules = load("made_up.json")
    lists = {"always": mt.MADE_UP_ALWAYS, "media": mt.MADE_UP_MEDIA, "doubtful": mt.MADE_UP_DOUBTFUL,
             "meeting": mt.MADE_UP_MEETING, "short": mt.MADE_UP_SHORT}
    mapped = lambda p: p.replace(chr(0x130), "i").replace(chr(0x131), "i")
    for name, patterns in lists.items():
        assert [read_back(p) for p in rules["lists"][name]] == [mapped(p.pattern) for p in patterns], name
    assert read_back(rules["caption"]) == mapped(mt.MADE_UP_CAPTION.pattern)
    everything = json.dumps([rules["lists"], rules["caption"]], ensure_ascii=False)
    assert chr(0x130) not in everything and chr(0x131) not in everything
    assert not any(c in everything for c in ("ß", "ẞ", SHARP_S)), "the match key replaces them"
    patterns = [p for v in rules["lists"].values() for p in v] + [rules["caption"]]
    left = {e for p in patterns for e in re.findall(r"\\.", p)} & {r"\w", r"\W", r"\b", r"\B"}
    assert left == set(), "no Python \\w, \\W or \\b is left for ICU or Java to read"
    assert all(any(form in p for p in patterns) for form in (WORD, NON_WORD, NON_WORD_OR_UNDERSCORE, BOUNDARY))
    c = rules["constants"]
    assert (c["overhang_s"], c["low_conf"], c["repeat_times"]) == (mt.OVERHANG_S, mt.LOW_CONF, 3)
    assert rules["digest"] == hashlib.sha256(json.dumps([rules["lists"], rules["caption"], c], ensure_ascii=False,
                                                        sort_keys=True).encode("utf-8")).hexdigest()


def test_the_exported_constants_behave_as_mt_pys_own_signs():
    """The thresholds copied out of _stretched, _overhangs and _failed, checked by what those functions answer."""
    c = load("made_up.json")["constants"]
    word = "Hallo"                                   # 5 letters: 5/12 s to say; stretched needs 5 s and 2.5x that
    line = lambda end: {"t": 0.0, "end": end, "text": word}
    assert mt._stretched(line(c["stretched_min_s"])) and not mt._stretched(line(c["stretched_min_s"] - 0.01))
    long_text = "a" * 60                             # 60 letters: 5 s to say, so 12.5 s at the factor
    assert mt._stretched({"t": 0.0, "end": 2.5 * 60 / c["letters_per_s"], "text": long_text})
    assert not mt._stretched({"t": 0.0, "end": 2.5 * 60 / c["letters_per_s"] - 0.01, "text": long_text})
    wide = chr(0x3042) * 20                          # 20 kana: 4 s to say, 10 s at the factor
    assert re.fullmatch(c["wide_chars"] + "+", wide)
    assert mt._stretched({"t": 0.0, "end": 2.5 * 20 / c["wide_per_s"], "text": wide})
    assert not mt._stretched({"t": 0.0, "end": 2.5 * 20 / c["wide_per_s"] - 0.01, "text": wide})
    assert mt._overhangs({"t": 0, "end": 7.0}, 7.0 - c["overhang_s"]) and not mt._overhangs({"t": 0, "end": 6.99}, 2.0)
    failed = lambda lp, cr: mt._failed({"_temp": 0.2, "_lp": lp, "_cr": cr})
    assert failed(c["failed_logprob"] - 0.01, 1.0) and not failed(c["failed_logprob"], 1.0)
    assert failed(-0.1, c["failed_compression"] + 0.01) and not failed(-0.1, c["failed_compression"])
    assert not mt._failed({"_temp": 0.0, "_lp": -5.0, "_cr": 9.0}), "no sign without a temperature fallback"


def test_the_rules_as_a_phone_applies_them_give_every_kind_of_the_vectors():
    r"""The patterns of made_up.json, compiled as the phones compile them (Python's re here, \p{L}\p{N} as the ranges of
    those categories, with the match key and its Turkish i and ß), give mt.py's kind for every text of
    made_up_vectors.json."""
    rules, ranges = load("made_up.json"), letters_and_numbers()
    compiled = {k: [compile_as_a_phone(p, re.I, ranges) for p in v] for k, v in rules["lists"].items()}
    compiled["caption"] = compile_as_a_phone(rules["caption"], 0, ranges)
    wrong = [(row["text"], row["kind"]) for row in load("made_up_vectors.json")
             if kind_by_the_rules(rules, compiled, row["text"]) != row["kind"]]
    assert wrong == []


def test_the_vectors_hold_the_texts_where_icu_and_java_read_classes_and_case_otherwise():
    """A combining mark (U+064B), a joiner (U+200D) and ß/ẞ: the cases tests/test_mt.py adds for the phones."""
    texts = {row["text"]: row["kind"] for row in load("made_up_vectors.json")}
    assert texts["شكراً على المشاهدة"] == "media" and texts["Thanks for watching\u200d!"] == "media"
    assert texts["Tschüß!"] is None and texts["Tschüss!"] == "short" and texts["Laßt mir einen Daumen da!"] is None
    keys = {v["text"]: v["key"] for v in load("core_vectors.json")["made_up"]["match_key"]}
    assert keys["TSCHÜẞ!"] == "TSCHÜ" + SHARP_S + "!" and keys["Tschüß!"] == "Tschü" + SHARP_S + "!"


# ---------- made_up_vectors.json ----------
def test_made_up_vectors_have_the_shape_and_cover_the_tests_of_mt_py():
    rows = load("made_up_vectors.json")
    assert isinstance(rows, list) and len(rows) >= 300
    for row in rows:
        assert set(row) == {"text", "kind", "sentences", "screen"}
        assert len(row["screen"]) == 8
        assert all(set(case) == {"context", "end", "audio_end", "alone", "made_up", "text"} for case in row["screen"])
    texts = {row["text"] for row in rows}
    assert {"İzlediğiniz için teşekkür ederim", "IZLEDIĞINIZ İÇIN TEŞEKKÜR EDERIM"} <= texts, "the Turkish i cases"
    harvested = {json.loads(line)["text"] for line in open(ROOT / "tests" / "data" / "screen_cases.jsonl", encoding="utf-8")}
    assert harvested <= texts
    kinds = {row["kind"] for row in rows}
    assert kinds == {None, "always", "media", "doubtful", "meeting", "short"}


def test_a_sample_of_the_made_up_vectors_is_mt_pys_answer():
    rows = load("made_up_vectors.json")
    for row in rows:
        assert mt._made_up_kind(row["text"]) == row["kind"] and mt._sentences(row["text"]) == row["sentences"]
    for row in rows[::7]:
        for case in row["screen"]:
            line = {"t": 0.0, "end": case["end"], "lang": "ru", "conf": 0.9, "text": row["text"]}
            others = [] if case["alone"] else [{"t": 2.0, "end": 4.0, "lang": "ru", "conf": 0.9, "text": "Und weiter."}]
            got = mt.screen_made_up([line, *others], case["audio_end"], case["context"])[0]
            assert (got.get("made_up"), got["text"]) == (case["made_up"], case["text"]), (row["text"], case)


# ---------- languages.json ----------
def test_languages_are_whispers_hundred_by_the_names_the_mac_shows():
    data = load("languages.json")
    assert set(data) == {"schema", "generated_from", "low_conf", "unlisted_conf", "languages"}
    assert (data["low_conf"], data["unlisted_conf"]) == (mt.LOW_CONF, mt.UNLISTED_CONF)
    codes = [entry["code"] for entry in data["languages"]]
    assert codes == list(mt.WHISPER_NAMES) and len(set(codes)) == 100 and set(codes) == mt.WHISPER_LANGS
    for entry in data["languages"]:
        assert set(entry) == {"code", "name"} and mt.whisper_code(entry["name"]) == entry["code"], entry
    names = {entry["code"]: entry["name"] for entry in data["languages"]}
    assert (names["en"], names["ru"], names["de"], names["yue"], names["my"]) == ("English", "Russian", "German", "Cantonese", "Burmese")


# ---------- core_vectors.json ----------
SECTIONS = {"schema", "generated_from", "about", "constants", "resolve_granularity", "looks_mixed", "choose_language", "best_allowed",
            "runner_up", "decode_unit", "group_spans", "segment_lines", "hms", "fmt", "parse_transcript", "render", "round_trip",
            "pause_note", "made_up_note", "doubt", "doubt_note", "header_notes", "translation_file_name", "hour_stamp",
            "data_folder", "claim_stem", "check_name", "made_up"}


def test_core_vectors_have_every_section():
    core = load("core_vectors.json")
    assert set(core) == SECTIONS
    assert set(core["made_up"]) == {"match_key", "trim", "outro_key", "repeated", "replay", "cut_loops", "looped",
                                    "letters", "duration"}
    assert all(core[k] for k in SECTIONS - {"schema", "generated_from"})
    described = set(core["about"])
    assert described == (SECTIONS - {"schema", "generated_from", "about", "made_up"}) | {"made_up." + k for k in core["made_up"]}
    c = core["constants"]
    assert (c["rate"], c["chunk_s"], c["min_s"], c["live_close_s"]) == (mt.RATE, mt.CHUNK_S, mt.MIN_S, mt.LIVE_CLOSE_S)
    assert {k: tuple(v) for k, v in c["granularity"].items()} == mt.GRANULARITY
    assert (c["split_conf"], c["split_second"], c["unlisted_conf"], c["zwsp"]) == (mt.SPLIT_CONF, mt.SPLIT_SECOND, mt.UNLISTED_CONF, ZWSP)
    assert c["unlisted_sure"] == mt.UNLISTED_SURE
    assert [tuple(x) for x in c["doubt_signs"]] == list(mt.DOUBT_WEIGHTS.items())
    assert (c["doubt_strength"], c["doubt_mark"], c["fast_lps"], c["quick_lps"], c["speed_min_s"]) == \
        (mt.DOUBT_STRENGTH, mt.DOUBT_MARK, mt.FAST_LPS, mt.QUICK_LPS, mt.SPEED_MIN_S)
    assert (c["copy_s"], c["repeat_s"], c["repeat_times"]) == (mt.COPY_S, mt.REPEAT_S, mt.REPEAT_TIMES)
    assert c["transcript_line"] == mt.LINE.pattern and c["note_line"] == mt.NOTE_LINE.pattern


def test_a_sample_of_the_core_vectors_is_mt_pys_answer():
    core = load("core_vectors.json")
    for v in core["choose_language"]:
        assert list(mt.choose_language([tuple(p) for p in v["probs"]], v["allowed"])) == [v["lang"], v["conf"], v["guess"]]
    for v in core["group_spans"]:
        spans = [{"start": a, "end": b} for a, b in v["spans"]]
        assert mt.group_spans(spans, rate=v["rate"], min_s=v["min_s"], max_s=v["max_s"]) == v["chunks"]
    for v in core["fmt"]:
        assert mt.fmt(dict(v["line"]), v["text"]) == v["out"]
    for v in core["parse_transcript"]:
        assert mt.parse_transcript(v["text"])["lines"] == v["lines"]
    for v in core["doubt"]:
        lines = [{"t": l["t"], **({"end": l["end"]} if l["end"] is not None else {}), "lang": "en", "conf": 0.9,
                  "text": l["text"]} for l in v["lines"]]
        mt.mark_doubt(lines)
        assert [{"doubt": l.get("doubt", []), "doubtful": bool(l.get("doubtful"))} for l in lines] == v["out"]
    assert any(o["doubtful"] for v in core["doubt"] for o in v["out"])
    assert {s for v in core["doubt"] for o in v["out"] for s in o["doubt"]} == \
        {"loop", "fast", "quick", "copy", "copy-short", "repeated", "repeated-short"}   # every text sign a phone computes
    for v in core["made_up"]["looped"]:
        assert mt._looped(v["text"]) == v["looped"]
    for v in core["round_trip"]:
        assert mt.render(mt.parse_transcript(v["text"])) == v["text"]
    for v in core["pause_note"]:
        assert mt.pause_note(v["recorded_s"], v["paused_s"]) == v["note"]
    for v in core["translation_file_name"]:
        assert mt.translation_file_name(v["stem"], v["language"]) == v["name"]
    for v in core["hour_stamp"]:
        assert mt.hour_stamp(Path(v["folder"])) == v["hour"]
    for v in core["resolve_granularity"]:
        if v.get("error"):
            with pytest.raises(ValueError):
                mt.resolve_granularity(v["granularity"], v["languages"])
        else:
            assert mt.resolve_granularity(v["granularity"], v["languages"]) == v["result"]


def test_the_loop_and_duration_vectors_are_mt_pys_answer_and_hold_the_cases_a_port_gets_wrong():
    """_cut_loops and _no_duration (1.16.0): every vector is mt.py's answer; among them loops of one and of four words,
    a run of 7 copies that stays, a cut with text after it, a loop with a combining mark or case difference, and the
    durations at and around no_duration_s, an end before t, a missing end and an end of 0."""
    core = load("core_vectors.json")
    loops = {v["text"]: v["cut"] for v in core["made_up"]["cut_loops"]}
    assert all(mt._cut_loops(t) == c for t, c in loops.items())
    assert loops["God God God God God God God God God God"] == "God God God …"
    assert loops["Hey hey hey hey hey hey hey"] == "Hey hey hey hey hey hey hey"
    assert loops["one two three four " * 8 + "five"] == "one two three four one two three four one two three four … five"
    assert sum(c != t for t, c in loops.items()) >= 8
    duration = core["made_up"]["duration"]
    for v in duration:
        assert mt.made_up({"t": v["t"], "end": v["end"], "lang": "ru", "conf": 0.9, "text": "Да."}, alone=False) == v["made_up"]
    assert {v["made_up"] for v in duration} == {"no duration", None}
    assert any(v["end"] is None for v in duration) and any(v["end"] == 0.0 for v in duration)


def test_the_vectors_hold_the_rounding_cases_a_port_gets_wrong():
    """Python rounds halves to even and rounds the binary value: round(0.495, 2) is 0.49 (so the tag gets its '?'),
    round(2.5) is 2 (a pause of 2.5 s is '2 s'), round(0.15, 1) is 0.1. A port with schoolbook rounding fails these."""
    core = load("core_vectors.json")
    confs = {(v["probs"][0][1], v["conf"]) for v in core["choose_language"] if v["probs"] and not v["allowed"]}
    assert {(0.495, 0.49), (0.125, 0.12), (0.285, 0.28), (0.005, 0.01)} <= confs
    notes = {v["paused_s"]: v["note"] for v in core["pause_note"]}
    assert notes[2.5].endswith(" 2 s") and notes[3.5].endswith(" 4 s") and notes[60.5].endswith(" 1 min 0 s")
    starts = [line["t"] for v in core["segment_lines"] for line in v["lines"]]
    assert 0.1 in starts and 0.2 in starts


def test_the_tag_and_zwsp_cases_are_there():
    outs = [v["out"] for v in load("core_vectors.json")["fmt"]]
    assert "[00:00:09] [de] Genau 0.5." in outs and "[00:00:09] [de?] Knapp darunter." in outs
    assert "[00:00:02] [en] " + ZWSP + "<laughs> right" in outs and "[00:00:02] [en] <Speaker 1> <laughs> right" in outs
    assert "[100:00:00] [en] A hundred hours in." in outs and "# [00:00:00] A header note at 0" in outs


def test_the_replays_are_screened_as_test_mt_screens_them():
    """The harvested lines, piece by piece, as tests/test_mt.py's _replay_screen_cases screens them."""
    replays = load("core_vectors.json")["made_up"]["replay"]
    rows = [json.loads(line) for line in open(ROOT / "tests" / "data" / "screen_cases.jsonl", encoding="utf-8")]
    assert len(replays) == 2 * len({r["run"] for r in rows})
    assert sum(len(p["lines"]) for v in replays for p in v["pieces"]) == 2 * len(rows)
    shown = {}
    for v in replays:
        for piece in v["pieces"]:
            for line, out in zip(piece["lines"], piece["out"]):
                shown.setdefault(v["context"], {})[(v["run"], line["t"], line["text"])] = out["made_up"] is None
    real = [r for r in rows if r["label"] in ("real", "unmatched", "real+appended")]
    for context in ("recording", "media"):
        assert all(shown[context][(r["run"], r["t"], r["text"])] for r in real), "real speech is never hidden"


# ---------- the speed check: a reference of speed_contract.json's rules ----------
def contract():
    return load("speed_contract.json")


def le(a, b, tol):
    return a <= b + tol


def passes_after(r, k):
    return r.get("error") is None and r.get("rtf") is not None and le(r["rtf"], k["after_max"], k["tolerance"])


def passes_live(r, k):
    return r.get("error") is None and r.get("rtf_live") is not None and le(r["rtf_live"], k["live_max"], k["tolerance"])


def choose(results, ladder, k):
    rank = {m["id"]: m["rank"] for m in ladder}
    ok = [r for r in results if r.get("error") is None]
    if not ok:
        return {"after_model": None, "slow": False, "live_model": None, "live_default": False, "hot": False}
    good = [r for r in ok if passes_after(r, k)]
    after = max(good, key=lambda r: rank[r["model"]]) if good else min(ok, key=lambda r: rank[r["model"]])
    lives = [r for r in ok if passes_live(r, k)]
    live = max(lives, key=lambda r: rank[r["model"]]) if lives else None
    return {"after_model": after["model"], "slow": not good, "live_model": live["model"] if live else None,
            "live_default": live is not None and live["model"] == after["model"],
            "hot": any(r.get("thermal_end") in k["hot_states"] for r in ok)}


def space_ok(model, free, on_disk, k):
    return model["bundled"] or model["id"] in on_disk or free + k["tolerance"] >= model["bytes"] * k["space_factor"]


def ios_walk(v, ladder, k):
    candidates = sorted((m for m in ladder if m["id"] in v["supported"]), key=lambda m: -m["rank"])
    answers, steps, results = list(v["answers"]), [], []
    for m in candidates:
        if v["available_bytes"] < m["bytes"] + k["mem_margin_mb"] * k["units"]["mb"]:
            steps.append({"skip": m["id"], "reason": "memory"})
            continue
        if not space_ok(m, v["free_bytes"], v["on_disk"], k):
            steps.append({"skip": m["id"], "reason": "space"})
            continue
        if any(passes_after(r, k) for r in results):
            steps.append({"ask_live": m["id"]})
            if not answers.pop(0):
                steps.append({"stop": "declined"})
                return steps, choose(results, ladder, k)
        steps.append({"measure": m["id"]})
        result = dict(v["measure"][m["id"]], model=m["id"])
        results.append(result)
        if passes_after(result, k) and passes_live(result, k):
            steps.append({"stop": "passed"})
            return steps, choose(results, ladder, k)
    steps.append({"stop": "ladder_end"})
    return steps, choose(results, ladder, k)


def android_walk(v, ladder, k):
    rungs = sorted(ladder, key=lambda m: m["rank"])
    steps, results = [{"measure": rungs[0]["id"]}], [dict(v["measure"][rungs[0]["id"]], model=rungs[0]["id"])]
    for last, nxt in zip(rungs, rungs[1:] + [None]):
        result = results[-1]
        if result.get("error") is not None:
            steps.append({"stop": "error", "model": last["id"]})
            break
        if not passes_after(result, k):
            steps.append({"stop": "slow", "model": last["id"]})
            break
        if nxt is None:
            steps.append({"stop": "ladder_end"})
            break
        predicted = result["rtf"] * k["cost_ratio"][nxt["family"] + "/" + last["family"]]
        if predicted > k["predict_max"] + k["tolerance"]:
            steps.append({"stop": "predicted", "model": nxt["id"], "predicted": predicted})
            break
        gate = k["ram_gate_gb"].get(nxt["family"])
        if gate is not None and v["total_ram_bytes"] < gate * k["units"]["gb"]:
            steps.append({"stop": "ram", "model": nxt["id"]})
            break
        if not space_ok(nxt, v["free_bytes"], v["on_disk"], k):
            steps.append({"stop": "space", "model": nxt["id"]})
            break
        steps.append({"measure": nxt["id"], "predicted": predicted})
        results.append(dict(v["measure"][nxt["id"]], model=nxt["id"]))
    return steps, choose(results, ladder, k)


def same(got, want, tol):
    """Equal, floats within tol, recursively."""
    if isinstance(want, float) or isinstance(got, float):
        return isinstance(got, (int, float)) and isinstance(want, (int, float)) and abs(got - want) <= tol
    if isinstance(want, dict):
        return isinstance(got, dict) and set(got) == set(want) and all(same(got[x], want[x], tol) for x in want)
    if isinstance(want, list):
        return isinstance(got, list) and len(got) == len(want) and all(same(a, b, tol) for a, b in zip(got, want))
    return got == want


def os_minor(version):
    parts = (version.split(".") + ["0"])[:2]
    return ".".join(parts)


def remeasure(stored, current):
    if stored is None:
        return ["no_measurement"]
    reasons = []
    for field in ("device", "os", "engine", "catalogue", "compute"):
        a, b = stored[field], current[field]
        if (os_minor(a) != os_minor(b)) if field == "os" else (a != b):
            reasons.append(field)
    return reasons


def ema(start, jobs, alpha):
    value, values = start, []
    for job in jobs:
        if job["audio_s"] > 0:
            rtf = job["proc_s"] / job["audio_s"]
            value = rtf if value is None else alpha * rtf + (1 - alpha) * value
        values.append(value)
    return values


def step_down(updates, smaller, k):
    start, previous = None, 0
    for i, (audio, proc) in enumerate(updates):
        if proc / audio > k["step_down_rtf"] + k["tolerance"]:
            if start is None:
                start = previous
            if smaller and audio - start + k["tolerance"] >= k["step_down_after_audio_s"]:
                return i
        else:
            start = None
        previous = audio
    return None


def test_the_speed_contract_holds_the_constants_of_the_design():
    k = contract()
    assert k["schema"] == 1
    assert (k["clip_s"], k["warmup_passes"], k["timed_passes"]) == (30.0, 1, 2)
    assert (k["after_max"], k["live_max"], k["predict_max"]) == (0.8, 0.5, 1.2)
    assert k["cost_ratio"] == {"base/tiny": 2.0, "small/base": 3.5, "turbo/small": 3.0}
    assert (k["mem_margin_mb"], k["ram_gate_gb"]) == (600, {"small": 3, "turbo": 6})
    assert (k["job_ema_alpha"], k["step_down_rtf"], k["step_down_after_audio_s"], k["live_backlog_s"]) == (0.3, 1.1, 600, 60)
    assert k["hot_states"] == ["serious", "critical"] and set(k["hot_states"]) <= set(k["thermal_states"])
    assert sorted(k["families"], key=k["families"].get) == ["tiny", "base", "small", "turbo"]
    for pair in k["cost_ratio"]:
        upper, lower = pair.split("/")
        assert k["families"][upper] == k["families"][lower] + 1, pair
    assert set(k["android_thermal"]) == {str(n) for n in range(7)} and set(k["android_thermal"].values()) <= set(k["thermal_states"])


def test_the_ladders_of_the_vectors_are_the_catalogue_of_the_design():
    ladders = load("speed_vectors.json")["ladders"]
    for ladder in ladders.values():
        assert sorted(m["rank"] for m in ladder) == [1, 2, 3, 4]
        assert all(contract()["families"][m["family"]] == m["rank"] for m in ladder)
    assert [m["bytes"] for m in ladders["ios"]] == [626718238, 486487465, 146719453, 76635397]
    assert [m["bytes"] for m in ladders["android"]] == [32152673, 59707625, 190085487, 574041195]
    assert [m["bundled"] for m in ladders["android"]] == [True, False, False, False]


def test_every_speed_vector_gives_what_the_rules_give():
    k, vectors = contract(), load("speed_vectors.json")
    tol, ladders = k["tolerance"], vectors["ladders"]
    for v in vectors["rtf"]:
        passes = [w / v["clip_s"] for w in v["wall_s"]]
        assert same(passes, v["rtf_passes"], tol) and same(max(passes), v["rtf"], tol), v["name"]
    for v in vectors["choose"]:
        assert choose(v["results"], ladders[v["ladder"]], k) == v["choice"], v["name"]
    for v in vectors["ios_walk"]:
        steps, choice = ios_walk(v, ladders["ios"], k)
        assert (steps, choice) == (v["steps"], v["choice"]), v["name"]
    for v in vectors["android_walk"]:
        steps, choice = android_walk(v, ladders["android"], k)
        assert same(steps, v["steps"], tol) and choice == v["choice"], v["name"]
    for v in vectors["ema"]:
        assert same(ema(v["start"], v["jobs"], k["job_ema_alpha"]), v["values"], tol), v["name"]
    for v in vectors["step_down"]:
        assert step_down(v["updates"], v["smaller_exists"], k) == v["offer_at"], v["name"]
    for v in vectors["live_backlog"]:
        text = (f"Live is {int(math.floor(v['backlog_s']))} s behind: the rest is finished after Stop"
                if v["backlog_s"] > k["live_backlog_s"] + tol else None)
        assert text == v["text"], v
    for v in vectors["remeasure"]:
        reasons = remeasure(v["stored"], v["current"])
        assert (reasons, bool(reasons)) == (v["reasons"], v["remeasure"]), v["name"]
    for v in vectors["thermal"]:
        if v["platform"] == "android":
            assert k["android_thermal"][str(v["status"])] == v["state"], v
        assert (v["state"] in k["hot_states"]) == v["hot"], v


def test_the_speed_vectors_pin_every_branch():
    vectors = load("speed_vectors.json")
    ios_steps = [s for v in vectors["ios_walk"] for s in v["steps"]]
    assert {s.get("stop") for s in ios_steps} >= {"passed", "declined", "ladder_end"}
    assert {s.get("reason") for s in ios_steps} >= {"memory", "space"} and any("ask_live" in s for s in ios_steps)
    android_stops = {s.get("stop") for v in vectors["android_walk"] for s in v["steps"]}
    assert android_stops >= {"slow", "predicted", "ram", "space", "error", "ladder_end"}
    choices = [v["choice"] for v in vectors["choose"]]
    assert any(c["slow"] for c in choices) and any(c["hot"] for c in choices) and any(c["after_model"] is None for c in choices)
    assert any(c["live_default"] for c in choices) and any(c["live_model"] and not c["live_default"] for c in choices)
    assert any(v["offer_at"] is None for v in vectors["step_down"]) and any(v["offer_at"] for v in vectors["step_down"])
    reasons = {r for v in vectors["remeasure"] for r in v["reasons"]}
    assert reasons == {"no_measurement", "device", "os", "engine", "catalogue", "compute"}


# ---------- the speed-check clip ----------
CLIP = SHARED / "speedcheck" / "clip.wav"


def clip_samples():
    with wave.open(str(CLIP), "rb") as w:
        frames = w.readframes(w.getnframes())
    samples = array.array("h", frames)
    if sys.byteorder == "big":
        samples.byteswap()
    return samples


def test_the_clip_is_30_s_of_16_khz_mono_16_bit_pcm_with_a_plain_header():
    with wave.open(str(CLIP), "rb") as w:
        assert (w.getnchannels(), w.getframerate(), w.getsampwidth(), w.getnframes(), w.getcomptype()) == (1, 16000, 2, 480000, "NONE")
    data = CLIP.read_bytes()
    assert len(data) == 44 + 960000 and data[:4] == b"RIFF" and data[8:16] == b"WAVEfmt " and data[36:40] == b"data"


def test_the_clip_has_speech_in_each_stretch_and_silence_after_it():
    samples, rate = clip_samples(), 16000
    for k, lang in enumerate(("en", "de", "ru")):
        speech = samples[k * 10 * rate:(k * 10 + 9) * rate]
        rms = math.sqrt(sum(s * s for s in speech[::4]) / len(speech[::4]))
        assert rms > 300, (lang, rms)
        assert not any(samples[(k * 10 + 9) * rate:(k + 1) * 10 * rate]), f"the second after the {lang} stretch is silent"


def test_clip_txt_names_the_sentences_and_the_clips_digest():
    lines = (SHARED / "speedcheck" / "clip.txt").read_text(encoding="utf-8").splitlines()
    rows = [line.split("\t") for line in lines if not line.startswith("#")]
    assert [r[1] for r in rows] == ["en"] * 3 + ["de"] * 3 + ["ru"] * 3
    for start, lang, _voice, text in rows:
        first = {"en": 0, "de": 10, "ru": 20}[lang]
        assert first <= float(start) < first + 9 and text.strip()
    digest = next(line.split(": ")[1] for line in lines if line.startswith("# sha256 of clip.wav: "))
    assert hashlib.sha256(CLIP.read_bytes()).hexdigest() == digest


@pytest.mark.skipif(sys.platform == "win32", reason="no executable bit on Windows")
def test_make_clip_is_an_executable_script():
    """The exporter never makes the clip: test_the_committed_files_equal_a_fresh_export sees it write four files only."""
    script = SHARED / "speedcheck" / "make_clip.sh"
    assert os.access(script, os.X_OK) and script.read_text(encoding="utf-8").startswith("#!/usr/bin/env bash")


# ---------- FORMAT.md ----------
def test_format_md_links_stay_inside_meeting_transcriber():
    text = (SHARED / "FORMAT.md").read_text(encoding="utf-8")
    for target in re.findall(r"\]\(([^)\s]+)\)", text):
        if re.match(r"[a-z]+:", target) or target.startswith("#"):
            continue
        path = (SHARED / target.split("#")[0]).resolve()
        assert ROOT in path.parents or path == ROOT, target
        assert path.exists(), target
