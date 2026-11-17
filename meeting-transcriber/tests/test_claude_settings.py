"""1.22.0: the Claude model and effort that translate. --claude-model (MT_CLAUDE_MODEL) names any model; the Mac app's menu
offers CLAUDE_MODELS. --claude-effort (MT_CLAUDE_EFFORT) sends output_config.effort, or nothing for the model's default;
at xhigh and max the request is streamed with room for CLAUDE_LONG_TOKENS. A translation is labelled with the model and
effort that made it (claude_by), so a live line or a cached translation is reused only when the same model at the same
effort made it; the default model at its default effort keeps the old label, "claude"."""
import re
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_business import COMMANDS, _argv, _files
from test_mt import _drain_translator
from test_mt import _no_model_downloads  # noqa: F401  (autouse: no download, no MLX stream switch, a slot of its own)

OLD_SDK = TypeError("Messages.create() got an unexpected keyword argument 'output_config'")


class Client:
    """A Claude client that records each request (("create" or "stream", its arguments)) and answers N|T<N> for each
    numbered line, after a thinking block (a model that thinks puts one first)."""

    def __init__(self, reply=None, error=None):
        self.messages = self
        self.calls = []
        self.reply, self.error = reply, error

    def _answer(self, kw):
        if self.error:
            raise self.error
        n = kw["messages"][0]["content"].split("\n\n", 1)[1].count("\n") + 1
        text = self.reply if self.reply is not None else "\n".join(f"{i}|T{i}" for i in range(n))
        return SimpleNamespace(stop_reason="end_turn", content=[SimpleNamespace(type="thinking", thinking="…"),
                                                                SimpleNamespace(type="text", text=text)])

    def create(self, **kw):
        self.calls.append(("create", kw))
        return self._answer(kw)

    def stream(self, **kw):
        self.calls.append(("stream", kw))
        msg = self._answer(kw)                       # an unknown keyword fails at the call, as in the SDK

        class Stream:
            def __enter__(self):
                return SimpleNamespace(get_final_message=lambda: msg)

            def __exit__(self, *exc):
                return False
        return Stream()


def _claude(monkeypatch, client, model=None, effort=""):
    monkeypatch.setitem(sys.modules, "anthropic", SimpleNamespace(Anthropic=lambda: client, APIConnectionError=ConnectionError))
    monkeypatch.setattr(mt, "CLAUDE", model or mt.CLAUDE_DEFAULT)
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", effort)
    return client


def spoken(*texts):
    return [{"t": float(k), "lang": "ru", "conf": 1.0, "text": t} for k, t in enumerate(texts)]


# ---------- the request ----------
def test_the_default_sends_the_default_model_and_no_effort_as_before(monkeypatch):
    client = _claude(monkeypatch, Client())
    assert mt.claude_translate(client, "English", ["раз", "два"]) == ({"0": "T0", "1": "T1"}, True)
    [(how, kw)] = client.calls
    assert how == "create" and kw["model"] == "claude-sonnet-5-5" and kw["max_tokens"] == 16000
    assert "output_config" not in kw, "the model's default effort: no effort is sent"


@pytest.mark.parametrize("effort", ["low", "medium", "high"])
def test_an_effort_up_to_high_is_sent_in_output_config_without_streaming(monkeypatch, effort):
    client = _claude(monkeypatch, Client(), model="claude-opus-5-6", effort=effort)
    assert mt.claude_translate(client, "English", ["раз"]) == ({"0": "T0"}, True)
    [(how, kw)] = client.calls
    assert (how, kw["model"], kw["max_tokens"], kw["output_config"]) == ("create", "claude-opus-5-6", 16000, {"effort": effort})


@pytest.mark.parametrize("effort", ["xhigh", "max"])
def test_xhigh_and_max_are_streamed_with_room_for_64000_tokens(monkeypatch, effort):
    client = _claude(monkeypatch, Client(), model="claude-fable-5-2", effort=effort)
    assert mt.claude_translate(client, "English", ["раз", "два"]) == ({"0": "T0", "1": "T1"}, True), \
        "the whole reply is read (get_final_message) and its text blocks parsed, past the thinking block"
    [(how, kw)] = client.calls
    assert (how, kw["model"], kw["max_tokens"], kw["output_config"]) == ("stream", "claude-fable-5-2", 64000, {"effort": effort})
    assert mt.CLAUDE_LONG_TOKENS == 64000 and mt.CLAUDE_LONG_EFFORTS == ("xhigh", "max")


def test_a_cut_off_streamed_reply_still_drops_its_last_line(monkeypatch):
    client = _claude(monkeypatch, Client(reply="0|T0\n1|T"), effort="max")
    client._answer = lambda kw, _a=client._answer: SimpleNamespace(**{**vars(_a(kw)), "stop_reason": "max_tokens"})
    assert mt.claude_translate(client, "English", ["раз", "два"]) == ({"0": "T0"}, False)


