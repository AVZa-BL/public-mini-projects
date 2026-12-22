"""Business use (MT_BUSINESS=1, or --business on a command): NLLB-200, whose licence (CC-BY-NC 4.0) is non-commercial, is
never downloaded, loaded or run. None of these tests needs Apple silicon: TranslateGemma and Hy-MT3 are test_mt's
stand-ins, and every way to NLLB is a stand-in that records the attempt and raises NLLBTouched (the `nllb` fixture)."""
import json
import os
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_mt import FakeAnthropic, _Events, _drain_translator, _fake_gemma, _fake_hy, _three_chunks

# The refusal of an offline translation by NLLB, word for word as the switch's contract gives it.
REFUSAL = ("error: NLLB-200 is not used in business use (MT_BUSINESS=1 or --business): its licence, CC-BY-NC 4.0, is "
           "non-commercial. Translate with Claude (leave out --offline) or, on Apple silicon, with --translator hy or "
           "--translator gemma.")
NOT_USED = ("NLLB-200 is not used in business use (MT_BUSINESS=1 or --business): its licence, CC-BY-NC 4.0, is "
            "non-commercial")
BUSINESS_HELP = ("business use (as MT_BUSINESS=1): NLLB-200, whose licence (CC-BY-NC 4.0) is non-commercial, is never "
                 "downloaded, loaded or run; offline translation then needs --translator hy or gemma (Apple silicon), and "
                 "a line in a language that model lacks stays untranslated, with a note; Claude and the transcription are "
                 "unchanged")
# Another copy of NLLB-200 (mt.py's example for MT_NLLB_MODEL): what tr_by holds after a run with it set to this one.
OTHER_NLLB = "JustFrederik/nllb-200-distilled-600M-ct2-int8"
# The NLLB-200 that made a translation in personal use: this run's MT_NLLB_MODEL, or another copy that a run before had set.
NLLB_COPIES = pytest.mark.parametrize("by", ["this run's", "another copy"])


def _copy(by):
    return mt.NLLB if by == "this run's" else OTHER_NLLB


# Every command that can translate or fetch a model, as argv without the options under test (files made by _files).
COMMANDS = {
    "transcribe": ["transcribe", "{tmp}/a.wav"],
    "translate": ["translate", "{tmp}/a.txt"],
    "record": ["record", "--live"],
    "record-then-transcribe": ["record"],
    "show": ["show", "x"],
    "call": ["call", "{tmp}/m.wav", "{tmp}/s.wav"],
    "follow": ["follow", "{tmp}/m.wav", "--into", "{tmp}"],
}


class NLLBTouched(BaseException):
    """A way to NLLB-200 was taken. A BaseException, so that no `except Exception` in mt.py can hide it."""


@pytest.fixture(autouse=True)
def _isolated(monkeypatch, tmp_path_factory):
    """As test_mt's _no_model_downloads (no download, this test's own lock files and handed-on model, memory enough for
    a 7B model live), and personal use with NLLB as the translator unless the test says otherwise."""
    monkeypatch.setattr(mt, "BUSINESS", False)
    monkeypatch.setattr(mt, "TRANSLATOR", "nllb")
    monkeypatch.setattr(mt, "EVENTS", False)
    monkeypatch.setattr(mt, "OUT", None)
    monkeypatch.setattr(mt, "model_present", lambda repo: True)
    monkeypatch.setattr(mt, "hy_present", lambda: True)
    monkeypatch.setattr(mt, "fetch_hy", lambda stage=True, refetch=True: {})
    monkeypatch.setattr(mt, "_NLLB_FAILED", [])
    monkeypatch.setattr(mt, "_thread_stream", lambda: None)
    monkeypatch.setattr(mt, "LOCK_DIR", str(tmp_path_factory.mktemp("locks")))
    slot, want = mt.FileLock("llm.lock"), mt.FileLock("llm-want.lock")
    monkeypatch.setattr(mt, "_SLOT", slot)
    monkeypatch.setattr(mt, "_WANT", want)
    monkeypatch.setattr(mt, "_LIVE_MODEL", {})
    monkeypatch.setattr(mt, "_HY_FILES_CHECKED", {})
    monkeypatch.setattr(mt, "total_memory", lambda: 64 * 2**30)
    monkeypatch.delenv("MT_CONTROL", raising=False)
    yield
    slot.free()
    want.free()


