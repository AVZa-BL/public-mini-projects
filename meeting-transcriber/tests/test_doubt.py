"""1.20.0: signs that Whisper may have made a line up (mark_doubt). A line whose signs weigh DOUBT_STRENGTH or more is
doubtful: kept, greyed in the window and marked "[doubtful: signs]" in every text file. In an audit of one user's
recordings (judged from the text alone), lines weighing 3 or more were bad 49 times and real 27 times: a mark, never a
reason to leave a line out."""
import json
import random
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_mt import _spans_for

RATE = mt.RATE


def line(t, end, text, **more):
    return {"t": t, "end": end, "lang": "en", "conf": 0.9, "text": text, **more}


def marks(lines):
    return [(l.get("doubt", []), bool(l.get("doubtful"))) for l in lines]


# ---------- what the speech detector heard ----------
@pytest.mark.parametrize("heard, level, signs", [
    (0.1, -30.0, ["no-speech", "quiet"]),
    (0.1, -15.0, ["no-speech"]),
    (0.1, -10.0, ["no-speech"]),                       # exactly AUDIBLE_DB is not within it
    (0.1, -9.9, ["no-speech-audible"]),                # something is audible there
    (0.1, None, ["no-speech"]),                        # the chunk had no speech to compare with
    (0.35, -25.0, ["quiet"]),                          # NO_SPEECH_P itself is speech; -25 dB is quiet
    (0.9, -24.9, []),
    (None, -26.0, ["quiet"]),
    (None, None, []),
])
def test_the_speech_detector_gives_no_speech_and_quiet(heard, level, signs):
    probe = {"t": 1.0, "text": "x", **({"_sp": heard} if heard is not None else {}), **({"_db": level} if level is not None else {})}
    assert mt._audio_signs(probe) == signs


def test_the_screen_puts_the_detector_signs_on_a_kept_line_and_a_checkpoint_keeps_them():
    lines = [line(1.0, 2.0, "We start now.", _sp=0.05, _db=-12.0),
             line(3.0, 4.0, "And go on.", _sp=0.9, _db=-2.0, doubt=["no-speech", "copy"]),
             line(5.0, 6.0, "!", _sp=0.05)]                               # made up: no letter
    mt.screen_made_up(lines, context="recording")
    assert [l.get("doubt") for l in lines] == [["no-speech"], ["copy"], None]   # heard anew: the old no-speech goes
    assert lines[2]["made_up"] and not any("_sp" in l or "_db" in l for l in lines)
    mt.screen_made_up(lines, context="recording")                          # a checkpoint's lines: nothing heard now
    assert [l.get("doubt") for l in lines] == [["no-speech"], ["copy"], None]


def test_a_line_cut_off_by_its_chunk_gets_no_verdict_and_so_no_detector_sign():
    import numpy as np
    prob, db = np.full(100, 0.01), np.full(100, -60.0)                     # 3.2 s, no speech anywhere
    lines = [line(0.2, 1.0, "at the start"), line(1.2, 2.0, "inside")]
    mt.screen_made_up(mt._hear(lines, (prob, db), 0), context="recording")
    assert [l.get("doubt") for l in lines] == [None, ["no-speech"]]


# ---------- the signs worked out from the text, the times and the neighbours ----------
def test_a_copy_of_the_line_before_within_10_s():
    lines = [line(0, 2, "We meet on Monday then."), line(10, 12, "we meet, on MONDAY then!")]
    mt.mark_doubt(lines)
    assert marks(lines) == [([], False), (["copy"], False)]               # 10 s is in (case and punctuation aside)
    later = [line(0, 2, "We meet on Monday then."), line(11, 13, "We meet on Monday then.")]
    mt.mark_doubt(later)
    assert marks(later) == [([], False), ([], False)]                     # 11 s is out
    short = [line(0, 1, "Да, да."), line(1, 2, "Да, да."), line(2, 3, "Да.")]
    mt.mark_doubt(short)
    assert marks(short) == [([], False), (["copy-short"], False), ([], False)]   # one word is never a copy
    two = [line(0, 1, "Thank you."), line(2, 3, "thank you")]
    mt.mark_doubt(two)
    assert marks(two) == [([], False), (["copy-short"], False)]          # 2 different words are still short