@pytest.mark.parametrize("effort", ["low", "max"])
def test_an_anthropic_package_too_old_for_an_effort_says_what_to_install(monkeypatch, effort):
    _claude(monkeypatch, Client(error=OLD_SDK), effort=effort)
    with pytest.raises(RuntimeError) as e:
        mt.claude_translate(Client(error=OLD_SDK), "English", ["раз"])
    assert f"too old to send an effort (--claude-effort {effort})" in str(e.value)
    assert 'pip install -U "anthropic>=0.78"' in str(e.value) and e.value.__cause__ is OLD_SDK


def test_another_type_error_is_not_taken_for_an_old_package(monkeypatch):
    other = TypeError("unsupported operand type(s)")
    client = _claude(monkeypatch, Client(error=other), effort="low")
    with pytest.raises(TypeError) as e:
        mt.claude_translate(client, "English", ["раз"])
    assert e.value is other


@pytest.mark.parametrize("effort", ["", "max"])
def test_a_network_failure_still_says_what_to_check(monkeypatch, effort):
    client = _claude(monkeypatch, Client(error=ConnectionError("Connection error.")), effort=effort)
    with pytest.raises(RuntimeError, match="cannot reach the Claude API"):
        mt.claude_translate(client, "English", ["раз"])


def test_the_requirements_ask_for_an_anthropic_package_that_sends_an_effort():
    """0.78.0 is the first release whose OutputConfigParam has `effort` and whose messages.create and messages.stream take
    output_config (anthropic-sdk-python, src/anthropic/types/output_config_param.py and resources/messages/messages.py)."""
    text = (Path(mt.__file__).parent / "requirements.txt").read_text(encoding="utf-8")
    assert re.search(r"^anthropic>=0\.78$", text, re.M)


# ---------- the effort setting ----------
@pytest.mark.parametrize("value, kept", [(None, ""), ("", ""), ("default", ""), (" Default ", ""), ("low", "low"),
                                         ("MAX", "max"), (" xhigh ", "xhigh"), ("medium", "medium"), ("high", "high")])
def test_an_effort_is_read_case_and_space_free(value, kept, capsys):
    assert mt.claude_effort(value) == kept
    assert capsys.readouterr().err == ""


def test_an_unknown_effort_is_the_models_default_with_a_warning(capsys):
    assert mt.claude_effort("extreme") == ""
    assert capsys.readouterr().err == ("MT_CLAUDE_EFFORT='extreme' is not an effort (low, medium, high, xhigh, max): the "
                                       "model's default is used\n")


# ---------- the label ----------
@pytest.mark.parametrize("model, effort, by", [
    ("claude-sonnet-5-5", "", "claude"),
    ("claude-sonnet-5-5", "high", "claude-sonnet-5-5 high"),
    ("claude-opus-5-6", "", "claude-opus-5-6"),
    ("claude-opus-5-6", "max", "claude-opus-5-6 max"),
])
def test_a_translation_is_labelled_with_its_model_and_effort(monkeypatch, model, effort, by):
    monkeypatch.setattr(mt, "CLAUDE", model)
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", effort)
    assert mt.claude_by() == by and mt.line_translator("ru", "English", False) == by
    assert mt.claude_label() == model + (f" {effort}" if effort else "")
    assert mt.line_translator("ru", "English", True) != by, "offline is another model"


def test_the_live_translation_labels_each_line_with_the_model_and_effort(monkeypatch):
    _claude(monkeypatch, Client(), model="claude-opus-5-6", effort="low")
    lines = spoken("раз", "два")
    mt.translate_live(lines, ["English"])
    assert [l["tr_by"] for l in lines] == [{"English": "claude-opus-5-6 low"}] * 2


def test_the_live_worker_labels_its_lines_the_same_way(monkeypatch):
    client = _claude(monkeypatch, Client(), model="claude-haiku-5-5", effort="max")
    lines = spoken("раз", "два")
    worker = mt.LiveWorker([], targets=["English"])
    worker.translate(lines)
    _drain_translator(worker)
    assert [l["tr"] for l in lines] == [{"English": "T0"}, {"English": "T1"}]
    assert [l["tr_by"] for l in lines] == [{"English": "claude-haiku-5-5 max"}] * 2
    assert [how for how, _ in client.calls] == ["stream"], "max effort live: streamed too"


# ---------- what is reused ----------
def _live(text, by):
    line = spoken(text)[0]
    line.update(tr={"English": f"live {text}"}, tr_of=text, tr_by={"English": by})
    return line


def test_a_live_line_is_reused_only_by_the_same_model_at_the_same_effort(monkeypatch):
    lines = [_live("раз", "claude"), _live("два", "claude-opus-5-6 max"), {"t": 2.0, "note": "a note"}]
    for model, effort, reused in [(mt.CLAUDE_DEFAULT, "", {0}), ("claude-opus-5-6", "max", {1}), ("claude-opus-5-6", "", set()),
                                  (mt.CLAUDE_DEFAULT, "high", set())]:
        monkeypatch.setattr(mt, "CLAUDE", model)
        monkeypatch.setattr(mt, "CLAUDE_EFFORT", effort)
        assert set(mt.translated_live(lines, "English", False)) == reused, (model, effort)


def test_a_line_from_before_tr_by_counts_as_the_default_models():
    line = spoken("раз")[0]
    line.update(tr={"English": "one"}, tr_of="раз")
    assert mt.tr_made_by(line, "English") == "claude"


