"""1.19.0: a line in a language heard nowhere else on its track (an island) is decoded again in the track's main language
(redo_islands), and an unlisted language that won a chunk under UNLISTED_SURE is checked against the best listed one
(decode_unit, tests in test_mt.py). Whisper's language guess for a short stretch is often wrong: in one user's meetings,
of 70 island lines 37 were in the wrong language and 5 made up, against 8 real."""
import json
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_mt import _spans_for

RATE = mt.RATE


def line(t, end, lang, text, conf=0.9, **more):
    return {"t": t, "end": end, "lang": lang, "conf": conf, "text": text, **more}


class ByLanguage:
    """An engine scripted per chunk (the chunk's index from the audio's first sample: sample value = its second, a chunk
    every 20 s): the language probabilities, and per language the segments a decode in it gives. It records each call."""
    name = "fake"

    def __init__(self, script):
        self.script, self.calls = script, []

    def analyse(self, chunk, detect=True):
        i = int(chunk[0]) // 20
        self.calls.append(("analyse", i, len(chunk), detect))
        return SimpleNamespace(chunk=chunk, probs=self.script[i][0] if detect else None)

    def decode(self, state, language):
        i = int(state.chunk[0]) // 20
        self.calls.append(("decode", i, language))
        return [dict(s) for s in self.script[i][1].get(language, [])]


def seg(start, end, text, logprob=-0.3):
    return {"start": start, "end": end, "text": text, "logprob": logprob}


def audio(seconds=70):
    import numpy as np
    return np.repeat(np.arange(seconds, dtype="float32"), RATE)


# ---------- which lines are islands ----------
def test_the_main_languages_cover_95_percent_of_the_speaking_time_most_spoken_first():
    lines = [line(0, 10, "en", "a"), line(10, 10.5, "de", "b"), line(11, 20, "en", "c")]
    assert mt.main_languages(lines) == ["en"]                       # 19 of 19.5 s: 97 %
    assert mt.main_languages([*lines, line(21, 22, "de", "d")]) == ["en", "de"]   # 19 of 20.5 s: 93 %, German comes in
    assert mt.main_languages([line(0, 0, "ru", "x"), line(1, 1.2, "ru", "y")]) == ["ru"]   # a line counts at least 0.5 s
    assert mt.main_languages([]) == []
    tie = [line(0, 2, "fr", "a"), line(3, 5, "it", "b")]
    assert mt.main_languages(tie) == ["fr", "it"]                   # a tie: in the order first heard, both needed


def test_an_island_is_outside_the_main_languages_and_unlike_both_neighbours():
    en = lambda t: line(t, t + 9, "en", "words")
    one = [en(0), line(10, 10.5, "ro", "Da."), en(11)]
    assert mt.island_lines(one, ["en"]) == [one[1]]
    two = [en(0), line(10, 10.5, "ro", "Da."), line(11, 11.5, "ro", "Nu."), en(12)]
    assert mt.island_lines(two, ["en"]) == []                       # two in a row: the language is heard again
    first_last = [line(0, 0.5, "pt", "Sim."), en(1), line(11, 11.5, "ja", "Hai.")]
    assert mt.island_lines(first_last, ["en"]) == [first_last[0], first_last[2]]   # the ends have one neighbour
    assert mt.island_lines([en(0), line(10, 10.5, "de", "Ja."), en(11)], ["en", "de"]) == []   # a main language


# ---------- what is done with an island ----------
def test_an_island_is_decoded_again_in_the_main_language_and_its_first_decode_is_kept():
    script = {1: ([("ro", .62), ("en", .3), ("de", .08)], {"en": [seg(0.25, 0.75, " Good day.")],
                                                           "ro": [seg(0.25, 0.75, " Bună ziua.")]})}
    engine = ByLanguage(script)
    lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Bună ziua.", conf=0.62, speaker="Them"),
             {"t": 22.0, "note": "a note"}, line(30.0, 40.0, "en", "After.")]
    kept, redone, unchanged, gone = mt.redo_islands(engine, audio(), lines)
    assert (redone, unchanged, gone) == (1, 0, [])
    assert kept[1] == {"t": 20.5, "end": 21.0, "lang": "en", "conf": 0.3, "text": "Good day.", "speaker": "Them",
                       "island": {"lang": "ro", "conf": 0.62, "text": "Bună ziua."}}
    assert kept[0] == lines[0] and kept[2] == {"t": 22.0, "note": "a note"} and "island" not in kept[3]
    # the line's own audio, ISLAND_PAD_S either side, detected, then decoded in the likeliest main language only
    pad = mt.ISLAND_PAD_S
    assert engine.calls == [("analyse", 1, round((21.0 + pad) * RATE) - round((20.5 - pad) * RATE), True), ("decode", 1, "en")]
    assert mt.fmt(kept[1]) == "[00:00:20] [en?] <Them> Good day."    # English's own probability there: shown as a guess


