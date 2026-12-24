"""1.21.0: two guards for the translation. A line with fewer than TR_MIN_LETTERS letters ("'", "%", "T", a lone combining
mark, a number) is never sent to a translator and stays as it is; a chat reply instead of a translation ("Please provide
the text…", "Bitte geben Sie …", an apology, a refusal: CHAT_REPLY, in nine languages) is not taken, from Claude too, and
the original stays. The final pass says how many lines each guard kept, in its note; the live translation writes a line
to the log. In one user's meetings 8 of the 9 chat replies answered a source line of the first kind."""
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_mt import FakeAnthropic, FakeTokenizer, FakeTranslator, _drain_translator, _fake_gemma, _fake_hy, _live_translate
from test_mt import _no_model_downloads  # noqa: F401  (autouse: no download, no MLX stream switch, a slot of its own)

ASKS_FOR_TEXT = "Please provide the Russian text you would like me to translate into English."


def spoken(*texts, lang="ru"):
    return [{"t": float(k), "lang": lang, "conf": 1.0, "text": t} for k, t in enumerate(texts)]


def _claude(monkeypatch, client):
    monkeypatch.setitem(sys.modules, "anthropic", SimpleNamespace(Anthropic=lambda: client, APIConnectionError=ConnectionError))
    return client


# ---------- which lines are sent ----------
@pytest.mark.parametrize("text", ["", "T", "Я", "50", "%", "'", "\u0301", "e\u0301", "O!", "  ?  ", "1 2 3", "é"])
def test_a_line_with_fewer_than_two_letters_is_not_sent(text):
    assert mt.untranslatable(text)


@pytest.mark.parametrize("text", ["OK", "Ja", "мы", "a b", "好", "네", "ノ", "50 km"])
def test_a_line_with_two_letters_or_one_han_kana_or_hangul_character_is_sent(text):
    assert not mt.untranslatable(text), "Han, kana and Hangul count 2.5 letters (_letters): a one-character word is sent"


# ---------- what is a chat reply ----------
@pytest.mark.parametrize("reply", [
    "It seems you're encountering a technical issue. Please share more details so I can help.",
    ASKS_FOR_TEXT,
    "I'm sorry, but I cannot translate this because there is no text in your message.",
    "Sorry, I need the text you want translated before I can translate anything.",
    "As an AI language model, I need some text in order to give you a translation.",
    "I can't translate a single character without any context around it, unfortunately.",
    "The text you provided appears to be a single symbol without any meaning to translate.",
    "PLEASE PROVIDE THE TEXT YOU WOULD LIKE TRANSLATED INTO GERMAN, AND I WILL HELP.",
    "Bitte geben Sie den Text an, den Sie übersetzen möchten, dann helfe ich Ihnen gern.",
    "Es tut mir leid, aber ich benötige einen Text, um ihn übersetzen zu können.",
    "Leider kann ich ein einzelnes Zeichen ohne jeden Zusammenhang nicht übersetzen.",
    "Пожалуйста, предоставьте текст, который нужно перевести на английский язык.",
    "К сожалению, я не могу перевести этот фрагмент, так как в нём нет текста.",
    "Похоже, вы отправили только один символ. Пришлите, пожалуйста, весь текст.",
    "Будь ласка, надайте текст, який потрібно перекласти англійською мовою.",
    "Veuillez fournir le texte que vous souhaitez traduire en anglais, s'il vous plaît.",
    "« Désolé, mais je ne peux pas traduire un seul caractère sans aucun contexte. »",
    "Por favor, proporciona el texto que deseas traducir al inglés y te ayudaré.",
    "Lo siento, pero necesito el texto completo para poder hacer una traducción.",
    "Per favore, fornisci il testo che desideri tradurre in inglese e ti aiuterò.",
    "Por favor, forneça o texto que deseja traduzir para o inglês e eu ajudarei.",
    "Vă rog să furnizați textul pe care doriți să îl traduc în limba engleză.",
    "Vă rog să furnizaţi textul pe care doriţi să îl traduc în limba engleză.",       # the cedilla spelling
    "Îmi pare rău, dar am nevoie de textul complet pentru a-l putea traduce.",
])
def test_a_chat_reply_in_any_of_the_nine_languages_is_not_taken(reply):
    assert mt.not_a_reply(reply, "ok") == ""
    assert mt.not_a_reply(reply, "%") == "", "nor for a source with no letters at all"