def test_the_final_pass_translates_anew_what_another_model_made_live(monkeypatch, capsys):
    client = _claude(monkeypatch, Client(), model="claude-opus-5-6")
    doc = {"lines": [_live("раз", "claude"), spoken("два")[0]], "translations": {}}
    assert mt.translate(doc, "English") == ["T0", "T1"]
    assert len(client.calls) == 1 and client.calls[0][1]["messages"][0]["content"].endswith("\n\n0|раз\n1|два")
    assert "live and are reused" not in capsys.readouterr().err


def test_the_cache_key_names_the_model_and_effort_unless_they_are_the_defaults(monkeypatch):
    client = _claude(monkeypatch, Client())
    doc = {"lines": spoken("раз"), "translations": {}}
    assert mt.translate(doc, "English") == ["T0"] and list(doc["translations"]) == ["English"], "as before 1.22.0"
    doc["translations"]["English"] = ["cached by the default model"]
    monkeypatch.setattr(mt, "CLAUDE", "claude-opus-5-6")
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", "max")
    assert mt.translate(doc, "English") == ["T0"], "another model and effort translate anew"
    assert list(doc["translations"]) == ["English", "English [claude-opus-5-6 max]"]
    assert [how for how, _ in client.calls] == ["create", "stream"]
    assert mt.translate(doc, "English") == ["T0"] and len(client.calls) == 2, "and then reuse their own"
    monkeypatch.setattr(mt, "CLAUDE", mt.CLAUDE_DEFAULT)
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", "")
    assert mt.translate(doc, "English") == ["cached by the default model"] and len(client.calls) == 2


def test_telemetry_names_the_model_and_effort(monkeypatch):
    monkeypatch.setattr(mt, "CLAUDE", "claude-opus-5-5")
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", "xhigh")
    worker = mt.LiveWorker([], targets=["English"])
    assert worker.translator.model_name() == "claude-opus-5-5 xhigh"


# ---------- the command line ----------
def test_every_command_that_translates_takes_the_model_and_the_effort(monkeypatch, tmp_path, capsys):
    _files(tmp_path)
    seen = []
    monkeypatch.setattr(mt, "run", lambda a: seen.append((a.cmd, mt.CLAUDE, mt.CLAUDE_EFFORT)))
    commands = [c for c in COMMANDS if c != "record-then-transcribe"]
    for command in commands:
        for extra, want in [([], (mt.CLAUDE_DEFAULT, "")),
                            (["--claude-model", "claude-opus-5-6", "--claude-effort", "max"], ("claude-opus-5-6", "max")),
                            (["--claude-model", "claude-any-id-1", "--claude-effort", "default"], ("claude-any-id-1", ""))]:
            monkeypatch.setattr(mt, "CLAUDE", mt.CLAUDE_DEFAULT)
            monkeypatch.setattr(mt, "CLAUDE_EFFORT", "")
            argv = _argv(command, tmp_path) + (["--to", "English"] if command == "translate" else [])
            monkeypatch.setattr(sys, "argv", argv + extra)
            mt.main()
            assert seen[-1] == (seen[-1][0], *want), (command, extra)
    monkeypatch.setattr(mt, "CLAUDE_EFFORT", "low")
    monkeypatch.setattr(sys, "argv", _argv("show", tmp_path))
    mt.main()
    assert seen[-1][2] == "low", "no --claude-effort: MT_CLAUDE_EFFORT (read at start) stays"
    monkeypatch.setattr(sys, "argv", _argv("show", tmp_path, "--claude-effort", "huge"))
    with pytest.raises(SystemExit) as e:
        mt.main()
    assert e.value.code == 2 and "invalid choice: 'huge'" in capsys.readouterr().err
    for command in commands:
        monkeypatch.setattr(sys, "argv", ["mt.py", COMMANDS[command][0], "--help"])
        with pytest.raises(SystemExit):
            mt.main()
        out = "".join(capsys.readouterr().out.split())
        assert "--claude-model" in out and "--claude-effort" in out and "claude-fable-5-2" in out, command
        assert "{default,low,medium,high,xhigh,max}" in out, command


# ---------- the Mac app keeps the same lists ----------
def test_the_mac_apps_menus_are_mt_pys_models_and_efforts():
    swift = (Path(mt.__file__).parent / "app" / "Sources" / "Core" / "JobSettings.swift").read_text(encoding="utf-8")
    models = re.search(r"enum ClaudeModel\b.*?\n}\n", swift, re.S).group(0)
    assert tuple(re.findall(r'^\s+case \w+ = "([^"]+)"$', models, re.M)) == mt.CLAUDE_MODELS
    assert "static let standard = ClaudeModel.sonnet55" in models and mt.CLAUDE_MODELS[0] == mt.CLAUDE_DEFAULT
    efforts = re.search(r"enum ClaudeEffort\b.*?\n}\n", swift, re.S).group(0)
    assert re.findall(r"^\s+case (\w+)(?: = \"\")?$", efforts, re.M) == ["standard", *mt.CLAUDE_EFFORTS]