def test_an_island_decoded_again_loses_its_guess_tag_and_each_waits_for_another_recording(monkeypatch):
    waits = []
    monkeypatch.setattr(mt, "pause_for_recording", lambda sampler=None: waits.append(1) or False)
    script = {1: ([("ro", .62), ("en", .3)], {"en": [seg(0.25, 0.75, " Good day.")]}),
              2: ([("pt", .7), ("en", .2)], {"en": [seg(0.25, 0.75, " Yes.")]})}
    lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Bună ziua.", conf=0.81, guess=True),
             line(22.0, 39.0, "en", "Between."), line(40.5, 41.0, "pt", "Sim.", conf=0.7), line(45.0, 60.0, "en", "After.")]
    kept, redone, _, _ = mt.redo_islands(ByLanguage(script), audio(), lines)
    assert redone == 2 and "guess" not in kept[1] and kept[1]["island"] == {"lang": "ro", "conf": 0.81, "text": "Bună ziua."}
    assert len(waits) == 2                                           # one look before each island's decode, as between chunks


def test_the_likeliest_of_several_main_languages_is_used():
    script = {1: ([("ro", .5), ("de", .3), ("en", .2)], {"de": [seg(0.25, 0.75, " Guten Tag.")],
                                                         "en": [seg(0.25, 0.75, " Good day.")]})}
    engine = ByLanguage(script)
    lines = [line(0.0, 10.0, "en", "One."), line(10.5, 19.5, "de", "Zwei."), line(20.5, 21.0, "ro", "Bună ziua."),
             line(30.0, 40.0, "en", "Drei.")]
    kept, redone, _, _ = mt.redo_islands(engine, audio(), lines)
    assert redone == 1 and (kept[2]["lang"], kept[2]["conf"], kept[2]["text"]) == ("de", 0.3, "Guten Tag.")
    assert [c for c in engine.calls if c[0] == "decode"] == [("decode", 1, "de")]


def test_an_island_the_main_language_gives_nothing_for_keeps_its_first_decode_as_a_guess():
    engine = ByLanguage({1: ([("ro", .62), ("en", .3)], {})})
    lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Bună ziua.", conf=0.62), line(30.0, 40.0, "en", "After.")]
    kept, redone, unchanged, gone = mt.redo_islands(engine, audio(), lines)
    assert (redone, unchanged, gone) == (0, 1, [])
    assert kept[1] == {"t": 20.5, "end": 21.0, "lang": "ro", "conf": 0.62, "text": "Bună ziua.", "guess": True,
                       "island": {"lang": "ro", "conf": 0.62, "text": "Bună ziua."}}


def test_an_island_whose_main_language_decode_is_made_up_is_left_out_as_made_up():
    engine = ByLanguage({1: ([("ro", .62), ("en", .3)], {"en": [seg(0.25, 0.75, " Subtitles by the Amara.org community")]})})
    lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Mulțumesc.", conf=0.62), line(30.0, 40.0, "en", "After.")]
    kept, redone, unchanged, gone = mt.redo_islands(engine, audio(), lines)
    assert (redone, unchanged) == (0, 0) and [l["text"] for l in kept] == ["Before.", "After."]
    assert len(gone) == 1 and gone[0]["made_up"] == mt.ISLAND_MADE_UP


def test_a_real_short_reply_in_the_main_language_is_kept_however_short():
    """Never by text alone: a short thanks or a meeting's outro stays (made_up), here as an island's new words."""
    for text in (" Thank you.", " Thanks, bye.", " Спасибо за внимание."):
        engine = ByLanguage({1: ([("ro", .62), ("en", .3)], {"en": [seg(0.25, 0.75, text)]})})
        lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Mersi.", conf=0.62), line(30.0, 40.0, "en", "After.")]
        kept, redone, _, gone = mt.redo_islands(engine, audio(), lines, context="recording", mic=True)
        assert (redone, gone, kept[1]["text"]) == (1, [], text.strip()), text