@pytest.mark.parametrize("reply, source", [
    ("I'm sorry, but I can't come tomorrow.", "Извини, но я не смогу прийти завтра."),
    ("Please provide the figures by Friday.", "Bitte liefern Sie die Zahlen bis Freitag."),
    ("Bitte geben Sie mir das Protokoll bis Freitag.", "Please give me the minutes by Friday."),
    ("Пожалуйста, предоставьте отчёт до пятницы.", "Please provide the report by Friday."),     # the source asks too
    ("Lo siento, pero no puedo ir mañana a la reunión.", "Sorry, but I can't make it to the meeting tomorrow."),
    ("The manager said: please provide the text by Monday, nothing else was decided today.", "ok"),   # not at the start
    ("Hello everyone, I hope you can hear me well, we are starting the meeting now.", "ok"),
    ("I'm sorry, I didn't understand the question, could you repeat it?", "Не понял вопрос, повтори?"),   # longer, not 2x+20
    ("Es tut mir leid, ich habe die Frage nicht verstanden, kannst du sie wiederholen?", "Didn't get the question, repeat?"),
    ("I'm sorry, I can't attend the meeting tomorrow because I have to go to the hospital to see a doctor.",
     "对不起，我明天不能参加会议，因为我要去医院看病。"),                     # a Han character counts 2.5 letters
    ("I'm sorry, I can't come to tomorrow's meeting because I have to see a doctor at the hospital.",
     "죄송하지만 내일 회의에 못 가요, 병원에 가야 해요."),                   # Hangul too
])
def test_a_real_translation_that_starts_like_a_reply_is_taken(reply, source):
    assert mt.not_a_reply(reply, source) == reply, "a real line: not much longer than its source, or no reply's start"


def test_a_reply_is_not_taken_from_twice_its_source_plus_20_letters():
    assert mt.not_a_reply("Please provide " + "x" * 11, "ab") == "", "13 + 11 = 24 = 2 * 2 + 20 letters"
    assert mt.not_a_reply("Please provide " + "x" * 10, "ab") == "Please provide " + "x" * 10, "23 letters: taken"


def test_every_language_has_its_reply_starts_and_they_compile_into_one_rule():
    assert set(mt.CHAT_REPLY_STARTS) == {"en", "de", "ru", "uk", "fr", "es", "it", "pt", "ro"}
    assert all(mt.CHAT_REPLY_STARTS.values())
    assert mt.CHAT_REPLY.flags & mt.re.IGNORECASE and mt.CHAT_REPLY.pattern.startswith("^")


def test_the_reply_note_counts_lines():
    assert mt.reply_note(1, "Claude", "English") == (
        "1 line came back from Claude as a reply instead of a translation into English (\"Please provide the text…\"): "
        "it was kept in the original")
    assert mt.reply_note(2, "Hy-MT3", "German").startswith("2 lines came back from Hy-MT3 as a reply")
    assert mt.reply_note(3, "TranslateGemma", "German").startswith("3 lines came back from TranslateGemma as a reply")
    assert mt.reply_note(3, "TranslateGemma", "German").endswith("they were kept in the original")


# ---------- Claude ----------
class Recording:
    """A Claude stand-in that keeps each request's numbered lines and answers with `reply` (the lines' text)."""
    def __init__(self, reply, stop="end_turn"):
        self.messages, self.bodies, self.reply, self.stop = self, [], reply, stop

    def create(self, **kw):
        self.bodies.append(kw["messages"][0]["content"].split("\n\n", 1)[1])
        return SimpleNamespace(stop_reason=self.stop, content=[SimpleNamespace(type="text", text=self.reply)])


def test_claude_is_not_sent_a_line_without_letters_and_its_chat_reply_gives_the_original_back(monkeypatch):
    client, stats = _claude(monkeypatch, Recording(f"0|Hi, how are you?\n1|{ASKS_FOR_TEXT}")), {}
    got, whole = mt.claude_translate(client, "English", ["%", "Привет, как дела?", "T", "Ну да"], stats)
    assert client.bodies == ["0|Привет, как дела?\n1|Ну да"], "only the lines with letters, numbered as sent"
    assert got == {"0": "%", "1": "Hi, how are you?", "2": "T", "3": "Ну да"} and whole
    assert stats == {"bare": 2, "replies": 1}


def test_claude_with_no_line_to_send_makes_no_request(monkeypatch):
    client = _claude(monkeypatch, Recording("never"))
    assert mt.claude_translate(client, "English", ["%", "'", ""]) == ({"0": "%", "1": "'", "2": ""}, True)
    assert client.bodies == []


def test_claude_cut_off_maps_its_numbers_back_to_the_lines(monkeypatch):
    client = _claude(monkeypatch, Recording("0|AA\n1|B", stop="max_tokens"))                     # the last line may be cut: dropped
    got, whole = mt.claude_translate(client, "English", ["T", "aa", "bb"])
    assert got == {"0": "T", "1": "AA"} and not whole, "the line cut off is sent again by the final pass"