def test_the_same_words_3_times_within_10_minutes_mark_every_copy():
    texts = [(0, "Nu uitați să vă abonați"), (300, "Nu uitați să vă abonați"), (599, "nu uitați, să vă abonați!"),
             (1300, "Nu uitați să vă abonați")]
    lines = [line(t, t + 2, x) for t, x in texts]
    mt.mark_doubt(lines)
    assert marks(lines) == [(["repeated"], False)] * 3 + [([], False)]
    spread = [line(t, t + 2, "Nu uitați să vă abonați") for t in (0, 300, 601)]
    mt.mark_doubt(spread)
    assert marks(spread) == [([], False)] * 3                              # never 3 within 600 s
    edge = [line(t, t + 2, "Nu uitați să vă abonați") for t in (0, 300, 600)]
    mt.mark_doubt(edge)
    assert marks(edge) == [(["repeated"], False)] * 3                      # 600 s is within
    few = [line(t, t + 2, "ok ok ok") for t in (0, 5, 30)]
    mt.mark_doubt(few)
    assert [m[0] for m in marks(few)] == [["repeated-short"], ["copy-short", "repeated-short"], ["repeated-short"]]


@pytest.mark.parametrize("text, looped", [
    ("No, no, no, no", True), ("да, да, да", False), ("one two one two one two", True), ("one two one two", False),
    ("a b c a b c a b c", True), ("a b c d a b c d a b c d", True), ("God God god …", True), ("God god …", False),
    ("a - a - a - a", True), ("Thank you. Thank you. Thank you.", True), ("", False), ("… … … …", False),
])
def test_a_loop_is_one_word_4_times_or_a_phrase_3_times_back_to_back(text, looped):
    assert mt._looped(text) is looped


def test_a_loop_cut_by_the_screen_is_still_a_loop():
    cut = mt._cut_loops(" ".join(["ja"] * 9))
    assert cut == "ja ja ja …" and mt._looped(cut)


@pytest.mark.parametrize("end, text, sign", [
    (1.0, "a" * 20, None), (1.0, "a" * 21, "quick"), (1.0, "a" * 30, "quick"), (1.0, "a" * 31, "fast"),
    (0.2, "a" * 40, None),                                                 # under SPEED_MIN_S: no speed
    (0.3, "a" * 10, "fast"),                                               # SPEED_MIN_S itself has a speed
    (None, "a" * 40, None), (1.0, "1" * 40, None),                         # no end; digits are no letters
    (1.0, "谢" * 8, None), (1.0, "谢" * 9, "quick"), (1.0, "谢" * 13, "fast"),   # Han counts 2.5
    (1.0, "ありがとうございました", "quick"), (1.0, "감사합니다감사합니다감사", "quick"),
    (1.0, "감사합니다감사합니다감사합", "fast"),                                  # 12 x 2.5 = 30 is not over 30; 13 is
])
def test_speed_is_letters_a_second(end, text, sign):
    lines = [{"t": 0.0, **({"end": end} if end is not None else {}), "lang": "x", "conf": 1.0, "text": text}]
    mt.mark_doubt(lines)
    assert lines[0].get("doubt", []) == ([sign] if sign else [])


def test_an_island_and_a_line_past_the_audio_are_signs_and_the_detector_signs_stay():
    lines = [line(0, 2, "Good day.", island={"lang": "ro", "conf": 0.6, "text": "Bună ziua."}),
             line(60, 61, "late words here", doubt=["quiet"]), line(30, 31, "heard", doubt=["no-speech", "loop", "copy"])]
    mt.mark_doubt(lines, audio_end=60.0)
    assert marks(lines) == [(["lang-island"], False), (["quiet", "past-audio"], False), (["no-speech"], True)]
    mt.mark_doubt(lines)                                                   # no audio end: past-audio stays as it is
    assert lines[1]["doubt"] == ["quiet", "past-audio"]
    mt.mark_doubt(lines, audio_end=90.0)                                   # an audio end it is before: gone
    assert lines[1]["doubt"] == ["quiet"]