def test_a_failed_decode_keeps_the_island_as_it_was(capsys):
    class Broken(ByLanguage):
        def decode(self, state, language):
            raise RuntimeError("out of memory")
    lines = [line(5.0, 15.0, "en", "Before."), line(20.5, 21.0, "ro", "Bună ziua.", conf=0.62), line(30.0, 40.0, "en", "After.")]
    before = json.loads(json.dumps(lines))
    kept, redone, unchanged, gone = mt.redo_islands(Broken({1: ([("ro", .62), ("en", .3)], {})}), audio(), lines)
    assert (kept, redone, unchanged, gone) == (before, 0, 0, [])
    assert "warning: the line at 00:00:20 was not decoded again: RuntimeError: out of memory" in capsys.readouterr().err


def test_nothing_is_decoded_again_without_an_island():
    engine = ByLanguage({})
    lines = [line(0, 10, "en", "a"), line(10, 12, "de", "b"), line(12, 20, "en", "c")]   # German: 2 of 20 s, main
    assert mt.redo_islands(engine, audio(), lines) == (lines, 0, 0, [])
    assert engine.calls == []
    assert mt.redo_islands(engine, audio(), [{"t": 0, "note": "only a note"}]) == ([{"t": 0, "note": "only a note"}], 0, 0, [])


def test_the_audio_decoded_again_stays_inside_the_track_and_one_window():
    engine = ByLanguage({0: ([("ro", .6), ("en", .3)], {"en": [seg(0.0, 0.5, " Yes.")]}),
                         3: ([("ro", .6), ("en", .3)], {"en": [seg(0.0, 0.5, " No.")]})})
    lines = [line(0.1, 0.4, "ro", "Da."), line(1.0, 30.0, "en", "Long."), line(31.0, 60.0, "en", "Long."),
             line(69.5, 69.9, "ro", "Nu.")]
    kept, redone, _, _ = mt.redo_islands(engine, audio(), lines)
    lengths = [c[2] for c in engine.calls if c[0] == "analyse"]
    assert redone == 2 and lengths == [round((0.4 + mt.ISLAND_PAD_S) * RATE), 70 * RATE - round((69.5 - mt.ISLAND_PAD_S) * RATE)]
    assert [l["text"] for l in kept] == ["Yes.", "Long.", "Long.", "No."]
    wide = [line(0, 5, "en", "a"), line(5, 400, "ro", "Lung."), line(400, 9000, "en", "b")]
    engine = ByLanguage({0: ([("ro", .6), ("en", .3)], {"en": [seg(0.0, 1.0, " Long.")]})})
    mt.redo_islands(engine, audio(10000), wide)
    assert [c[2] for c in engine.calls if c[0] == "analyse"] == [mt.CHUNK_S * RATE]   # never more than one window


def test_the_note_says_what_was_decoded_again():
    assert mt.island_note(1, 0) == ("1 line in a language heard nowhere else was decoded again in the main language "
                                    "(the first decode is kept in transcript.json)")
    assert mt.island_note(2, 1, (2, 2)) == ("2 lines in a language heard nowhere else on track 2 were decoded again in the "
                                            "main language (the first decode is kept in transcript.json); 1 such line gave "
                                            "nothing in the main language and keeps its first decode, tagged as a guess")
    assert mt.island_note(0, 2, (1, 2)) == ("2 such lines on track 1 gave nothing in the main language and keep their first "
                                            "decode, tagged as a guess")


# ---------- in a whole run ----------
def _stub_vad(monkeypatch, starts):
    spans = [{"start": RATE * s, "end": RATE * (s + 6)} for s in starts]
    vad = SimpleNamespace(VadOptions=lambda **kw: None, get_speech_timestamps=lambda a, opts: _spans_for(a, spans))
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(vad=vad))
    monkeypatch.setitem(sys.modules, "faster_whisper.vad", vad)
    monkeypatch.setattr(mt, "load_audio", lambda src, track=None: audio())


SCRIPT = {0: ([("en", .95), ("ro", .02)], {"en": [seg(0.5, 5.5, " The plan for today.")]}),
          1: ([("ro", .62), ("en", .3)], {"ro": [seg(0.5, 1.0, " Bună ziua.")], "en": [seg(0.5, 1.0, " Good day.")]}),
          2: ([("en", .95), ("ro", .02)], {"en": [seg(0.5, 5.5, " And the next steps.")]})}