def test_the_final_pass_with_claude_notes_both_guards(monkeypatch, capsys):
    _claude(monkeypatch, Recording(f"0|Hello\n1|{ASKS_FOR_TEXT}"))
    doc = {"lines": spoken("Привет", "%", "Ну"), "translations": {}}
    assert mt.translate(doc, "English") == ["Hello", "%", "Ну"]
    err = capsys.readouterr().err
    assert "1 line(s) with fewer than 2 letters were kept as they are, not sent to Claude" in err
    assert mt.reply_note(1, "Claude", "English") in err


def test_live_claude_keeps_the_lines_and_writes_the_reply_to_the_log(monkeypatch, capsys):
    monkeypatch.setattr(mt, "EVENTS", True)
    client = _claude(monkeypatch, Recording(f"0|{ASKS_FOR_TEXT}"))
    lines = spoken("'", "Ну")
    worker = mt.LiveWorker([], targets=["English"])
    worker.translate(lines)
    _drain_translator(worker)
    assert lines[0]["tr"] == {"English": "'"} and lines[1]["tr"] == {"English": "Ну"}
    assert client.bodies == ["0|Ну"]
    assert mt.reply_note(1, "Claude", "English") in capsys.readouterr().err


def test_claude_with_ordinary_lines_is_unchanged(monkeypatch):
    monkeypatch.setitem(sys.modules, "anthropic", SimpleNamespace(Anthropic=FakeAnthropic))
    assert mt.translate({"lines": spoken("раз", "два"), "translations": {}}, "English") == ["T0", "T1"]


# ---------- TranslateGemma and Hy-MT3 ----------
def test_gemma_final_pass_sends_no_bare_line_keeps_a_reply_and_notes_both(monkeypatch, capsys):
    tok, calls = _fake_gemma(monkeypatch, reply=lambda item: ASKS_FOR_TEXT if item["text"] == "Ну" else f"<en>{item['text']}")
    doc = {"lines": spoken("%", "Привет", "Ну", "Я", "5"), "translations": {}}
    assert mt.translate(doc, "English", offline=True) == ["%", "<en>Привет", "Ну", "Я", "5"]
    assert [c["text"] for c, _ in calls] == ["Привет", "Ну"]
    err = capsys.readouterr().err
    assert "Translated 2 line(s) into English with TranslateGemma; 3 with fewer than 2 letters kept as they are" in err
    assert mt.reply_note(1, "TranslateGemma", "English") in err


def test_gemma_with_only_bare_lines_says_so_not_none_translated(monkeypatch, capsys):
    tok, calls = _fake_gemma(monkeypatch)
    assert mt.translate({"lines": spoken("%", "T"), "translations": {}}, "English", offline=True) == ["%", "T"]
    err = capsys.readouterr().err
    assert calls == [] and "Translated 0 line(s) into English with TranslateGemma; 2 with fewer than 2 letters kept" in err
    assert "None of the" not in err and "came back" not in err


def test_gemma_with_a_bare_line_and_one_for_nllb_names_both(monkeypatch, capsys):
    tok, calls = _fake_gemma(monkeypatch)
    translator = FakeTranslator()
    monkeypatch.setattr(mt, "get_nllb", lambda **kw: (translator, FakeTokenizer()))
    doc = {"lines": spoken("%") + [{"t": 1.0, "lang": "km", "conf": 1.0, "text": "khmer words"}], "translations": {}}
    assert mt.translate(doc, "English", offline=True) == ["%", "Tkhmer Twords"] and calls == []
    err = capsys.readouterr().err
    assert "1 with fewer than 2 letters kept as they are; 1 in a language TranslateGemma was not evaluated on go to NLLB" in err


def test_a_line_in_pieces_with_replies_is_counted_once(monkeypatch):
    tok, calls = _fake_gemma(monkeypatch, reply=lambda item: ASKS_FOR_TEXT)
    monkeypatch.setattr(mt, "GEMMA_PIECE", 16)
    text, stats = "Ну да. Так вот. Ладно, всё.", {}
    assert len(mt._pieces(text, 16)) >= 2
    assert mt.gemma_translate([("ru", text)], "en", stats=stats) == [" ".join(mt._pieces(text, 16))]
    assert len(calls) >= 2 and stats.get("replies") == 1, "one line, one reply in the count"


def test_gemma_and_hy_steps_return_a_bare_line_without_a_request(monkeypatch):
    tok, calls = _fake_gemma(monkeypatch)
    stats = {}
    assert mt.gemma_translate([("ru", "%"), ("ru", "Да")], "en", stats=stats) == ["%", "<en>Да"]
    assert [c["text"] for c, _ in calls] == ["Да"] and stats.get("bare") == 1
    tok, hcalls, _ = _fake_hy(monkeypatch)
    stats = {}
    assert mt.hy_translate([("ru", "T"), ("ru", "Да")], "en", stats=stats) == (["T", "<English>Да"], 0)
    assert [c["text"] for c in hcalls] == ["Да"] and stats.get("bare") == 1