def test_weights_add_up_strongest_first_and_3_makes_a_line_doubtful():
    lines = [line(0, 1, "Thank you all for coming today."), line(1, 2, "Thank you all for coming today."),
             line(5, 6, "no no no no no no no no no no no no"), line(8, 9, "a really quick little line"),
             line(20, 21, "faint", doubt=["quiet", "no-speech-audible"])]
    changed = mt.mark_doubt(lines)
    assert marks(lines) == [(["quick"], False), (["copy", "quick"], True), (["loop", "quick"], True), (["quick"], False),
                            (["quiet", "no-speech-audible"], False)]   # one weight: in DOUBT_WEIGHTS' order
    assert changed == lines[:4]                                            # the last one's signs were already so
    assert mt.mark_doubt(lines) == []                                      # running it again changes nothing
    lines[1]["text"] = "Something else entirely."
    assert mt.mark_doubt(lines) == [lines[1]] and "doubtful" not in lines[1] and lines[1]["doubt"] == ["quick"]


def test_notes_and_made_up_lines_are_passed_over():
    lines = [line(0, 2, "We meet on Monday then."), {"t": 1.0, "note": "a note"},
             line(2, 4, "We meet on Monday then.", made_up="a test"), line(4, 6, "We meet on Monday then.")]
    mt.mark_doubt(lines)
    assert "doubt" not in lines[1] and "doubt" not in lines[2] and lines[3]["doubt"] == ["copy"]


def test_marking_chunk_by_chunk_ends_as_marking_the_whole_track_at_once():
    """since: only lines from since - REPEAT_S on can change, and reading from since - 2 * REPEAT_S is enough."""
    rng = random.Random(20)
    phrases = ["We meet on Monday then.", "Да, да.", "ok ok ok", "Nu uitați să vă abonați", "no no no no", "Thank you."]
    for _ in range(60):
        t, track = 0.0, []
        for _ in range(rng.randint(5, 60)):
            t += rng.choice([0.5, 2.0, 5.0, 9.0, 30.0, 200.0, 590.0])
            track.append(line(round(t, 1), round(t + rng.choice([0.5, 1.0, 3.0]), 1), rng.choice(phrases)))
        whole = [dict(l) for l in track]
        mt.mark_doubt(whole, audio_end=t)
        step, k = [], 0
        while k < len(track):
            n = rng.randint(1, 4)
            new = [dict(l) for l in track[k:k + n]]
            k += n
            step.extend(new)
            mt.mark_doubt(step, audio_end=t, since=min(l["t"] for l in new))
        assert marks(step) == marks(whole)


def test_the_lines_whose_marks_change_are_returned_in_time_order_earlier_ones_included():
    lines = [line(0.5, 2.5, "We meet on Monday then."), line(3.0, 5.0, "We meet on Monday then.")]
    assert mt.mark_doubt(lines, since=0.5) == [lines[1]]                   # a copy: 2, not doubtful
    lines.append(line(20.5, 22.5, "We meet on Monday then."))
    assert mt.mark_doubt(lines, since=20.5) == lines                       # the run of 3 marks the two before it too
    assert marks(lines) == [(["repeated"], False), (["copy", "repeated"], True), (["repeated"], False)]


# ---------- the mark in the text files ----------
def test_a_doubtful_line_is_marked_after_the_speaker_and_read_back():
    doubtful = line(7.0, 9.0, "Спасибо.", doubt=["copy", "repeated"], doubtful=True, speaker="Them")
    assert mt.fmt(doubtful) == "[00:00:07] [en] <Them> [doubtful: copy, repeated] Спасибо."
    assert mt.fmt(doubtful, "Thanks.") == "[00:00:07] [en] <Them> [doubtful: copy, repeated] Thanks."   # a translation too
    assert mt.fmt(line(7.0, 9.0, "fine", doubt=["quick"])) == "[00:00:07] [en] fine"   # too weak: no mark
    back = mt.parse_transcript(mt.render({"lines": [doubtful]}))["lines"][0]
    assert back == {"t": 7, "lang": "en", "conf": 1.0, "text": "Спасибо.", "speaker": "Them", "doubt": ["copy", "repeated"],
                    "doubtful": True}


