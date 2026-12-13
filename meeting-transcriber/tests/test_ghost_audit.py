"""tools/ghost_audit.py: the read-only audit of made-up lines and ghost translations. Three synthetic meetings (one track,
a call, an import without audio) are built from shared/speedcheck/clip.wav; the audit must leave the data folder as it
was and give each planted line its sign and no real line a sign. Without faster-whisper (as in CI) the audio is judged
by level only, so a silent line carries 'quiet' instead of 'no-speech'."""
import csv
import json
import subprocess
import sys
import wave
from pathlib import Path

import pytest

np = pytest.importorskip("numpy")

MT = Path(__file__).resolve().parent.parent
AUDIT = MT / "tools" / "ghost_audit.py"
CLIP = MT / "shared" / "speedcheck" / "clip.wav"
RATE = 16000


def speech():
    with wave.open(str(CLIP)) as w:
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")


def track(layout, seconds):
    """layout: [(start_s, clip_from_s, length_s)] speech pieces; the rest is a faint noise floor."""
    s = speech()
    x = (np.random.default_rng(1).standard_normal(seconds * RATE) * 20).astype("int16")
    for start, frm, n in layout:
        x[start * RATE:(start + n) * RATE] = s[frm * RATE:(frm + n) * RATE]
    return x


def write_wav(path, x):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(x.tobytes())


def L(t, end, text, lang="ru", conf=0.95, **kw):
    return dict(t=t, end=end, lang=lang, conf=conf, text=text, **kw)


def save(folder, doc):
    (folder / "transcript.json").write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")


def build(data):
    # one track; speech 0-13 s and 40-60 s (the clip pauses at 7-10, 16-20, 27-30 s), nothing between
    m1 = data / "20261201-100000-standup"
    m1.mkdir(parents=True)
    write_wav(m1 / "audio.wav", track([(0, 0, 7), (7, 10, 6), (40, 20, 7), (47, 0, 7), (54, 10, 6)], 70))
    lines1 = [
        {"t": None, "note": "Recording started"},
        L(0.5, 3.0, "Доброе утро, коллеги, начнём."),                         # real
        L(3.2, 6.0, "Сегодня обсудим план на неделю."),                       # real
        L(6.2, 9.5, "Да, да."),                                               # real, short
        L(15.0, 18.0, "Продолжение следует..."),                              # silence
        L(20.0, 24.0, "Субтитры сделал DimaTorzok"),                          # silence
        L(41.0, 43.0, "Хорошо, давайте посмотрим цифры."),                    # real
        L(43.5, 44.0, "Спасибо большое за этот прекрасный подробный отчёт"),  # fast (45 letters in 0.5 s)
        L(44.5, 48.0, "да да да да да"),                                      # loop
        L(48.5, 50.0, "Посмотрим ещё раз."),                                   # real
        L(50.5, 52.0, "Посмотрим ещё раз."),                                   # dup (a copy within 10 s)
        L(52.5, 54.0, "Thank you for watching the video", lang="en"),        # repeat3 (3 copies within a minute)
        L(54.5, 56.0, "Thank you for watching the video", lang="en"),
        L(56.5, 58.0, "Thank you for watching the video", lang="en"),
        L(58.2, 59.5, "Значит так.", conf=0.3),                               # lang?
    ]
    lines1[1].update(tr={"Vietnamese": "Chào buổi sáng"}, tr_of="Доброе утро", tr_by={"Vietnamese": "hy"})  # tr-stale
    vi = [None, "Chào buổi sáng các đồng nghiệp, hãy bắt đầu.",
          "Translation: Hôm nay chúng ta sẽ thảo luận kế hoạch cho tuần.",     # tr-label
          "Vâng, vâng.",
          "Còn tiếp...\nĐây là một dòng thêm không có thời gian.",             # tr-newline
          "Here is the translation: Phụ đề bởi DimaTorzok",                   # tr-framing
          "Được rồi, hãy xem các con số.",
          "Cảm ơn rất nhiều vì báo cáo chi tiết tuyệt vời này",
          "vâng vâng vâng vâng vâng",                                          # the source loops as much: no tr-loop
          "Хорошо, посмотрим ещё раз сейчас.",                                 # tr-script (Cyrillic in Vietnamese)
          "Hãy xem lại một lần nữa.",
          "Cảm ơn bạn đã xem video này nhé",
          "Cảm ơn bạn đã xem video này nhé",
          "Cảm ơn bạn đã xem video này nhé",
          "Vậy là thế này. Và sau đó chúng tôi đã đi đến cửa hàng và mua rất nhiều thứ khác nhau cho cả gia đình."]  # tr-longer
    save(m1, {"source": "audio.wav", "lines": lines1, "translations": {"Vietnamese": vi}})
    # a call: microphone speech 0-7 s, the other side's 12-25 s
    m2 = data / "20261202-140000-call"
    m2.mkdir(parents=True)
    write_wav(m2 / "mic.wav", track([(0, 0, 7)], 40))
    write_wav(m2 / "system.wav", track([(12, 10, 6), (18, 20, 7)], 40))
    lines2 = [L(1.0, 4.0, "Hello, can you hear me?", "en", speaker="You"),
              L(2.0, 5.0, "Subtitles by the Amara.org community", "en", speaker="Them"),  # their track is silent here
              L(13.0, 16.0, "Yes, I can hear you well.", "en", speaker="Them"),
              L(17.0, 20.0, "Let's start with the agenda.", "en", speaker="Them"),
              L(30.0, 33.0, "Thanks for watching!", "en", speaker="Them"),                 # silence on both tracks
              L(34.0, 36.0, "Thanks for watching!", "en", speaker="You")]
    save(m2, {"source": "mic + system", "lines": lines2,
              "translations": {"vie_Latn [facebook/nllb-200-distilled-600M]": [
                  "Xin chào, bạn có nghe tôi không?", "Phụ đề của cộng đồng Amara.org", "Vâng, tôi nghe rõ.",
                  "Bắt đầu với chương trình nghị sự.", "", "Cảm ơn đã xem!"]}})
    # an imported file (no audio in its folder); a Japanese translation that kept English, one target for three sources
    m3 = data / "20261203-090000-import"
    m3.mkdir(parents=True)
    lines3 = [L(0.0, 3.0, "We will ship the release next Tuesday.", "en"),
              L(3.5, 6.0, "Please review the changes before Monday.", "en"),
              L(10.0, 12.0, "Okay, that is all from me.", "en"),
              L(20.0, 22.0, "Right, the budget then.", "en"),
              L(30.0, 32.0, "And one more question.", "en")]
    thanks = "ご視聴いただきありがとうございました。"
    save(m3, {"source": "meeting.m4a", "lines": lines3,
              "translations": {"ja [mlx-community/translategemma-12b-it-4bit] business": [
                  "来週の火曜日にリリースします。", "Please review the changes before Monday.", thanks, thanks, thanks]}})