def test_a_transcription_decodes_its_islands_again_and_writes_the_first_decode_only_to_transcript_json(monkeypatch, tmp_path, capsys):
    _stub_vad(monkeypatch, (0, 20, 40))
    engine = ByLanguage(SCRIPT)
    monkeypatch.setattr(mt, "get_engine", lambda: engine)
    monkeypatch.setattr(mt, "EVENTS", True)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    doc = mt.transcribe(tmp_path / "x.wav", tmp_path)
    spoken = [l for l in doc["lines"] if "text" in l]
    assert [(l["lang"], l["text"]) for l in spoken] == [("en", "The plan for today."), ("en", "Good day."), ("en", "And the next steps.")]
    assert spoken[1]["island"] == {"lang": "ro", "conf": 0.62, "text": "Bună ziua."}
    assert any(l.get("note") == mt.island_note(1, 0) for l in doc["lines"])
    saved = json.loads((tmp_path / "transcript.json").read_text(encoding="utf-8"))
    assert [l for l in saved["lines"] if "island" in l] == [spoken[1]]
    out = capsys.readouterr().out
    resent = [json.loads(l.split("\t", 1)[1]) for l in out.split("@@CLEAR")[-1].splitlines() if l.startswith("@@LINE\t")]
    assert resent[:4] == doc["lines"][:4] and resent[1]["text"] == "Good day."   # the window was sent the lines again
    assert f"@@NOTE\t{mt.island_note(1, 0)}" in out
    text = mt.render(saved)
    assert "Good day." in text and "Bună ziua" not in text           # the transcript files show the main language


def test_a_forced_language_has_no_islands_to_decode_again(monkeypatch, tmp_path):
    _stub_vad(monkeypatch, (0, 20, 40))
    engine = ByLanguage(SCRIPT)
    monkeypatch.setattr(mt, "get_engine", lambda: engine)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    lines = mt.transcribe_lines(tmp_path / "x.wav", "en")
    assert [c for c in engine.calls if c[0] == "analyse"] == [("analyse", i, 6 * RATE, False) for i in range(3)]
    assert not any("island" in l for l in lines)


def test_a_listed_language_heard_once_is_an_island_too(monkeypatch, tmp_path):
    """The choice made for 1.19.0: always the main language, a listed one included (the first decode stays in
    transcript.json)."""
    _stub_vad(monkeypatch, (0, 20, 40))
    engine = ByLanguage(SCRIPT)
    monkeypatch.setattr(mt, "get_engine", lambda: engine)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    lines = mt.transcribe_lines(tmp_path / "x.wav", "en,ro")
    spoken = [l for l in lines if "text" in l]
    assert spoken[1]["text"] == "Good day." and spoken[1]["island"]["lang"] == "ro"


# ---------- one language set: it is forced, and the job says what that costs ----------
def test_one_language_set_gets_a_warning_and_none_or_several_do_not():
    for language, name in (("de", "German"), ("English", "English"), (["ru"], "Russian"), ("zh", "Chinese"), ("ru, ru", "Russian")):
        text = mt.forced_warning(language)
        assert text.startswith(f"One language is set ({name}): every stretch of speech is written in {name}"), language
        assert "no ? to show it" in text and "leave the languages empty or choose every language spoken" in text
    for language in (None, "", "en, de", ["en", "ru"]):
        assert mt.forced_warning(language) is None, language


def test_a_transcription_with_one_language_says_so_once(monkeypatch, tmp_path, capsys):
    _stub_vad(monkeypatch, (0, 20, 40))
    monkeypatch.setattr(mt, "get_engine", lambda: ByLanguage(SCRIPT))
    monkeypatch.setattr(mt, "EVENTS", True)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    mt.transcribe(tmp_path / "x.wav", tmp_path, "en")
    assert capsys.readouterr().out.count(f"@@NOTE\t{mt.forced_warning('en')}\n") == 1
    mt.transcribe(tmp_path / "x.wav", tmp_path / "again", "en, ro")
    assert "One language is set" not in capsys.readouterr().out


def test_a_call_with_one_language_says_so_once_not_per_track(monkeypatch, tmp_path, capsys):
    said = lambda *a, **k: [{"t": 0.0, "end": 1.0, "lang": "de", "conf": 1.0, "text": "Hallo."}]
    monkeypatch.setattr(mt, "transcribe_lines", said)
    monkeypatch.setattr(mt, "EVENTS", False)
    mt.transcribe_call(tmp_path / "mic.wav", tmp_path / "system.wav", tmp_path, language="de", echo=False)
    assert capsys.readouterr().err.count(mt.forced_warning("de")) == 1