@pytest.fixture
def nllb(monkeypatch):
    """Every way to NLLB-200 replaced by a stand-in that records the attempt and raises NLLBTouched: its loaders
    (get_nllb, _load_nllb), CTranslate2, a fetch of its repository (fetch_model) and huggingface_hub's download of it.
    A fetch of another model is only recorded. -> .touched (NLLB attempts), .fetched (other repositories fetched)."""
    seen = SimpleNamespace(touched=[], fetched=[])

    def refused(what):
        def stand_in(*a, **k):
            seen.touched.append(what)
            raise NLLBTouched(what)
        return stand_in

    def fetch_model(repo, size, stage=True):
        if repo == mt.NLLB:
            refused("fetch_model(NLLB)")()
        seen.fetched.append(repo)

    def snapshot_download(repo, *a, **k):
        if repo == mt.NLLB:
            refused("snapshot_download(NLLB)")()
        raise FileNotFoundError(repo)
    monkeypatch.setattr(mt, "get_nllb", refused("get_nllb"))
    monkeypatch.setattr(mt, "_load_nllb", refused("_load_nllb"))
    monkeypatch.setattr(mt, "import_ctranslate2", refused("ctranslate2"))
    monkeypatch.setattr(mt, "fetch_model", fetch_model)
    monkeypatch.setitem(sys.modules, "huggingface_hub", SimpleNamespace(snapshot_download=snapshot_download))
    # NLLB's tokenizer (its tokenizer.json, read from the cache): installed or not here, reading it is an attempt.
    monkeypatch.setitem(sys.modules, "tokenizers",
                        SimpleNamespace(Tokenizer=SimpleNamespace(from_file=refused("tokenizers.Tokenizer.from_file"))))
    return seen


def _files(tmp_path):
    (tmp_path / "a.txt").write_text("[00:00:01] [ru] привет\n", encoding="utf-8")
    for name in ("a.wav", "m.wav", "s.wav"):
        (tmp_path / name).write_bytes(b"")


def _argv(command, tmp_path, *extra):
    return ["mt.py", *[part.format(tmp=tmp_path) for part in COMMANDS[command]], *extra]


def _work(monkeypatch, tmp_path):
    """The long work of every command replaced by a stand-in that records that it began. -> the list of what began."""
    began = []
    for name in ("preflight", "resolve_device", "record", "follow", "transcribe", "transcribe_call", "show", "translate",
                 "write_outputs", "get_engine"):
        monkeypatch.setattr(mt, name, lambda *a, _name=name, **k: began.append(_name))
    monkeypatch.setattr(mt, "_dir", lambda id_: tmp_path)
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    return began


def _line(t, lang, text):
    return {"t": float(t), "lang": lang, "conf": 1.0, "text": text}


def _squeezed(text):
    return "".join(text.split())                    # argparse wraps help lines (also after a hyphen: CC-BY-\nNC)


# ---------- the switch ----------
def test_the_switch_reads_mt_business_and_the_business_option_of_every_command_that_can_translate(monkeypatch, tmp_path, capsys):
    assert [mt._business_env(v) for v in (None, "", "0", " 0 ", "1", " 1")] == [False, False, False, False, True, True]
    assert capsys.readouterr().err == ""
    assert mt._business_env("true") is True, "a mistyped switch counts as on: NLLB must not run by a typo"
    assert "MT_BUSINESS='true' is not 1 or 0: taken as business use (only 0, empty or unset is personal use)" in capsys.readouterr().err
    _files(tmp_path)
    seen = []
    monkeypatch.setattr(mt, "run", lambda a: seen.append((a.cmd, mt.business_use())))
    commands = [c for c in COMMANDS if c != "record-then-transcribe"] + ["prepare"]
    for command in commands:
        for flag in ([], ["--business"]):
            monkeypatch.setattr(mt, "BUSINESS", False)
            argv = ["mt.py", "prepare"] if command == "prepare" else _argv(command, tmp_path)
            if command == "translate":
                argv += ["--to", "English"]
            monkeypatch.setattr(sys, "argv", argv + flag)
            mt.main()
    assert seen == [(c, flag) for c in commands for flag in (False, True)], "--business turns business use on for the run"
    for command in commands:
        monkeypatch.setattr(sys, "argv", ["mt.py", command, "--help"])
        with pytest.raises(SystemExit) as e:
            mt.main()
        out = _squeezed(capsys.readouterr().out)
        assert e.value.code == 0 and "--business" in out and _squeezed(BUSINESS_HELP) in out, command
        if command != "prepare":
            assert _squeezed("nllb (default; 1.4 GB, about 200 languages, CPU; non-commercial licence, refused in business "
                             "use)") in out and _squeezed("or in business use stay untranslated, with a note") in out
    for command in ("list", "devices"):                                       # they translate and fetch nothing
        monkeypatch.setattr(sys, "argv", ["mt.py", command, "--business"])
        with pytest.raises(SystemExit) as e:
            mt.main()
        assert e.value.code == 2
    capsys.readouterr()