def test_signs_and_read_only(tmp_path):
    data, out = tmp_path / "data", tmp_path / "out"
    build(data)
    before = {p: p.stat().st_mtime_ns for p in data.rglob("*")}
    r = subprocess.run([sys.executable, "-I", "-X", "utf8", str(AUDIT), "--data", str(data), "--out", str(out), "--clips"],
                       capture_output=True, text=True, encoding="utf-8")
    assert r.returncode == 0, r.stderr[-2000:]
    assert {p: p.stat().st_mtime_ns for p in data.rglob("*")} == before, "the data folder changed"
    rows = list(csv.DictReader(open(out / "lines.csv", encoding="utf-8")))
    silent = "quiet" if "speech detector: off" in r.stdout else "no-speech"
    sig = {(row["meeting"].split("-")[-1], float(row["t"])): set(row["signs"].split()) for row in rows}

    def has(m, t, *want):
        for w in want:
            assert any(g == w or g.startswith(w + ":") for g in sig[(m, t)]), f"{m} {t}: {w} missing in {sig[(m, t)]}"

    def hasnt(m, t, *bad):
        for b in bad:
            assert not any(g == b or g.startswith(b + ":") for g in sig[(m, t)]), f"{m} {t}: unexpected {b}"

    for t in (0.5, 3.2, 6.2, 41.0, 48.5):
        hasnt("standup", t, "no-speech", "loop", "fast", "dup", "repeat3", "quiet")
    has("standup", 15.0, silent)
    has("standup", 20.0, silent)
    has("standup", 43.5, "fast")
    has("standup", 44.5, "loop")
    has("standup", 50.5, "dup")
    for t in (52.5, 54.5, 56.5):
        has("standup", t, "repeat3")
    has("standup", 58.2, "lang?")
    has("standup", 0.5, "tr-stale")
    has("standup", 3.2, "tr-label")
    has("standup", 15.0, "tr-newline")
    has("standup", 20.0, "tr-framing")
    has("standup", 48.5, "tr-script")
    has("standup", 58.2, "tr-longer")
    hasnt("standup", 52.5, "tr-same")     # one source said three times is repeat3, not tr-same
    hasnt("standup", 44.5, "tr-loop")
    for t in (10.0, 20.0, 30.0):
        has("import", t, "tr-same")
    has("import", 3.5, "tr-script")
    hasnt("import", 0.0, "tr-script", "no-speech")
    has("call", 2.0, silent)              # judged on its own side's track (system.wav), not on the microphone's speech
    has("call", 30.0, silent, "tr-empty")
    has("call", 34.0, silent)
    for t in (1.0, 13.0, 17.0):
        hasnt("call", t, "no-speech", "quiet")
    clips = sorted(p.name for p in (out / "clips").glob("*.wav"))
    assert clips and len(clips) == len(set(clips))
    # a second run into the same folder must not replace lines.csv (it may hold the user's labels)
    again = subprocess.run([sys.executable, "-I", "-X", "utf8", str(AUDIT), "--data", str(data), "--out", str(out)],
                           capture_output=True, text=True, encoding="utf-8")
    assert again.returncode == 2 and "already holds" in again.stderr


@pytest.mark.parametrize("sep", [",", ";"])
def test_score_reads_quotes_past_the_sniffed_sample(tmp_path, sep):
    """Numbers and Excel double a quote inside a quoted field; a first 4 KB without one must not turn that off."""
    rows = [sep.join(["meeting", "t", "text", "signs", "label", "tr_label"])]
    rows += [sep.join(["m", str(i), "plain words", "fast", "real", ""]) for i in range(300)]
    rows.append(sep.join(["m", "999", '"he said ""stop"", then; left"', "loop", "made_up", ""]))
    f = tmp_path / "lines.csv"
    f.write_text("\n".join(rows) + "\n", encoding="utf-8")
    r = subprocess.run([sys.executable, "-I", "-X", "utf8", str(AUDIT), "--score", str(f)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    assert "not understood" not in r.stdout
    assert "SPOKEN LINES: 301 labelled" in r.stdout