def test_hy_final_pass_keeps_a_reply_in_the_target_language(monkeypatch, capsys):
    german = "Bitte geben Sie den russischen Text an, den Sie ins Deutsche übersetzen möchten."
    tok, calls, _ = _fake_hy(monkeypatch, reply=lambda name, text: german if text == "Ну" else f"<{name}>{text}")
    doc = {"lines": spoken("Ну", "Привет"), "translations": {}}
    assert mt.translate(doc, "German", offline=True) == ["Ну", "<German>Привет"]
    assert mt.reply_note(1, "Hy-MT3", "German") in capsys.readouterr().err


def test_live_hy_keeps_the_lines_and_writes_the_reply_to_the_log(monkeypatch, tmp_path, capsys):
    tok, calls, _ = _fake_hy(monkeypatch, reply=lambda name, text: ASKS_FOR_TEXT if text == "Ну" else f"<{name}>{text}")
    lines = [dict(l, end=l["t"] + 1) for l in spoken("%", "Ну", "Привет")]
    _live_translate(monkeypatch, tmp_path, lines, ["English"], tok)
    assert [l["tr"]["English"] for l in lines] == ["%", "Ну", "<English>Привет"]
    assert [c["text"] for c in calls] == ["Ну", "Привет"]
    err = capsys.readouterr().err
    assert err.count(mt.reply_note(1, "Hy-MT3", "English")) == 1


def test_live_plain_text_with_gemma_keeps_bare_lines_and_logs_a_reply(monkeypatch, capsys):
    tok, calls = _fake_gemma(monkeypatch, reply=lambda item: ASKS_FOR_TEXT if item["text"] == "Ну" else f"<en>{item['text']}")
    lines = spoken("'", "Ну", "Привет")
    mt.translate_live(lines, ["English"], offline=True)
    assert [l["tr"]["English"] for l in lines] == ["'", "Ну", "<en>Привет"]
    assert mt.reply_note(1, "TranslateGemma", "English") in capsys.readouterr().err


def test_live_plain_text_in_business_use_keeps_a_bare_line_of_a_language_the_model_lacks(monkeypatch):
    tok, calls = _fake_gemma(monkeypatch)
    monkeypatch.setattr(mt, "BUSINESS", True)                    # no NLLB: such a line would otherwise get nothing live
    lines = [{"t": 0.0, "lang": "km", "conf": 1.0, "text": "5"}, {"t": 1.0, "lang": "km", "conf": 1.0, "text": "khmer"}]
    assert mt.translate_texts(lines, "English", offline=True) == ["5", None] and calls == []


# ---------- NLLB ----------
def test_nllb_final_pass_sends_no_bare_line_and_notes_it(monkeypatch, capsys):
    monkeypatch.setattr(mt, "TRANSLATOR", "nllb")
    translator = FakeTranslator()
    monkeypatch.setattr(mt, "get_nllb", lambda **kw: (translator, FakeTokenizer()))
    doc = mt.parse_transcript("[00:00:01] [ru] privet mir\n[00:00:02] [ru] %\n[00:00:03] [en] 5\n[00:00:04] [en] hello\n")
    assert mt.translate(doc, "English", offline=True) == ["Tprivet Tmir", "%", "5", "hello"]
    sent = [s for tokens, _ in translator.calls for s in tokens]
    assert len(sent) == 1 and "privet" in sent[0], "only the Russian line with letters went to the model"
    err = capsys.readouterr().err
    assert "Translated 1 line(s) into English; 1 already in English; 2 with fewer than 2 letters kept as they are" in err


def test_live_nllb_keeps_bare_lines(monkeypatch):
    monkeypatch.setattr(mt, "TRANSLATOR", "nllb")
    translator = FakeTranslator()
    monkeypatch.setattr(mt, "get_nllb", lambda **kw: (translator, FakeTokenizer()))
    lines = spoken("T", "privet")
    mt.translate_live(lines, ["English"], offline=True)
    assert lines[0]["tr"] == {"English": "T"} and lines[1]["tr"] == {"English": "Tprivet"}
    sent = [s for tokens, _ in translator.calls for s in tokens]
    assert len(sent) == 1 and "privet" in sent[0]
    translator.calls.clear()
    assert mt.nllb_translate([("rus_Cyrl", "%"), ("rus_Cyrl", "da da")], "eng_Latn", translator, FakeTokenizer()) == ["%", "Tda Tda"]
    assert len([s for tokens, _ in translator.calls for s in tokens]) == 1