def test_mt_business_1_in_the_environment_refuses_offline_nllb_in_a_fresh_process(tmp_path):
    """The variable read at start, end to end in a process of its own (nothing stubbed): MT_BUSINESS=1 refuses before
    any file is read or written; MT_BUSINESS=0 is personal use as before (an English line into English needs no model)."""
    src = tmp_path / "a.txt"
    src.write_text("[00:00:01] [en] hello\n", encoding="utf-8")
    env = {k: v for k, v in os.environ.items() if not k.startswith("MT_")}
    env.update(MT_HOME=str(tmp_path / "data"), HF_HUB_OFFLINE="1", PYTHONIOENCODING="utf-8")
    argv = [sys.executable, str(Path(mt.__file__)), "translate", str(src), "--to", "English", "--offline"]
    for value in ("1", "true"):
        done = subprocess.run(argv, env={**env, "MT_BUSINESS": value}, capture_output=True, text=True, timeout=120)
        assert done.returncode == 2 and done.stderr.splitlines()[-1] == REFUSAL, (value, done.stderr)
        assert not (tmp_path / "a.English.txt").exists(), "nothing was written"
    done = subprocess.run(argv, env={**env, "MT_BUSINESS": "0"}, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0 and "error" not in done.stderr, done.stderr
    assert (tmp_path / "a.English.txt").read_text(encoding="utf-8") == "[00:00:01] [en] hello\n"


# ---------- a. NLLB as the translator: refused before any work ----------
@pytest.mark.parametrize("how", ["--business", "MT_BUSINESS=1", "--business --translator nllb"])
@pytest.mark.parametrize("command", list(COMMANDS))
def test_offline_translation_by_nllb_is_refused_before_any_work_with_exit_code_2(monkeypatch, tmp_path, capsys, nllb, command, how):
    _files(tmp_path)
    began = _work(monkeypatch, tmp_path)
    extra = ["--to", "English", "--offline"] + (how.split() if how.startswith("--") else [])
    monkeypatch.setattr(mt, "BUSINESS", how == "MT_BUSINESS=1")
    monkeypatch.setattr(sys, "argv", _argv(command, tmp_path, *extra))
    with pytest.raises(SystemExit) as e:
        mt.main()
    assert e.value.code == 2
    assert capsys.readouterr().err.splitlines() == [REFUSAL], "the refusal, word for word, and nothing else"
    assert began == [] and nllb.touched == [], "nothing began: no recording, no decoding, no download"
    assert mt.TRANSLATOR == "nllb"
    # The same command in personal use goes on to its work, as before.
    monkeypatch.setattr(mt, "BUSINESS", False)
    monkeypatch.setattr(sys, "argv", _argv(command, tmp_path, "--to", "English", "--offline"))
    try:
        mt.main()
    except (Exception, SystemExit):                  # the stand-ins return nothing a later step can use
        pass
    assert began, "personal use: the work began"


# ---------- c. TranslateGemma or Hy-MT3 that cannot run here: refused, not replaced by NLLB ----------
@pytest.mark.parametrize("silicon", [False, True])
@pytest.mark.parametrize("translator,label", [("hy", "Hy-MT3"), ("gemma", "TranslateGemma")])
def test_hy_or_gemma_that_cannot_run_here_is_refused_instead_of_nllb_taking_over(monkeypatch, tmp_path, capsys, nllb,
                                                                                    translator, label, silicon):
    _files(tmp_path)
    began = _work(monkeypatch, tmp_path)
    monkeypatch.setattr(mt, "mlx_lm_available", lambda: False)
    monkeypatch.setattr(mt, "apple_silicon", lambda: silicon)
    monkeypatch.setattr(sys, "argv", _argv("transcribe", tmp_path, "--to", "English", "--offline", "--translator",
                                           translator, "--business"))
    with pytest.raises(SystemExit) as e:
        mt.main()
    what = ("the mlx-lm package is missing: pip install -r requirements-mlx.txt, or in the app Set Up Speech Engine Again… "
            "if its Apple-GPU step failed") if silicon else "it runs on Apple silicon only"
    assert e.value.code == 2
    assert capsys.readouterr().err.splitlines() == [
        f"error: {label} is not available here ({what}), and {NOT_USED}. Translate with Claude (leave out --offline)."]
    assert mt.TRANSLATOR == translator, "not switched to NLLB (personal use does that, with a note)"
    assert began == [] and nllb.touched == []


# ---------- b. a whole target the model cannot produce: refused before any work ----------
@pytest.mark.parametrize("translator,targets,expected", [
    ("hy", ["Yoruba"], f"error: Hy-MT3 does not support Yoruba, and {NOT_USED}. Translate into it with Claude (leave out "
                       "--offline)."),
    ("hy", ["English", "Zulu"], f"error: Hy-MT3 does not support Zulu, and {NOT_USED}. Translate into it with Claude "
                                "(leave out --offline) or with --translator gemma."),
    ("gemma", ["Afrikaans", "Yoruba"], f"error: TranslateGemma was not evaluated on Afrikaans, Yoruba, and {NOT_USED}. "
                                       "Translate into them with Claude (leave out --offline)."),
    ("gemma", ["Khmer"], f"error: TranslateGemma was not evaluated on Khmer, and {NOT_USED}. Translate into it with Claude "
                         "(leave out --offline) or with --translator hy."),
])
def test_a_target_the_model_cannot_produce_is_refused_before_any_work(monkeypatch, tmp_path, capsys, nllb, translator,
                                                                        targets, expected):
    _files(tmp_path)
    began = _work(monkeypatch, tmp_path)
    monkeypatch.setattr(mt, "mlx_lm_available", lambda: True)
    to = [arg for t in targets for arg in ("--to", t)]
    monkeypatch.setattr(sys, "argv", _argv("transcribe", tmp_path, *to, "--offline", "--translator", translator, "--business"))
    with pytest.raises(SystemExit) as e:
        mt.main()
    assert e.value.code == 2 and capsys.readouterr().err.splitlines() == [expected]
    assert began == [] and nllb.touched == []


@pytest.mark.parametrize("translator, target", [("gemma", "Flemish"), ("hy", "Castilian")])
def test_in_business_use_a_name_only_the_model_knows_is_taken(monkeypatch, capsys, nllb, translator, target):
    """The model's own table decides each target in business use: a name it knows that NLLB's table lacks (TranslateGemma's
    and Hy-MT3's Dutch "Flemish", Spanish "Castilian") is taken; personal use refuses it as before (NLLB's table)."""
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setattr(mt, "TRANSLATOR", translator)
    monkeypatch.setattr(mt, "mlx_lm_available", lambda: True)
    monkeypatch.setattr(mt, "apple_silicon", lambda: True)
    mt._need_key([target], True)
    assert capsys.readouterr().err == "" and nllb.touched == []
    monkeypatch.setattr(mt, "BUSINESS", False)
    with pytest.raises(SystemExit) as e:
        mt._need_key([target], True)
    assert f"Offline translation does not know {target!r}" in str(e.value.code)


@pytest.mark.parametrize("target", ["Latin", "Klingon", "Englsh"])
def test_in_business_use_a_name_no_offline_translator_knows_stops_as_in_personal_use(monkeypatch, nllb, target):
    """A name neither the model nor NLLB-200 knows (Latin, which only Claude translates; a typo) is not a business-use
    matter: it stops with the personal-use message, without the advice of an NLLB code and without NLLB's licence."""
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    monkeypatch.setattr(mt, "mlx_lm_available", lambda: True)
    monkeypatch.setattr(mt, "apple_silicon", lambda: True)
    with pytest.raises(SystemExit) as e:
        mt._need_key(["English", target], True)
    assert e.value.code == (f"Offline translation does not know {target!r}. Use a name or code such as English, ru or "
                            "Brazilian Portuguese. Nothing was started.")
    assert nllb.touched == []


def test_a_raw_nllb_code_target_is_judged_by_the_model_without_reading_nllbs_tokenizer(monkeypatch, capsys, nllb):
    """In personal use a code such as aka_Latn is checked against NLLB's cached tokenizer.json; in business use the
    model's own languages decide and NLLB's files are not opened."""
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    monkeypatch.setattr(mt, "mlx_lm_available", lambda: True)
    monkeypatch.setattr(mt, "apple_silicon", lambda: True)
    with pytest.raises(SystemExit) as e:
        mt._need_key(["aka_Latn"], True)
    assert e.value.code == 2 and nllb.touched == []
    assert capsys.readouterr().err.startswith("error: Hy-MT3 does not support aka_Latn")
    monkeypatch.setattr(mt, "BUSINESS", False)
    with pytest.raises(NLLBTouched):                 # the probe itself: personal use does read it
        mt._need_key(["aka_Latn"], True)
    assert nllb.touched == ["snapshot_download(NLLB)"]


# ---------- b. lines in a language the model lacks: kept in the original, with a note ----------
def test_hy_keeps_the_lines_of_languages_it_lacks_in_the_original_and_says_which_and_why(monkeypatch, capsys, nllb):
    tok, calls, _ = _fake_hy(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    doc = {"lines": [_line(0, "ru", "Привет"), _line(1, "yo", "bawo ni"), {"t": 2.0, "note": "a note"},
                     _line(3, "bs", "zdravo"), _line(4, "en", "Hello"), _line(5, "yo", "e kaaro")], "translations": {}}
    out = mt.translate(doc, "English", offline=True)
    assert out == ["<English>Привет", "bawo ni", None, "zdravo", "Hello", "e kaaro"]
    assert [c["text"] for c in calls] == ["Привет"] and nllb.touched == []
    assert capsys.readouterr().err.splitlines() == [
        "Translated 1 line(s) into English with Hy-MT3; 1 already in English; 3 line(s) in a language Hy-MT3 does not "
        "support (Yoruba, Bosnian) are kept in the original: NLLB-200 is not used in business use"]
    assert doc["translations"] == {f"en [{mt.HY}] business": out}
    only_outside = {"lines": [_line(0, "yo", "bawo ni"), _line(1, "yo", "o dabo")], "translations": {}}
    assert mt.translate(only_outside, "English", offline=True) == ["bawo ni", "o dabo"]
    assert capsys.readouterr().err.splitlines() == [
        "None of the 2 line(s) is in one of Hy-MT3's languages (Yoruba): they are kept in the original, as NLLB-200 is not "
        "used in business use"]
    untagged = {"lines": [{"t": None, "lang": None, "conf": 1.0, "text": "plain"}, _line(1, "ru", "да")], "translations": {}}
    assert mt.translate(untagged, "English", offline=True) == ["plain", "<English>да"]
    assert "1 line(s) in a language Hy-MT3 does not support (untagged: give the language with --from) are kept in the " \
           "original" in capsys.readouterr().err
    assert nllb.touched == []


def test_gemma_keeps_the_lines_of_languages_it_lacks_in_the_original_and_says_which_and_why(monkeypatch, capsys, nllb):
    tok, calls = _fake_gemma(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    doc = {"lines": [_line(0, "ru", "Привет"), _line(1, "km", "khmer words"), _line(2, "en", "Hello")], "translations": {}}
    assert mt.translate(doc, "English", offline=True) == ["<en>Привет", "khmer words", "Hello"]
    assert capsys.readouterr().err.splitlines() == [
        "Translated 1 line(s) into English with TranslateGemma; 1 already in English; 1 line(s) in a language TranslateGemma "
        "was not evaluated on (Khmer) are kept in the original: NLLB-200 is not used in business use"]
    assert nllb.touched == []


def test_what_nllb_made_before_is_not_reused_in_business_use(monkeypatch, capsys, nllb):
    """A personal-use translation by Hy-MT3 may hold NLLB's lines (cached, or translated live): business use makes its
    own and keeps those lines in the original; the personal one stays for personal use."""
    tok, calls, _ = _fake_hy(monkeypatch)
    yo = dict(_line(1, "yo", "bawo ni"), tr={"English": "how are you (NLLB)"}, tr_of="bawo ni", tr_by={"English": mt.NLLB},
              tr_offline=True)
    lines = [_line(0, "ru", "Привет"), yo]
    personal = ["Hello (cached)", "how are you (NLLB)"]
    doc = {"lines": lines, "translations": {f"en [{mt.HY}]": personal}}
    assert mt.translate(doc, "English", offline=True) == personal, "personal use: the cache as before"
    assert mt.translated_live(lines, "English", True) == {1: "how are you (NLLB)"}
    monkeypatch.setattr(mt, "BUSINESS", True)
    assert mt.translated_live(lines, "English", True) == {}, "NLLB's live line is not reused"
    assert mt.line_translator("yo", "English", True) is None and mt.line_translator("ru", "English", True) == mt.HY
    out = mt.translate(doc, "English", offline=True)
    assert out == ["<English>Привет", "bawo ni"]
    assert doc["translations"] == {f"en [{mt.HY}]": personal, f"en [{mt.HY}] business": out}
    assert nllb.touched == []
    capsys.readouterr()


def test_without_nllb_translations_keeps_the_others_and_only_acts_in_business_use(monkeypatch):
    """What NLLB-200 made is told by tr_by, or before 1.10.0 by tr_offline alone (then every tr of the line is NLLB's)."""
    both = {"t": 1.0, "lang": "ru", "text": "как дела", "tr": {"German": "N", "French": "C"}, "tr_of": "как дела",
            "tr_by": {"German": mt.NLLB, "French": "claude"}}
    old = {"t": 2.0, "lang": "ru", "text": "пока", "tr": {"German": "N2"}, "tr_of": "пока", "tr_offline": True}
    mixed_old = {"t": 3.0, "lang": "ru", "text": "да", "tr": {"German": "N3", "English": "H"}, "tr_of": "да",
                 "tr_offline": True, "tr_by": {"English": mt.HY}}
    plain, note = {"t": 4.0, "lang": "en", "text": "hi"}, {"t": 5.0, "note": "a note"}
    lines = [both, old, mixed_old, plain, note]
    assert mt.without_nllb_translations(lines) is lines, "personal use: the lines as they are"
    monkeypatch.setattr(mt, "BUSINESS", True)
    assert mt.without_nllb_translations(lines) == [
        {"t": 1.0, "lang": "ru", "text": "как дела", "tr": {"French": "C"}, "tr_by": {"French": "claude"}, "tr_of": "как дела"},
        {"t": 2.0, "lang": "ru", "text": "пока"},
        {"t": 3.0, "lang": "ru", "text": "да", "tr": {"English": "H"}, "tr_by": {"English": mt.HY}, "tr_of": "да"},
        plain, note]
    assert both["tr"] == {"German": "N", "French": "C"}, "the caller's lines are not changed"


@pytest.mark.parametrize("by, nllb_made_it", [
    (mt.NLLB, True), (OTHER_NLLB, True), ("facebook/NLLB-200-3.3B", True),            # any case
    ("~/models/nllb-200-distilled-600M-ct2-int8", True),                              # a local folder of it
    ("claude", False), (mt.HY, False), (mt.GEMMA, False), ("hy", False), ("", False), (None, False)])
def test_made_by_nllb_tells_nllb_200_by_its_name_not_by_this_runs_copy(by, nllb_made_it):
    assert mt.made_by_nllb(by) is nllb_made_it


def test_made_by_nllb_also_takes_this_runs_mt_nllb_model_without_nllb_in_its_name(monkeypatch):
    """MT_NLLB_MODEL naming a folder without "nllb" in its path: it is still this run's NLLB-200, as before 1.17.1."""
    monkeypatch.setattr(mt, "NLLB", "~/models/translator-ct2")
    assert mt.made_by_nllb("~/models/translator-ct2") and not mt.made_by_nllb("~/models/other-ct2")


def test_a_live_line_by_another_copy_of_nllb_is_made_again_and_never_reused_in_business_use(monkeypatch):
    """translated_live reuses a line only when the final pass would use the same model: another copy of NLLB-200 is not
    this run's, so its line is made again in personal use; in business use no NLLB-200 line is reused, whichever copy."""
    copy = dict(_line(1, "yo", "bawo ni"), tr={"English": "how are you (600M)"}, tr_of="bawo ni",
                tr_by={"English": OTHER_NLLB}, tr_offline=True)
    same = dict(_line(2, "yo", "o dabo"), tr={"English": "goodbye (1.3B)"}, tr_of="o dabo", tr_by={"English": mt.NLLB},
                tr_offline=True)
    assert mt.translated_live([copy, same], "English", True) == {1: "goodbye (1.3B)"}, "personal use, NLLB translating"
    _fake_hy(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    ru = dict(_line(0, "ru", "как дела"), tr={"English": "how are you (600M)"}, tr_of="как дела",
              tr_by={"English": OTHER_NLLB}, tr_offline=True)                      # a line Hy-MT3 would translate now
    assert mt.translated_live([copy, same, ru], "English", True) == {}


@NLLB_COPIES
def test_a_personal_use_checkpoint_continued_in_business_use_brings_no_nllb_text(monkeypatch, tmp_path, nllb, by):
    """Codex's finding on 1.15.0: an unfinished recording goes on from its checkpoint, whose finished chunks a live run of
    personal use translated with NLLB-200. Continued in business use (no target needed), those translations are neither
    sent to the window (@@LINE) nor kept in the lines; Claude's stay. In personal use they stay as before. 1.17.1: also
    when that run's MT_NLLB_MODEL named another copy of NLLB-200 than this run's."""
    _three_chunks(monkeypatch, ["one", "two", "three"])
    mt.transcribe_lines(tmp_path / "x.wav", "en", checkpoint=tmp_path)        # writes the checkpoint of three chunks
    log = tmp_path / "partial.jsonl"
    records = [json.loads(raw) for raw in log.read_text(encoding="utf-8").splitlines()]
    for rec in records:                                                          # as a live personal-use run left them
        for line in rec["lines"]:
            if "text" in line:
                line.update(tr={"German": line["text"] + " (NLLB)", "French": line["text"] + " (Claude)"},
                            tr_by={"German": _copy(by), "French": "claude"}, tr_of=line["text"])
    log.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in records), encoding="utf-8")
    events = _Events()
    monkeypatch.setattr(mt, "ev", events)
    monkeypatch.setattr(mt, "EVENTS", True)
    monkeypatch.setattr(mt, "BUSINESS", True)
    lines = mt.transcribe_lines(tmp_path / "x.wav", "en", checkpoint=tmp_path)
    sent = [line for _, line in events.lines()]
    assert sent and all("German" not in (l.get("tr") or {}) for l in sent), "no NLLB text in the window"
    assert [l["tr"] for l in sent] == [{"French": "one (Claude)"}, {"French": "two (Claude)"}, {"French": "three (Claude)"}]
    assert [l["tr"] for l in lines] == [{"French": "one (Claude)"}, {"French": "two (Claude)"}, {"French": "three (Claude)"}]
    assert nllb.touched == []
    monkeypatch.setattr(mt, "BUSINESS", False)
    events.items.clear()
    lines = mt.transcribe_lines(tmp_path / "x.wav", "en", checkpoint=tmp_path)
    assert lines[0]["tr"] == {"German": "one (NLLB)", "French": "one (Claude)"}, "personal use: as before"


@NLLB_COPIES
def test_the_window_is_not_sent_what_nllb_made_before_in_business_use(monkeypatch, tmp_path, capsys, nllb, by):
    """write_outputs shows each translation beside its line (@@LINE) with the live ones of earlier targets: in business
    use without NLLB's (whichever copy of NLLB-200 made them), in personal use with them."""
    _fake_hy(monkeypatch)
    # Recorded live in personal use with German by NLLB and French by Claude; now translated into English by Hy-MT3.
    ru = dict(_line(1, "ru", "как дела"), tr={"German": "wie geht's (NLLB)", "French": "ça va (Claude)"},
              tr_of="как дела", tr_by={"German": _copy(by), "French": "claude"})
    events = _Events()
    monkeypatch.setattr(mt, "ev", events)
    monkeypatch.setattr(mt, "EVENTS", True)
    for business, expected in ((True, {"French": "ça va (Claude)", "English": "<English>как дела"}),
                               (False, {"German": "wie geht's (NLLB)", "French": "ça va (Claude)",
                                        "English": "<English>как дела"})):
        events.items.clear()
        monkeypatch.setattr(mt, "BUSINESS", business)
        doc = {"lines": [_line(0, "ru", "Привет"), dict(ru)], "translations": {}}
        mt.write_outputs(doc, tmp_path / str(business), "m", ["English"], offline=True)
        sent = [line for _, line in events.lines() if line["text"] == "как дела"]
        assert sent and sent[-1]["tr"] == expected, business
    assert nllb.touched == []
    capsys.readouterr()


# ---------- d. live: no NLLB job ----------
def test_live_translation_queues_no_nllb_job_in_business_use_and_a_load_failure_does_not_bring_one(monkeypatch, capsys, nllb):
    tok, calls, _ = _fake_hy(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    events = _Events()
    monkeypatch.setattr(mt, "ev", events)
    monkeypatch.setattr(mt, "EVENTS", True)
    worker = mt.LiveWorker([], targets=["English"], offline=True)
    tr = worker.translator
    assert tr.use_llm and not tr.off
    tr.model, tr.tok, tr.ready, tr.state = "model", tok, True, "ready"         # Hy-MT3 loaded (as _load_one leaves it)
    tr.models_here.set()
    tr.prepared.set()
    lines = [_line(0, "ru", "Привет"), _line(1, "yo", "bawo ni"), _line(2, "en", "Hello")]
    worker.translate(lines)
    assert [job.kind for job in tr.queue] == ["llm"], "one Hy-MT3 job; none for NLLB"
    assert lines[2]["tr"] == {"English": "Hello"}, "already in English: at once"
    _drain_translator(worker)
    assert lines[0]["tr"] == {"English": "<English>Привет"} and lines[0]["tr_by"] == {"English": mt.HY}
    assert "tr" not in lines[1] and "tr_by" not in lines[1]
    skipped = [l for _, l in events.lines() if l.get("tr_skip")]
    assert [(l["text"], l["tr_skip"]) for l in skipped] == [("bawo ni", ["English"])]
    assert [(s["reason"], s["lines"], s["total"]) for _, _, s in events.stats("trskip")] == [("business", 1, 0)], \
        "a line kept in the original is not counted as left for the end"
    assert ("The lines Hy-MT3 does not cover are not translated, live or at the end: NLLB-200 is not used in business use"
            in capsys.readouterr().err)
    tr.fail_load(OSError("not enough memory"))                                 # c. a failure that shows only now
    more = [_line(3, "bs", "zdravo"), _line(4, "ru", "Пока")]
    worker.translate(more)
    _drain_translator(worker)
    assert tr.queue == [] and tr.current is None and not any("tr" in l for l in more), "left to the final pass"
    assert nllb.touched == [] and [c["text"] for c in calls] == ["Привет"]


def test_the_one_shot_live_path_leaves_lines_the_model_lacks_without_nllb(monkeypatch, nllb):
    """translate_live / translate_texts (the 1.12.0 path, still the reference of the live text)."""
    tok, calls, _ = _fake_hy(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    lines = [_line(0, "ru", "Привет"), _line(1, "yo", "bawo ni")]
    mt.translate_live(lines, ["English"], offline=True)
    assert lines[0]["tr"] == {"English": "<English>Привет"} and lines[0]["tr_by"] == {"English": mt.HY}
    assert "tr" not in lines[1] and "tr_by" not in lines[1]
    assert nllb.touched == [] and mt._NLLB_FAILED == []


# ---------- c. a low-memory Mac during a recording: the live translation is left to the end, never NLLB ----------
def test_a_low_memory_mac_leaves_the_live_translation_to_the_end_instead_of_giving_it_to_nllb(monkeypatch, capsys, nllb):
    tok, calls, _ = _fake_hy(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setattr(mt, "total_memory", lambda: 8 * 2**30)
    events = _Events()
    monkeypatch.setattr(mt, "ev", events)
    monkeypatch.setattr(mt, "EVENTS", True)
    worker = mt.LiveWorker([], targets=["English"], offline=True)
    worker.translator.start(SimpleNamespace(name="fake"))
    assert worker.translator.prepared.wait(5) and worker.translator.models_here.is_set()
    lines = [_line(0, "ru", "Привет"), _line(1, "yo", "bawo ni")]
    worker.translate(lines)
    _drain_translator(worker)
    assert nllb.touched == [] and calls == [], "neither NLLB nor Hy-MT3 ran live"
    assert worker.translation_off and worker.translator.queue == [] and not any("tr" in l for l in lines)
    assert ("On this 8 GB Mac the live translation is off: NLLB-200, which translates live on a Mac this small, is not used "
            "in business use; Hy-MT3 translates at the end") in capsys.readouterr().err
    model = [s for _, _, s in events.stats("model")]
    assert model and model[0]["state"] == "off" and all(s["state"] != "nllb" and s["name"] == mt.HY for s in model)
    worker.translator.halt()
    out = mt.translate({"lines": lines, "translations": {}}, "English", offline=True)    # the final pass: Hy-MT3
    assert out == ["<English>Привет", "bawo ni"] and nllb.touched == []


# ---------- e. no step fetches NLLB ----------
def test_no_step_fetches_nllb_in_business_use(monkeypatch, capsys, nllb):
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    assert mt.translation_models(["English"], True) == [(mt.HY, "about 4.2 GB")]
    monkeypatch.setattr(mt, "TRANSLATOR", "nllb")
    assert mt.translation_models(["English"], True) == []
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    mt.preflight(0, 1, ["English"])                                           # a processing job fetches before it starts
    assert nllb.fetched == [mt.HY]
    worker = mt.LiveWorker([], targets=["English"], offline=True)             # a recording's live worker, beside the work
    worker.fetch_models()
    assert nllb.fetched == [mt.HY, mt.HY] and not worker.translation_off
    monkeypatch.setattr(mt, "total_memory", lambda: 8 * 2**30)
    mt.preflight(0, 1, ["English"], fetch=False)
    err = capsys.readouterr().err
    assert "with less than 12 GB the Mac may slow down" in err and "--translator nllb" not in err, "NLLB not offered"
    for name, value in (("ensure_ffmpeg", True), ("ensure_diarization_models", None), ("get_model", None),
                        ("engine_name", "ct2")):
        monkeypatch.setattr(mt, name, lambda *a, _v=value, **k: _v)
    monkeypatch.setattr(sys, "argv", ["mt.py", "prepare", "--business"])
    mt.main()                                                                 # the setup step: no translation model at all
    assert capsys.readouterr().out.splitlines()[-1] == "ready"
    assert nllb.touched == [] and nllb.fetched == [mt.HY, mt.HY]


def test_the_last_guard_stops_every_load_and_fetch_of_nllb_in_business_use(monkeypatch):
    """The paths above never reach NLLB's loader in business use; should one be missed, the loader raises instead of
    running NLLB (BusinessUseError, with the refusal's text). In personal use the same calls go on to CTranslate2."""
    reached = []

    def ctranslate2():
        reached.append("ctranslate2")
        raise NLLBTouched("ctranslate2")
    monkeypatch.setattr(mt, "import_ctranslate2", ctranslate2)
    monkeypatch.setattr(mt, "release_engine", lambda: reached.append("release_engine"))
    monkeypatch.setattr(mt, "model_present", lambda repo: reached.append(("model_present", repo)) or False)
    monkeypatch.setattr(mt, "BUSINESS", True)
    mt._load_nllb.cache_clear()
    try:
        for call in (mt.get_nllb, lambda: mt.get_nllb(keep_engine=True), mt._load_nllb,
                     lambda: mt.fetch_model(mt.NLLB, "about 1.4 GB"), lambda: mt.fetch_model(mt.NLLB, "x", stage=False)):
            with pytest.raises(mt.BusinessUseError) as e:
                call()
            assert str(e.value) == REFUSAL[len("error: "):]
        assert reached == [], "raised before anything was let go, downloaded or loaded"
        monkeypatch.setattr(mt, "BUSINESS", False)
        with pytest.raises(NLLBTouched):
            mt.get_nllb()
        assert reached == ["release_engine", "ctranslate2"], "personal use: on to CTranslate2 as before"
    finally:
        mt._load_nllb.cache_clear()


# ---------- f. Claude and the transcription are unchanged ----------
def test_in_business_use_only_nllb_is_refused_claude_and_the_transcription_run_as_before(monkeypatch, tmp_path, capsys, nllb):
    monkeypatch.setattr(mt, "BUSINESS", True)
    monkeypatch.setitem(sys.modules, "anthropic", SimpleNamespace(Anthropic=FakeAnthropic))
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-ant-test")
    doc = mt.parse_transcript("[00:00:01] [yo] bawo ni\n[00:00:02] [ru] привет\n")
    assert mt.translate(doc, "English") == ["T0", "T1"], "Claude takes every line, Yoruba too"
    src = tmp_path / "a.txt"
    src.write_text("[00:00:01] [yo] bawo ni\n", encoding="utf-8")
    monkeypatch.setattr(sys, "argv", ["mt.py", "translate", str(src), "--to", "English", "--business"])
    mt.main()
    assert (tmp_path / "a.English.txt").read_text(encoding="utf-8") == "[00:00:01] [yo] T0\n"
    monkeypatch.setattr(mt, "DATA", tmp_path / "data")
    transcribed = []
    monkeypatch.setattr(mt, "preflight", lambda *a, **k: None)
    monkeypatch.setattr(mt, "transcribe", lambda src, d, *a, **k: transcribed.append(src) or mt.parse_transcript("[00:00:01] [yo] x\n"))
    (tmp_path / "talk.wav").write_bytes(b"")
    monkeypatch.setattr(sys, "argv", ["mt.py", "transcribe", str(tmp_path / "talk.wav"), "--business"])
    mt.main()
    assert transcribed == [tmp_path / "talk.wav"] and (tmp_path / "talk.transcript.txt").exists()
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    mt._need_key(["English"], offline=False)                                  # --translator matters only offline
    monkeypatch.setattr(mt, "TRANSLATOR", "nllb")
    with pytest.raises(SystemExit) as e:                                      # only the offline NLLB translation is refused
        mt._need_key(["English"], offline=True)
    assert e.value.code == 2 and capsys.readouterr().err.splitlines()[-1] == REFUSAL
    assert nllb.touched == []