def test_a_text_that_starts_like_the_mark_or_with_a_bracket_comes_back_as_it_was():
    for text, speaker, doubtful in [("[doubtful: loop] is what I said", None, False), ("[doubtful] x", "Them", False),
                                    ("<laughs> fine", None, True), ("[doubtful: loop] twice", None, True),
                                    ("<laughs> fine", "Them", True)]:
        l = line(1.0, 2.0, text, **({"speaker": speaker} if speaker else {}),
                 **({"doubt": ["no-speech"], "doubtful": True} if doubtful else {}))
        back = mt.parse_transcript(mt.render({"lines": [l]}))["lines"][0]
        assert back["text"] == text and back.get("speaker") == speaker and bool(back.get("doubtful")) == doubtful, text


def test_a_mark_written_otherwise_is_part_of_the_text():
    text = "[00:00:01] [en] [doubtful: Loop] a\n[00:00:02] [en] [doubtful:loop] b\n[00:00:03] [en] [Doubtful: loop] c\n"
    lines = mt.parse_transcript(text)["lines"]
    assert [l["text"][:10] for l in lines] == ["[doubtful:", "[doubtful:", "[Doubtful:"]
    assert not any("doubtful" in l for l in lines)


def test_the_note_says_how_many_lines_are_marked():
    assert mt.doubt_note(1) == ("1 line marked doubtful: Whisper may have made it up (the mark names the signs); kept, "
                                "check it against the audio")
    assert mt.doubt_note(3, (2, 2)).startswith("3 lines on track 2 marked doubtful: Whisper may have made them up")



# ---------- repeated copies folded in the text files (1.23.0) ----------
def test_repeated_copies_of_one_voice_fold_into_the_first_in_the_text_files():
    said = "Nu uitați să vă abonați"
    lines = [line(0, 2, said, speaker="Them"), line(300, 302, "Something else entirely here", speaker="Them"),
             line(310, 312, "nu uitați, să vă abonați!", speaker="Them"),    # the same words (outro_key)
             line(320, 322, said, speaker="You"),                             # marked on the track, but another voice
             line(599, 601, said, speaker="Them"),
             *[line(t, t + 1, "Thank you.") for t in (900, 905, 910)],        # under 3 words: no sign, never folded
             *[line(t, t + 2, said, speaker="Them") for t in (1300, 1500, 1700)]]   # 701 s after the last copy: a new run
    mt.mark_doubt(lines)
    assert mt.fold_repeats(lines) == {0: [2, 4], 8: [9, 10]}
    edge = [line(t, t + 1, x, doubt=["repeated-short"]) for t, x in ((0, "a b c"), (600, "A, b c!"), (1201, "a b c"))]
    assert mt.fold_repeats(edge) == {0: [1]}                                 # 600 s is within, 601 s starts anew
    note = "# [00:00:00] The line above comes 3 times, the last at 00:09:59: its 2 later copies are folded into it " \
           "(transcript.json keeps every copy)\n"
    text = mt.render({"lines": lines}, fold=True)
    assert text.startswith(f"[00:00:00] [en] <Them> {said}\n{note}[00:05:00] [en] <Them> Something else entirely here\n"
                           f"[00:05:20] [en] <You> [doubtful: copy, repeated] {said}\n[00:15:00] [en] Thank you.\n")
    assert text.endswith(f"[00:21:40] [en] <Them> {said}\n# [00:21:40] {mt.fold_note(3, 1700)}\n")
    assert text.count("\n") == len(lines) - 4 + 2
    translated = mt.render({"lines": lines}, [f"T{i}" for i in range(len(lines))], fold=True)
    assert translated.startswith(f"[00:00:00] [en] <Them> T0\n{note}[00:05:00] [en] <Them> T1\n")   # the same lines fold
    assert mt.render({"lines": lines}).count("\n") == len(lines)                   # unfolded unless asked
    assert mt.fold_note(2, 61) == ("The line above comes 2 times, the last at 00:01:01: its 1 later copy is folded into it "
                                   "(transcript.json keeps every copy)")


# ---------- in a whole run ----------
class Script:
    """An engine scripted per chunk (a chunk every 20 s; the audio's sample value is its second): segments in English."""
    name = "fake"

    def __init__(self, script):
        self.script = script

    def analyse(self, chunk, detect=True):
        return SimpleNamespace(chunk=chunk, probs=[("en", 0.97)] if detect else None)

    def decode(self, state, language):
        return [dict(s) for s in self.script[int(state.chunk[0]) // 20]]


def seg(start, end, text):
    return {"start": start, "end": end, "text": text, "logprob": -0.3}


def _stub(monkeypatch, starts, seconds=70):
    import numpy as np
    spans = [{"start": RATE * s, "end": RATE * (s + 6)} for s in starts]
    vad = SimpleNamespace(VadOptions=lambda **kw: None, get_speech_timestamps=lambda a, opts: _spans_for(a, spans))
    monkeypatch.setitem(sys.modules, "faster_whisper", SimpleNamespace(vad=vad))
    monkeypatch.setitem(sys.modules, "faster_whisper.vad", vad)
    monkeypatch.setattr(mt, "load_audio", lambda src, track=None: np.repeat(np.arange(seconds, dtype="float32"), RATE))


SAID = "We meet on Monday then."
SCRIPT = {0: [seg(0.5, 2.5, " " + SAID), seg(3.0, 5.0, " " + SAID)],
          1: [seg(0.5, 2.5, " " + SAID)],
          2: [seg(0.5, 4.5, " And that is all for today.")]}


class Captures:
    """Claude, translating each numbered line to 'T<n>', and keeping what it was sent."""
    sent = []

    def __init__(self):
        self.messages = self

    def create(self, **kw):
        content = kw["messages"][0]["content"]
        Captures.sent.append(content)
        n = content.split("\n\n", 1)[1].count("\n") + 1
        return SimpleNamespace(stop_reason="end_turn", content=[SimpleNamespace(type="text", text="\n".join(f"{i}|T{i}" for i in range(n)))])


def test_a_transcription_marks_its_doubtful_lines_live_and_in_every_file(monkeypatch, tmp_path, capsys):
    _stub(monkeypatch, (0, 20, 40))
    monkeypatch.setattr(mt, "get_engine", lambda: Script(SCRIPT))
    monkeypatch.setattr(mt, "EVENTS", True)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    doc = mt.transcribe(tmp_path / "x.wav", tmp_path)
    spoken = [l for l in doc["lines"] if "text" in l]
    assert marks(spoken) == [(["repeated"], False), (["copy", "repeated"], True), (["repeated"], False), ([], False)]
    assert any(l.get("note") == mt.doubt_note(1) for l in doc["lines"])
    events = [json.loads(l.split("\t", 1)[1]) for l in capsys.readouterr().out.splitlines() if l.startswith("@@LINE\t")]
    second = [e for e in events if e.get("t") == 3.0]
    assert [e.get("doubtful", False) for e in second] == [False, True]     # a copy at first; the third copy greys it
    saved = json.loads((tmp_path / "transcript.json").read_text(encoding="utf-8"))
    assert [l.get("doubtful", False) for l in saved["lines"] if "text" in l] == [False, True, False, False]
    monkeypatch.setitem(sys.modules, "anthropic", SimpleNamespace(Anthropic=Captures))
    Captures.sent = []
    mt.write_outputs(saved, tmp_path / "out", "m", ["German"])
    transcript = (tmp_path / "out" / "m.transcript.txt").read_text(encoding="utf-8")
    german = (tmp_path / "out" / "m.German.txt").read_text(encoding="utf-8")
    # The doubtful line is the second of three copies (1.23.0): folded into the first, in the translation file too.
    folded = f"# [00:00:00] {mt.fold_note(3, 20.5)}\n"
    assert f"[00:00:00] [en] {SAID}\n{folded}" in transcript and f"[00:00:00] [en] T0\n{folded}" in german
    assert "[doubtful" not in transcript + german
    assert "[00:00:03] [en] [doubtful: copy, repeated] T1" in mt.render(saved, mt.translate(saved, "German"))   # unfolded
    assert Captures.sent and not any("doubtful" in s or "folded" in s for s in Captures.sent)   # nor mark nor note sent
    assert f"# [00:01:10] {mt.doubt_note(1)}\n" in transcript


def test_a_track_of_a_call_leaves_the_note_to_the_call(monkeypatch, tmp_path):
    _stub(monkeypatch, (0, 20, 40))
    monkeypatch.setattr(mt, "get_engine", lambda: Script(SCRIPT))
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    lines = mt.transcribe_lines(tmp_path / "x.wav", None, position=(1, 2))
    assert sum(1 for l in lines if l.get("doubtful")) == 1 and not any("marked doubtful" in l.get("note", "") for l in lines)


def test_a_call_marks_again_after_the_echo_is_trimmed_and_counts_both_sides_once(monkeypatch, tmp_path, capsys):
    mic = [line(0.0, 2.0, "We meet on Monday then."), line(3.0, 5.0, "We meet on Monday then.")]
    mt.mark_doubt(mic)
    assert mic[1]["doubt"] == ["copy"]
    system = [line(10.0, 11.0, "Fine, see you.", doubt=["no-speech"], doubtful=True),
              line(0.0, 2.0, "We meet on Monday then.")]                  # the first mic line is the speakers' echo
    tracks = iter([mic, system])
    monkeypatch.setattr(mt, "transcribe_lines", lambda *a, **k: [dict(l) for l in next(tracks)])
    monkeypatch.setattr(mt, "EVENTS", False)
    doc = mt.transcribe_call(tmp_path / "mic.wav", tmp_path / "system.wav", tmp_path)
    you = [l for l in doc["lines"] if l.get("speaker") == "You"]
    assert [(l["t"], l["text"]) for l in you] == [(3.0, "We meet on Monday then.")]
    assert "doubt" not in you[0]                                           # what it copied was the echo
    notes = [l["note"] for l in doc["lines"] if "note" in l]
    assert notes == [mt.doubt_note(1)]                                     # the other side's line, counted once
    assert capsys.readouterr().err.count(mt.doubt_note(1)) == 1


def test_a_live_track_marks_its_shown_lines_and_sends_an_earlier_one_again(monkeypatch, capsys):
    monkeypatch.setattr(mt, "EVENTS", True)
    chunks = iter([[line(0.5, 2.5, SAID), line(3.0, 5.0, SAID)], [line(20.5, 22.5, SAID)]])
    monkeypatch.setattr(mt, "decode_chunk", lambda *a, **k: next(chunks))
    track = SimpleNamespace(pending=[(0, RATE * 6), (RATE * 20, RATE * 26)], chunks=[(0, RATE * 6), (RATE * 20, RATE * 26)],
                            base=0, audio=list(range(RATE * 30)), allowed=["en"], forced="en", speaker=None,
                            granularity="normal", covered=RATE * 26, fed=RATE * 26, _settle=lambda: None,
                            cp=SimpleNamespace(record=lambda i, lines: None))
    mt.LiveTrack.decode(track, None)
    mt.LiveTrack.decode(track, None)
    events = [json.loads(l.split("\t", 1)[1]) for l in capsys.readouterr().out.splitlines() if l.startswith("@@LINE\t")]
    assert [(e["t"], e.get("doubtful", False), e["live"]) for e in events] == [
        (0.5, False, True), (3.0, False, True), (20.5, False, True), (0.5, False, True), (3.0, True, True)]
    assert events[3]["doubt"] == ["repeated"] and events[4]["doubt"] == ["copy", "repeated"]
