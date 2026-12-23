"""1.15.1: a recording and the processing jobs beside it. In one run of the Mac app each later recording made up more text:
the previous recording's final pass ran beside the next recording at full load, the microphone input overflowed, and the
blocks it dropped were simply missing (audio.wav and the live feed spliced, Whisper made things up at the seams). Fix 1: a
processing job pauses while another process records (pause_for_recording; record holds live.lock for its whole recording,
live or not; a process never waits for itself). Fix 2: the audio an input lost is found from the blocks' ADC times,
filled with silence and told (Capture, LostLog)."""
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt
from test_mt import FakeStream, TwoLineEngine, _content_vad, _fake_recording, _seconds, posix_signals

MT_DIR = Path(mt.__file__).parent
RATE = mt.RATE
flock = pytest.mark.skipif(sys.platform == "win32", reason="flock: the live marker does nothing on Windows")


# ---------- fix 1: a processing job pauses while another process records ----------
@flock
def test_a_process_never_waits_for_its_own_marker_but_for_another_holder_of_live_lock(monkeypatch, capsys):
    """flock cannot tell this process's shared hold of live.lock from another's: while this process holds a marker of
    its own (its recording, its live worker) it never pauses; a hold that is not its marker (another process) pauses it,
    said once on stderr without MT_EVENTS."""
    def never(seconds):
        raise AssertionError("waited for its own recording")
    monkeypatch.setattr(mt, "_pause", never)
    marker = mt.live_marker()
    try:
        assert mt.live_running() and mt._OWN_MARKERS == {marker}
        assert not mt.recording_elsewhere() and mt.pause_for_recording() is False
    finally:
        marker.free()
    assert not mt._OWN_MARKERS and not mt.live_running()
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    looks = []
    monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or (elsewhere.free() if len(looks) == 2 else None))
    try:
        assert mt.recording_elsewhere() and mt.pause_for_recording() is True and looks == [0.5, 0.5]
    finally:
        elsewhere.free()
    assert mt.pause_for_recording() is False and looks == [0.5, 0.5], "nobody records: nothing waits"
    assert capsys.readouterr().err == ("Paused while a recording is in progress\n"     # its holder is in this process: no name
                                       f"To go on beside it now: kill -USR1 {os.getpid()} (Ctrl+C ends the job)\n"
                                       "The recording has ended: going on\n")
    monkeypatch.setattr(mt, "EVENTS", True)                                   # the app: no stage sent before the pause
    elsewhere.take(shared=True)
    looks.clear()
    monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or elsewhere.free())
    try:
        assert mt.pause_for_recording() is True and looks == [0.5]
    finally:
        elsewhere.free()
    assert capsys.readouterr().out == "@@STAGE\tPaused while a recording is in progress\n@@STAGE\t\n", \
        "an empty stage: the app shows its own words for the work again"


@flock
def test_record_holds_the_marker_for_its_whole_recording_live_or_not_and_frees_it_on_every_way_out(monkeypatch, tmp_path):
    """A recording without --live holds live.lock too (1.15.0: only a live worker did), from its first block to its stop,
    and lets it go on a stop, a cancel (SIGTERM) and an error alike."""
    _fake_recording(monkeypatch, tmp_path)
    during = []

    class Watched(FakeStream):
        def _run(self):
            while not self.stop_flag.is_set():
                during.append(mt.live_running() and bool(mt._OWN_MARKERS))
                self.callback(self.block, len(self.block), None, None)
                time.sleep(0.01)
    monkeypatch.setitem(sys.modules, "sounddevice", SimpleNamespace(InputStream=Watched))
    mt.record("x", 3 / 3600, None)
    assert during and all(during), "held while every block came"
    assert not mt.live_running() and not mt._OWN_MARKERS, "let go at the stop"

    class Broken(FakeStream):
        def __init__(self, *a, **k):
            raise RuntimeError("no such device")
    monkeypatch.setitem(sys.modules, "sounddevice", SimpleNamespace(InputStream=Broken))
    with pytest.raises(RuntimeError, match="no such device"):
        mt.record("x", 3 / 3600, None)
    assert not mt.live_running() and not mt._OWN_MARKERS, "let go after an error"
    if hasattr(signal, "SIGTERM") and sys.platform != "win32":
        monkeypatch.setitem(sys.modules, "sounddevice", SimpleNamespace(InputStream=FakeStream))
        threading.Timer(0.3, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()
        with pytest.raises(mt.RecordingCancelled):
            mt.record("x", 1, None)
        assert not mt.live_running() and not mt._OWN_MARKERS, "let go after a cancel"


@flock
@posix_signals
def test_another_process_sees_a_recording_without_live_and_not_after_it(monkeypatch, tmp_path):
    """What a job in another process sees (its own probe of live.lock): a recording in progress, without --live."""
    _fake_recording(monkeypatch, tmp_path)
    probe = ("import sys; sys.path.insert(0, sys.argv[1]); import mt; mt.LOCK_DIR = sys.argv[2]; "
             "print(mt.recording_elsewhere())")
    seen = []

    def look_then_stop():
        seen.append(subprocess.run([sys.executable, "-c", probe, str(MT_DIR), mt.LOCK_DIR], capture_output=True,
                                   text=True, timeout=60).stdout.strip())
        os.kill(os.getpid(), signal.SIGINT)                                  # Ctrl+C: the recording stops and is kept
    threading.Timer(0.2, look_then_stop).start()
    mt.record("x", 1, None)
    after = subprocess.run([sys.executable, "-c", probe, str(MT_DIR), mt.LOCK_DIR], capture_output=True, text=True,
                           timeout=60).stdout.strip()
    assert seen == ["True"] and after == "False"


@flock
@pytest.mark.parametrize("live", [False, True])
def test_record_lets_its_marker_go_before_its_own_final_pass_which_still_pauses_for_another_recording(monkeypatch, tmp_path,
                                                                                                      live):
    """`record` without --no-transcribe runs its final pass in the same process: by then its marker (and its live
    worker's) is let go, so the pass never waits for its own recording; it does wait for one in another process."""
    _fake_recording(monkeypatch, tmp_path)
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    monkeypatch.setattr(mt, "preflight", lambda *a, **k: None)
    monkeypatch.setattr(mt, "write_outputs", lambda *a, **k: [])
    seen = []

    def transcribe(src, d, *a, **k):
        seen.append((set(mt._OWN_MARKERS), mt.live_running(), mt.pause_for_recording()))
        return {"lines": [], "translations": {}}
    monkeypatch.setattr(mt, "transcribe", transcribe)

    def never(seconds):
        raise AssertionError("the final pass waited for its own recording")
    monkeypatch.setattr(mt, "_pause", never)
    monkeypatch.setattr(sys, "argv", ["mt.py", "record", "--hours", str(3 / 3600)] + (["--live"] if live else []))
    mt.main()
    assert seen == [(set(), False, False)], seen
    elsewhere = mt.FileLock("live.lock")                                      # another process records all the while
    elsewhere.take(shared=True)
    looks = []
    monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or elsewhere.free())
    try:
        mt.main()
    finally:
        elsewhere.free()
    assert seen[1] == (set(), True, True) and looks == [0.5], seen


@flock
@posix_signals
def test_follow_holds_the_marker_while_it_runs(monkeypatch, tmp_path):
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    wav = tmp_path / "mic.wav"
    mt.WavFile(wav).close()
    during = []

    def look_then_stop():
        during.append((mt.live_running(), bool(mt._OWN_MARKERS)))
        os.kill(os.getpid(), signal.SIGTERM)
    threading.Timer(0.5, look_then_stop).start()
    mt.follow([wav], tmp_path)
    assert during == [(True, True)] and not mt.live_running() and not mt._OWN_MARKERS


@flock
@posix_signals
def test_a_follower_whose_app_is_gone_lets_go_of_the_marker_and_ends(monkeypatch, tmp_path):
    """The app crashed or quit without stopping it (no SIGTERM will come): the follower is handed to a new parent. It lets
    go of its marker at its next look (a job no longer pauses for it) and ends, as on a stop. Up to 1.15.0 such an orphan
    ran on; with 1.15.1's pause it would have paused every later job until it was killed."""
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    wav = tmp_path / "mic.wav"
    mt.WavFile(wav).close()
    parent, orphaned, seen = os.getppid(), [], []
    monkeypatch.setattr(mt.os, "getppid", lambda: 1 if orphaned else parent)

    def look_then_orphan():
        seen.append(mt.live_running())
        orphaned.append(True)
    threading.Timer(0.5, look_then_orphan).start()
    ended = threading.Timer(8.0, lambda: os.kill(os.getpid(), signal.SIGTERM))   # only if the follower did not end
    ended.start()
    started = time.monotonic()
    try:
        mt.follow([wav], tmp_path)
    finally:
        ended.cancel()
    assert seen == [True] and not mt.live_running() and not mt._OWN_MARKERS
    assert time.monotonic() - started < 5, "ended at its next look, not by the SIGTERM"


def test_mt_parent_pid_is_read_only_as_a_pid(monkeypatch):
    for value, pid in (("4242", 4242), ("", None), ("x", None), ("0", None), ("-3", None), (str(2 ** 40), None)):
        monkeypatch.setenv("MT_PARENT_PID", value)
        assert mt._env_pid("MT_PARENT_PID") == pid, value
    monkeypatch.delenv("MT_PARENT_PID")
    assert mt._env_pid("MT_PARENT_PID") is None


def _dead_pid():
    child = subprocess.Popen([sys.executable, "-c", "pass"])
    child.wait()
    return child.pid


@flock
@posix_signals
@pytest.mark.parametrize("app", ["gone", "alive"])
def test_a_follower_whose_app_was_gone_before_it_looked_ends_all_the_same(monkeypatch, tmp_path, app):
    """The app crashed right after it started the follower, before the follower noted its parent (that would then be
    launchd already): MT_PARENT_PID, the app's own pid, no longer exists, so the follower lets go and ends at its first
    look. While the app exists it runs on until it is stopped."""
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    monkeypatch.setenv("MT_PARENT_PID", str(_dead_pid() if app == "gone" else os.getpid()))
    wav = tmp_path / "mic.wav"
    mt.WavFile(wav).close()
    stopper = threading.Timer(3.5, lambda: os.kill(os.getpid(), signal.SIGTERM))
    stopper.start()
    started = time.monotonic()
    try:
        mt.follow([wav], tmp_path)
    finally:
        stopper.cancel()
    took = time.monotonic() - started
    assert not mt.live_running() and not mt._OWN_MARKERS
    assert took < 3 if app == "gone" else took >= 3.4, took


@flock
@posix_signals
def test_a_follower_stopped_and_then_left_by_its_app_lets_go_while_it_finishes(monkeypatch, tmp_path):
    """The app's Quit: SIGTERM, and the app quits after at most 5 s while the follower still decodes its tail. Its marker
    goes at the next look after the app is gone, not when that decode is done (a job would wait that long)."""
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    wav = tmp_path / "mic.wav"
    mt.WavFile(wav).close()
    parent, orphaned, seen = os.getppid(), [], []
    monkeypatch.setattr(mt.os, "getppid", lambda: 1 if orphaned else parent)
    real_stop = mt.LiveWorker.stop

    def slow_stop(self, wait=120):                                          # the tail takes 6 s to decode
        time.sleep(0.5)
        orphaned.append(True)                                               # the app quits meanwhile
        time.sleep(2.5)
        seen.append(mt.live_running())
        time.sleep(3.0)
        return real_stop(self, wait)
    monkeypatch.setattr(mt.LiveWorker, "stop", slow_stop)
    threading.Timer(0.3, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()
    mt.follow([wav], tmp_path)
    assert seen == [False], "let go while the tail was still being decoded"
    assert not mt.live_running() and not mt._OWN_MARKERS


_WAITER = ("import sys; sys.path.insert(0, sys.argv[1]); import mt; mt.LOCK_DIR = sys.argv[2]\n"
           "if sys.argv[3] == 'control': mt.CONTROL.start()\n"
           "mt.pause_for_recording(); print('NOT ENDED', flush=True)\n")


@flock
@posix_signals
@pytest.mark.parametrize("how", ["SIGTERM", "SIGINT", "cancel", "stop"])
def test_a_paused_job_still_ends_at_once_on_a_signal_or_the_control_channel(tmp_path, how):
    """The app's Cancel (SIGTERM), Ctrl+C (SIGINT) and MT_CONTROL=stdin's cancel and stop end a job while it is paused
    for a recording, within a look (0.5 s) or at once, as they end it while it works."""
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    child = subprocess.Popen([sys.executable, "-c", _WAITER, str(MT_DIR), mt.LOCK_DIR,
                              "control" if how in ("cancel", "stop") else "-"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    watchdog = threading.Timer(30, child.kill)
    watchdog.start()
    try:
        assert child.stderr.readline().decode().strip() == "Paused while a recording is in progress"
        time.sleep(0.2)                                                       # in its wait
        began = time.monotonic()
        if how in ("cancel", "stop"):
            child.stdin.write(f"{how}\n".encode())
            child.stdin.flush()
        else:
            child.send_signal(getattr(signal, how))
        out, err = child.communicate(timeout=10)
        took = time.monotonic() - began
    finally:
        watchdog.cancel()
        elsewhere.free()
    assert b"NOT ENDED" not in out, (how, out, err)
    assert child.returncode == -signal.SIGTERM if how in ("SIGTERM", "cancel") else child.returncode != 0, (how, child.returncode, err)
    assert took < 3, f"{how} took {took:.1f} s"


@flock
def test_speaker_separation_and_nllb_batches_wait_for_a_recording_too(monkeypatch, tmp_path):
    """The pause points 1.15.0 lacked: before the speaker separation (minutes of CPU that cannot pause once it runs) and
    between two batches of NLLB in the final pass. Nothing runs while the other process records."""
    import numpy as np
    from test_mt import FakeTokenizer, FakeTranslator, _chunk_of_speech
    _content_vad(monkeypatch)
    monkeypatch.setattr(mt, "get_engine", lambda: TwoLineEngine())
    audio = _chunk_of_speech(0).reshape(-1).astype("float32") / 32768
    monkeypatch.setattr(mt, "load_audio", lambda src, track=None: audio)
    elsewhere = mt.FileLock("live.lock")
    events = []

    def diarize(samples, speakers, backend):
        events.append(("diarize", elsewhere.held))
        return [(0.0, 8.0, 0)]
    monkeypatch.setattr(mt, "diarize", diarize)

    def look(seconds):                                                        # the recording ends at the first look
        events.append(("look", elsewhere.held))
        elsewhere.free()
    monkeypatch.setattr(mt, "_pause", look)
    real_load = mt.load_audio

    def load_then_record(src, track=None):                                    # a recording starts as the audio is read
        elsewhere.take(shared=True)
        return real_load(src, track)
    monkeypatch.setattr(mt, "load_audio", load_then_record)
    mt.transcribe_lines(tmp_path / "x.wav", "ru", granularity="normal", speakers="auto")
    assert events[:2] == [("look", True), ("diarize", False)], events

    class Counting(FakeTranslator):
        def translate_batch(self, tokens, target_prefix, **kw):
            events.append(("batch", elsewhere.held))
            if len([e for e in events if e[0] == "batch"]) == 1:
                elsewhere.take(shared=True)                                   # a recording starts during batch 1
            return super().translate_batch(tokens, target_prefix, **kw)
    monkeypatch.setattr(mt, "get_nllb", lambda **kw: (Counting(), FakeTokenizer()))
    events.clear()
    doc = {"lines": [{"t": float(k), "lang": "ru", "text": f"строка {k}."} for k in range(20)], "translations": {}}
    mt.translate_offline(doc, "English")
    assert [e for e in events] == [("batch", False), ("look", True), ("batch", False)], events


@flock
def test_a_job_started_during_a_recording_waits_before_it_loads_anything(monkeypatch, tmp_path):
    """A transcription started while another process records reads no audio and loads no speech model until it has
    ended; an NLLB translation loads no NLLB either."""
    from test_mt import FakeTokenizer, FakeTranslator, _chunk_of_speech
    _content_vad(monkeypatch)
    elsewhere = mt.FileLock("live.lock")
    events = []

    def look(seconds):
        events.append(("look", elsewhere.held))
        elsewhere.free()
    monkeypatch.setattr(mt, "_pause", look)
    audio = _chunk_of_speech(0).reshape(-1).astype("float32") / 32768
    monkeypatch.setattr(mt, "load_audio", lambda src, track=None: events.append(("load", elsewhere.held)) or audio)
    monkeypatch.setattr(mt, "get_engine", lambda: events.append(("engine", elsewhere.held)) or TwoLineEngine())
    elsewhere.take(shared=True)
    try:
        mt.transcribe_lines(tmp_path / "x.wav", "ru", granularity="normal")
    finally:
        elsewhere.free()
    assert events[:3] == [("look", True), ("load", False), ("engine", False)], events
    events.clear()
    monkeypatch.setattr(mt, "get_nllb", lambda **kw: events.append(("nllb", elsewhere.held)) or (FakeTranslator(), FakeTokenizer()))
    elsewhere.take(shared=True)
    try:
        mt.translate_offline({"lines": [{"t": 0.0, "lang": "ru", "text": "строка."}], "translations": {}}, "English")
    finally:
        elsewhere.free()
    assert events[:2] == [("look", True), ("nllb", False)], events


@flock
def test_a_translation_by_hy_mt3_waits_between_two_lines_for_a_recording(monkeypatch):
    """The final pass's Hy-MT3 or TranslateGemma translates line by line: a recording that starts during line 1 holds
    line 2 until it has ended."""
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    monkeypatch.setattr(mt, "release_engine", lambda: None)
    elsewhere = mt.FileLock("live.lock")
    events = []

    def translate(items, tgt, keep_engine=False, stats=None):
        events.append(("line", items[0][1], elsewhere.held))
        if len(events) == 1:
            elsewhere.take(shared=True)                                       # a recording starts during line 1
        return [f"{tgt}: {items[0][1]}"], 0
    monkeypatch.setattr(mt, "llm_translate", translate)

    def look(seconds):
        events.append(("look", elsewhere.held))
        elsewhere.free()
    monkeypatch.setattr(mt, "_pause", look)
    doc = {"lines": [{"t": 0, "lang": "en", "text": "One."}, {"t": 1, "lang": "en", "text": "Two."}]}
    try:
        mt.translate_llm_doc(doc, "German")
    finally:
        elsewhere.free()
        mt._SLOT.free()
    assert events == [("line", "One.", False), ("look", True), ("line", "Two.", False)], events


@flock
def test_a_paused_job_lets_its_idle_translation_model_go_when_the_recording_waits_for_it(monkeypatch):
    """A batch job paused between two files keeps its Hy-MT3 loaded: when the recording wants the one translation model
    (llm-want.lock), the job lets it go at its first look, while it still waits, not when the recording has ended."""
    from test_mt import _slot_free_elsewhere
    monkeypatch.setattr(mt, "TRANSLATOR", "hy")
    assert mt._SLOT.try_take()                                                # the job's model is loaded
    elsewhere, wants = mt.FileLock("live.lock"), mt.FileLock("llm-want.lock")
    elsewhere.take(shared=True)
    wants.take()
    seen = []

    def look(seconds):
        seen.append((mt._SLOT.held, _slot_free_elsewhere()))
        elsewhere.free()
    monkeypatch.setattr(mt, "_pause", look)
    try:
        assert mt.pause_for_recording() is True
    finally:
        elsewhere.free()
        wants.free()
        mt._SLOT.free()
    assert seen == [(False, True)], "let go while still paused"


# ---------- 1.18.0: a way out of a pause that never ends ----------
# A recording nobody stops (an `mt.py record` left running in Terminal, one that lost its window) held a paused job for
# good, and restarting the app did not help. The pause names who records, and SIGUSR1 (the window's "Go on anyway")
# lets the job go on beside it.
REC = (4242, "mt.py record", None)
lsof = pytest.mark.skipif(not (shutil.which("lsof") or os.path.isfile("/usr/sbin/lsof") or os.path.isfile("/usr/bin/lsof")),
                          reason="lsof tells who has live.lock open")


def test_ps_elapsed_time_and_the_mt_py_command_are_read_and_nothing_else_of_the_command_line_is_kept():
    assert [mt._etime_seconds(t) for t in ("00:07", "03:12:45", "2-01:00:00", " 59:59 ")] == [7, 11565, 176400, 3599]
    assert [mt._etime_seconds(t) for t in ("", "7", "1:2:3:4", "a:b", "x-01:00", "-1:00")] == [None] * 6
    app = ("/opt/mt/venv/bin/python3 -I /Applications/Meeting Transcriber.app/Contents/Resources/mt.py record "
           "--name weekly --no-transcribe")                                     # a space in the path, a meeting's name
    assert mt._mt_command(app) == "record"
    assert mt._mt_command("python3 mt.py --business follow mic.wav system.wav") == "follow"
    assert mt._mt_command("python3 ./mt.py") == ""
    assert mt._mt_command("/usr/bin/python3 -c import time") is None and mt._mt_command("vim mt.pyc") is None
    app = "/Applications/Meeting Transcriber.app/Contents/MacOS/MeetingTranscriber"            # the Mac app, a holder too
    assert mt.APP_HOLDER.search(app) and mt.APP_HOLDER.search(app + " -psn_0_42")
    assert not mt.APP_HOLDER.search(app + "Helper") and not mt.APP_HOLDER.search("/usr/bin/MeetingTranscriber")


def test_the_mac_app_is_named_as_a_holder_without_a_start_and_other_programs_are_left_out(monkeypatch):
    """lsof and ps as stand-ins: the app holds live.lock while it records (RecordingMarker); its own start is not its
    recording's, so none is said. An `mt.py transcribe` (a job's look at the lock) and an editor are not holders."""
    rows = {11: "    01:00:00 /Applications/Meeting Transcriber.app/Contents/MacOS/MeetingTranscriber",
            12: "       00:01 /opt/venv/bin/python3 /x/mt.py transcribe a.wav",
            13: "       05:00 vim live.lock",
            14: "       02:05 /opt/venv/bin/python3 /x/mt.py follow mic.wav system.wav",
            os.getpid(): "       00:10 /opt/venv/bin/python3 /x/mt.py record"}   # itself (record's own final pass): never

    def run(cmd, **kw):
        out = "11\n12\n13\n14\n%d\n" % os.getpid() if "-t" in cmd else rows.get(int(cmd[-1]), "")
        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
    monkeypatch.setattr(mt.subprocess, "run", run)
    monkeypatch.setattr(mt.os.path, "isfile", lambda p: True)
    monkeypatch.setattr(mt.sys, "platform", "darwin")
    monkeypatch.setattr(mt.time, "time", lambda: 10_000.0)
    assert mt.recording_holders() == [(11, "the Meeting Transcriber app", None), (14, "mt.py follow", 10_000.0 - 125)]
    assert mt.holders_text([(11, "the Meeting Transcriber app", None)]) == "the Meeting Transcriber app (process 11)"


def test_who_records_is_not_told_when_lsof_is_missing_fails_or_hangs(monkeypatch):
    monkeypatch.setattr(mt.sys, "platform", "darwin")
    monkeypatch.setattr(mt.shutil if hasattr(mt, "shutil") else __import__("shutil"), "which", lambda name: None)
    monkeypatch.setattr(mt.os.path, "isfile", lambda p: False)
    assert mt.recording_holders() is None, "no lsof"
    monkeypatch.setattr(mt.os.path, "isfile", lambda p: True)
    for trouble in (subprocess.TimeoutExpired("lsof", 5), OSError("not allowed")):
        def run(cmd, trouble=trouble, **kw):
            raise trouble
        monkeypatch.setattr(mt.subprocess, "run", run)
        assert mt.recording_holders() is None, repr(trouble)
    monkeypatch.setattr(mt.sys, "platform", "win32")
    assert mt.recording_holders() is None, "Windows: no flock, no pause"


def test_the_holder_is_named_by_command_process_and_start_and_never_with_the_word_live():
    """The app reads a stage that begins "Paused" and holds "live" as a wait for the live translation (pausedForLive)."""
    now = time.mktime((2026, 12, 22, 15, 30, 0, 0, 0, -1))
    assert mt.holders_text([(4242, "mt.py record", now - 3600)], now) == "mt.py record (process 4242, since 14:30)"
    yesterday = time.mktime((2026, 12, 21, 9, 5, 0, 0, 0, -1))
    two = mt.holders_text([(1, "mt.py record", yesterday), (2, "mt.py follow", None)], now)
    assert two == "mt.py record (process 1, since 21 Dec 09:05); mt.py follow (process 2)"
    assert "live" not in two.lower() and mt.holders_text([]) == ""


@flock
@lsof
def test_the_processes_that_hold_live_lock_are_found_and_only_mt_py_record_or_follow_counts(tmp_path, monkeypatch):
    """Real processes, lsof and ps: a stand-in `mt.py record` (a script named mt.py that takes live.lock shared, as a
    recording does), and an `mt.py transcribe` and another program that have the file open too (a job's probe does, for
    an instant). Only the recording is named, with nothing of its command line but "mt.py record" (its meeting's name
    stays out), and with its start; this process itself is never listed. A narrow COLUMNS (a CI runner's) must not cut
    the command line before "mt.py record": ps is asked for all of it (-ww)."""
    monkeypatch.setenv("COLUMNS", "40")
    folder = tmp_path / "bin"
    folder.mkdir()
    holder = ("import fcntl, os, sys, time\n"
              "fd = os.open(sys.argv[-1], os.O_RDWR | os.O_CREAT, 0o600)\n"
              "fcntl.flock(fd, fcntl.LOCK_SH)\n"
              "print('ready', flush=True)\n"
              "time.sleep(60)\n")
    (folder / "mt.py").write_text(holder, encoding="utf-8")
    lock = str(mt.lock_dir() / "live.lock")
    mine = mt.FileLock("live.lock")                                           # this process has it open too
    mine.take(shared=True)
    began = time.time()
    procs = [subprocess.Popen([sys.executable, str(folder / "mt.py"), "record", "--name", "board pay review", lock],
                              stdout=subprocess.PIPE, text=True),
             subprocess.Popen([sys.executable, str(folder / "mt.py"), "transcribe", lock], stdout=subprocess.PIPE, text=True),
             subprocess.Popen([sys.executable, "-c", holder, lock], stdout=subprocess.PIPE, text=True)]
    try:
        assert [p.stdout.readline() for p in procs] == ["ready\n"] * 3
        holders = mt.recording_holders()
        assert [(pid, what) for pid, what, _ in holders] == [(procs[0].pid, "mt.py record")], holders
        assert abs(holders[0][2] - began) < 5, "its start, from ps's elapsed time"
        text = mt.holders_text(holders)
        assert text.startswith(f"mt.py record (process {procs[0].pid}, since ") and "board" not in text
    finally:
        for p in procs:
            p.kill()
            p.wait(timeout=10)
        mine.free()
    assert mt.recording_holders() == [], "nobody holds it any more"


@flock
@posix_signals
def test_go_on_anyway_ends_the_pause_and_the_job_goes_on_beside_that_recording_only(monkeypatch, capsys):
    """SIGUSR1 (on_go_on: the window's "Go on anyway") ends the wait at its next look; the stage named who records. The
    same job does not wait again for that process, but does for a recording another process starts later."""
    monkeypatch.setattr(mt, "EVENTS", True)
    monkeypatch.setattr(mt, "HOLDERS_EVERY_S", 0)
    holders = [[REC]]
    monkeypatch.setattr(mt, "recording_holders", lambda: holders[0])
    previous = signal.signal(signal.SIGUSR1, mt.on_go_on)                    # as main() installs it
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    looks = []

    def look(seconds):
        looks.append(seconds)
        if len(looks) == 2:
            os.kill(os.getpid(), signal.SIGUSR1)                              # pressed during the second look
    monkeypatch.setattr(mt, "_pause", look)
    try:
        mt.ev("STAGE", "Transcribing the recording")
        assert mt.pause_for_recording() is True and looks == [0.5, 0.5], "it went on at the look after the press"
        assert mt._WENT_ON == [{4242}]
        looks.clear()
        assert mt.pause_for_recording() is False and looks == [], "not again for the same recording"
        holders[0] = [REC, (5151, "mt.py record", None)]                     # another process starts recording
        monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or elsewhere.free())
        assert mt.pause_for_recording() is True and looks == [0.5], "a new recording holds it until it ends"
    finally:
        elsewhere.free()
        signal.signal(signal.SIGUSR1, previous)
    stages = [o for o in capsys.readouterr().out.splitlines() if o.startswith("@@STAGE")]
    assert stages == ["@@STAGE\tTranscribing the recording",
                      "@@STAGE\tPaused while a recording is in progress: mt.py record (process 4242)",
                      "@@STAGE\tTranscribing the recording",
                      "@@STAGE\tPaused while a recording is in progress: mt.py record (process 4242); "
                      "mt.py record (process 5151)",
                      "@@STAGE\tTranscribing the recording"], stages


@flock
def test_after_the_recording_it_went_on_beside_has_ended_a_new_one_is_looked_at_at_once(monkeypatch):
    """Who records is looked at again at most every HOLDERS_EVERY_S while the job goes on beside a recording; once no
    recording is seen, the next one is looked at afresh, so a new process's recording holds the job at once."""
    monkeypatch.setattr(mt, "HOLDERS_EVERY_S", 3600)
    holders = [[REC]]
    monkeypatch.setattr(mt, "recording_holders", lambda: holders[0])
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    monkeypatch.setattr(mt, "_pause", lambda seconds: mt.on_go_on())
    try:
        assert mt.pause_for_recording() is True and mt._WENT_ON == [{4242}]
        assert mt.pause_for_recording() is False, "beside 4242"
        elsewhere.free()                                                      # 4242's recording ends
        assert mt.pause_for_recording() is False and mt._HOLDERS_SEEN == []
        holders[0] = [(5151, "mt.py record", None)]                          # and another process starts one
        elsewhere.take(shared=True)
        looks = []
        monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or elsewhere.free())
        assert mt.pause_for_recording() is True and looks == [0.5], "held at once, not after HOLDERS_EVERY_S"
    finally:
        elsewhere.free()


@flock
def test_go_on_when_no_recording_could_be_named_goes_on_beside_any_for_the_rest_of_the_job(monkeypatch, capsys):
    """Without a name (no lsof, or it failed) the pause is said as before 1.18.0; going on then holds for any recording."""
    monkeypatch.setattr(mt, "recording_holders", lambda: None)
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    monkeypatch.setattr(mt, "_pause", lambda seconds: mt.on_go_on())
    try:
        assert mt.pause_for_recording() is True and mt._WENT_ON == [None]
        assert mt.pause_for_recording() is False
    finally:
        elsewhere.free()
    assert capsys.readouterr().err == ("Paused while a recording is in progress\n"
                                       f"To go on beside it now: kill -USR1 {os.getpid()} (Ctrl+C ends the job)\n"
                                       "Going on beside the recording, as asked\n")


@flock
def test_a_go_on_asked_before_a_wait_does_not_end_it(monkeypatch):
    """A SIGUSR1 that came before the wait (an early Extend, a press as the last wait ended) is forgotten as a wait
    begins: the window offers "Go on anyway" only once it has the stage."""
    mt.on_go_on()
    monkeypatch.setattr(mt, "recording_holders", lambda: [REC])
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    looks = []
    monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or (elsewhere.free() if len(looks) == 3 else None))
    try:
        assert mt.pause_for_recording() is True and looks == [0.5] * 3 and mt._WENT_ON == []
    finally:
        elsewhere.free()


@flock
def test_the_pause_names_who_records_again_when_that_changes_and_keeps_the_first_start(monkeypatch, capsys):
    """Looked at again every HOLDERS_EVERY_S: a new holder is said again; the same one is not, though ps's elapsed time
    (whole seconds) can move its start across a minute."""
    monkeypatch.setattr(mt, "HOLDERS_EVERY_S", 0)
    day = time.localtime()
    t0 = time.mktime((day.tm_year, day.tm_mon, day.tm_mday, 10, 1, 59, 0, 0, -1))   # today: no day in the text
    looks_of = [[(4242, "mt.py record", t0)], [(4242, "mt.py record", t0 + 1.5)], [(5151, "mt.py follow", None)]]
    calls = []
    monkeypatch.setattr(mt, "recording_holders", lambda: calls.append(1) or looks_of[min(len(calls), 3) - 1])
    elsewhere = mt.FileLock("live.lock")
    elsewhere.take(shared=True)
    looks = []
    monkeypatch.setattr(mt, "_pause", lambda seconds: looks.append(seconds) or (elsewhere.free() if len(looks) == 3 else None))
    try:
        assert mt.pause_for_recording() is True
    finally:
        elsewhere.free()
    assert capsys.readouterr().err == ("Paused while a recording is in progress: mt.py record (process 4242, since 10:01)\n"
                                       f"To go on beside it now: kill -USR1 {os.getpid()} (Ctrl+C ends the job)\n"
                                       "Paused while a recording is in progress: mt.py follow (process 5151)\n"
                                       "The recording has ended: going on\n")


# ---------- fix 2: the audio an input lost is filled with silence and told ----------
def _blocks(q, marks=False):
    """What a Capture queued: ("lost", samples) or ("block", first value, frames); with `marks` also ("afresh",)."""
    out = []
    while not q.empty():
        item = q.get()
        if isinstance(item, mt.Afresh):
            if marks:
                out.append(("afresh",))
            continue
        out.append(("lost", item.samples) if isinstance(item, mt.LostAudio) else ("block", int(item[0][0]), len(item)))
    return out


def _call(capture, value, adc, frames=1600, overflow=False, now=None):
    """One callback: `adc` its inputBufferAdcTime (None: no time object), `now` its currentTime (None: none given)."""
    import numpy as np
    block = np.full((frames, 1), value, dtype="int16")
    when = None if adc is None else SimpleNamespace(inputBufferAdcTime=adc, **({} if now is None else {"currentTime": now}))
    capture(block, frames, when, SimpleNamespace(input_overflow=overflow))


def test_a_hole_between_two_blocks_is_queued_as_that_much_silence_before_the_block():
    import queue
    q, overflows = queue.Queue(), [0]
    capture = mt.Capture(q, [False], overflows)
    for k, adc in enumerate((1000.0, 1000.1, 1000.6, 1000.7)):            # 0.4 s lost between the 2nd and the 3rd
        _call(capture, k + 1, adc, overflow=k == 2)
    assert _blocks(q, marks=True) == [("afresh",), ("block", 1, 1600), ("block", 2, 1600), ("lost", 6400),
                                      ("block", 3, 1600), ("block", 4, 1600)], "only the first block starts afresh"
    assert overflows == [1] and capture.overflowed == 1 and capture.measured
    assert capture.unexplained == 0, "the overflow that came with the hole is told by the hole's note"


def test_jitter_and_drift_between_the_clocks_fill_nothing_and_small_blocks_need_50_ms():
    import queue
    q = queue.Queue()
    capture = mt.Capture(q, [False], [0])
    adc = 50.0
    for k, step in enumerate((0.1, 0.12, 0.23, 0.05, 0.1)):                # late by 0.02 and 0.11 s (< 1.5 blocks), early
        _call(capture, k + 1, adc)
        adc += step
    assert all(kind == "block" for kind, *_ in _blocks(q))
    _call(capture, 9, adc + 0.16)                                           # 0.16 s after where it should begin: a hole
    assert _blocks(q) == [("lost", 2560), ("block", 9, 1600)]
    for step in (0.1002, 0.0998):                                           # a device clock 0.2 % slow or fast: 0.2 s
        capture = mt.Capture(q, [False], [0])                               # over 1000 blocks, more than the threshold
        for k in range(1000):
            _call(capture, 1, 7.0 + k * step)
        assert all(kind == "block" for kind, *_ in _blocks(q)), "consecutive blocks: the drift does not add up"
    capture = mt.Capture(q, [False], [0])                                   # 10 ms blocks: 1.5 blocks is 15 ms, 50 ms counts
    for adc in (3.0, 3.01, 3.06, 3.13):
        _call(capture, 1, adc, frames=160)
    assert _blocks(q) == [("block", 1, 160)] * 3 + [("lost", 960), ("block", 1, 160)]


def test_a_pause_and_a_stream_without_adc_times_start_afresh_and_fill_nothing():
    import queue
    q, gate, overflows = queue.Queue(), [False], [0]
    capture = mt.Capture(q, gate, overflows)
    _call(capture, 1, 10.0)
    gate[0] = True                                                          # paused: the device goes on, nothing is kept
    _call(capture, 2, 10.1)
    _call(capture, 3, 10.2)
    gate[0] = False
    _call(capture, 4, 25.0)                                                 # resumed 14.8 s later: not a hole
    _call(capture, 5, 25.1)
    assert _blocks(q, marks=True) == [("afresh",), ("block", 1, 1600), ("afresh",), ("block", 4, 1600), ("block", 5, 1600)]
    for when in (None, 0.0, float("nan"), -3.0):                            # no ADC time from this host API
        capture = mt.Capture(q, [False], overflows)
        for k in range(4):
            _call(capture, k + 1, when, overflow=True)
        assert _blocks(q, marks=True) == [("afresh",), ("block", 1, 1600), ("afresh",), ("block", 2, 1600),
                                          ("afresh",), ("block", 3, 1600), ("afresh",), ("block", 4, 1600)]
        assert capture.overflowed == capture.unexplained == 4 and not capture.measured
    assert overflows == [16]
    capture = mt.Capture(q, [False], overflows)                             # a block without one between two with one
    for k, adc in enumerate((5.0, 0.0, 9.0, 9.1)):
        _call(capture, k + 1, adc)
    assert [kind for kind, *_ in _blocks(q)] == ["block"] * 4 and capture.measured
    assert mt.adc_time(None) == mt.adc_time(SimpleNamespace()) == 0.0 and mt.adc_time(SimpleNamespace(inputBufferAdcTime=2.5)) == 2.5


def test_only_core_audios_adc_times_are_trusted_and_a_clock_step_fills_two_seconds_at_most():
    """WASAPI works its ADC time out in the callback from the clock when it runs (pa_win_wasapi.c; ALSA likewise): a
    callback 120 ms late, then the catch-up burst of 10 ms packets, looks like a hole there although every frame came.
    Not trusted, such a stream fills nothing and counts as unmeasured (its overflows are told). Core Audio's time is the
    hardware's (pa_mac_core.c): trusted. A device clock that steps by an hour inserts no hour of silence."""
    import queue
    q = queue.Queue()
    late = mt.Capture(q, [False], [0], trusted=False)
    adc = 40.0
    for k in range(20):                                                     # WASAPI shared mode: 10 ms packets
        _call(late, 1, adc + (0.12 if k == 8 else 0.0), frames=160)        # packet 8 read 120 ms late, then caught up
        adc += 0.01
    assert [kind for kind, *_ in _blocks(q)] == ["block"] * 20 and not late.measured
    clock = [100.0]
    step = mt.Capture(q, [False], [0], clock=lambda: clock[0])
    _call(step, 1, 7.0)
    clock[0] += 0.1                                                         # 0.1 s later the device's clock says +1 h
    _call(step, 2, 7.0 + 3600.0)
    assert _blocks(q) == [("block", 1, 1600), ("lost", int(round((0.1 + mt.LOST_SLACK_S) * RATE))), ("block", 2, 1600)]

    def sd(api, broken=False):
        def devices(device=None, kind=None):
            if broken:
                raise ValueError("no input device")
            return {"name": "mic", "hostapi": 2}
        return SimpleNamespace(query_devices=devices, query_hostapis=lambda index: {"name": api} if index == 2 else {})
    assert mt.adc_trusted(sd("Core Audio"), None) and mt.adc_trusted(sd("Core Audio"), 3)
    assert not any(mt.adc_trusted(sd(api), None) for api in ("Windows WASAPI", "ALSA", "MME", "Windows DirectSound"))
    assert not mt.adc_trusted(sd("Core Audio", broken=True), None) and not mt.adc_trusted(SimpleNamespace(), None)


def test_record_on_wasapi_fills_no_hole_and_says_the_overflows(monkeypatch, tmp_path):
    """The same hole of 0.4 s that Core Audio's times fill (test_record_fills_a_hole_...) is not filled on WASAPI:
    the overflows are told instead."""
    def script(self, k):
        return k + 1, 1600, 1000.0 + 0.1 * k + (0.4 if k >= 21 else 0.0), k in (21, 30)
    _scripted(monkeypatch, tmp_path, script, api="Windows WASAPI")
    notes = []
    folder, wav, _ = mt.record("x", 5 / 3600, None, notes=notes)
    assert _zero_runs(_samples(wav)) == []
    assert [n for n in notes if "lost" in n or "overflowed" in n] == [
        "The microphone input overflowed 2 times: some audio may be missing"]


def test_the_lost_audio_notes_one_a_minute_and_a_summary_and_no_double_fill_after_the_wall_clock_fill():
    log = mt.LostLog("The microphone")
    assert log.hole(int(0.5 * RATE), 10 * RATE) == 8000
    assert log.hole(int(0.3 * RATE), 20 * RATE) == 4800
    assert log.hole(int(0.4 * RATE), 50 * RATE) == 6400
    assert log.due(59 * RATE) == [], "a minute is told once it is over"
    assert log.due(60 * RATE) == ["[00:00:10] The microphone lost 1.2 s of audio in 3 places between here and 00:01:00 "
                                  "(the computer was busy); the gaps were filled with silence"]
    assert log.due(61 * RATE) == [], "told once"
    log.filled(2 * RATE)                                                    # the wall-clock fill wrote 2 s of a stall
    assert log.hole(3 * RATE, 70 * RATE) == RATE, "only the second it had not written, and that second is told"
    log.filled(5 * RATE)
    assert log.hole(3 * RATE, 80 * RATE) == 0, "all of it written (and told) already"
    log.filled(2 * RATE)
    log.afresh()                                                            # a block that started afresh came after it
    assert log.hole(2 * RATE, 90 * RATE) == 2 * RATE
    assert log.due(100 * RATE) == [] and log.due(100 * RATE, final=True) == [
        "[00:01:10] The microphone lost 3.0 s of audio in 2 places between here and 00:01:40 (the computer was busy); "
        "the gaps were filled with silence"]
    lost = "The microphone lost 4.2 s of audio in 5 places (the computer was busy); the gaps were filled with silence"
    assert log.summary(0) == [lost], "what the wall-clock fill told (its own note) is not told again; the rest is"
    assert log.summary(200) == [lost, "The microphone input overflowed 200 times: some audio may be missing"], \
        "overflows no hole accounts for (Capture.unexplained) are told beside the holes"
    quiet = mt.LostLog("The computer's sound")
    assert quiet.summary(0) == []
    assert quiet.summary(3) == ["The computer's sound input overflowed 3 times: some audio may be missing"]
    assert mt.LostLog("The microphone").summary(1) == ["The microphone input overflowed 1 time: some audio may be missing"]
    one = mt.LostLog("The microphone")
    one.hole(int(0.4 * RATE), int(2.1 * RATE))
    assert one.summary(0) == ["The microphone lost 0.4 s of audio in 1 place (the computer was busy); the gap was "
                              "filled with silence"]
    assert [mt.lost_length(s) for s in (0.4, 9.96, 12.4, 185.0)] == ["0.4 s", "10 s", "12 s", "3 min 5 s"]
    last = mt.LostLog("The microphone")                                     # the recording ends at 00:02:10
    last.hole(int(0.4 * RATE), 121 * RATE)
    last.hole(int(0.4 * RATE), 125 * RATE)
    assert last.due(130 * RATE, final=True) == [
        "[00:02:01] The microphone lost 0.8 s of audio in 2 places between here and 00:02:10 (the computer was busy); "
        "the gaps were filled with silence"], "the last minute ends where the recording does"


def test_a_block_that_comes_late_after_a_wall_clock_fill_keeps_its_credit_for_the_hole_after_it():
    """A callback held up for seconds (another thread kept the GIL): the record loop's wall-clock fill writes 3 s of
    silence first; then the block captured before the gap comes, following the block before it; then the block after
    the gap shows the hole of 3.2 s. Only the 0.2 s the fill had not written is filled, and only those 0.2 s are told
    as lost audio (the fill's own note told its 3 s; 25f7682 let that late block take the credit: the whole hole was
    filled a second time)."""
    log = mt.LostLog("The microphone")
    log.filled(3 * RATE)
    log.block(1600)                                                         # the late block: captured before the gap
    assert log.hole(int(3.2 * RATE), 10 * RATE) == int(0.2 * RATE)
    assert log.due(0, final=True) == ["[00:00:10] The microphone lost 0.2 s of audio here (the computer was busy); the "
                                      "gap was filled with silence"]
    assert log.summary(0) == ["The microphone lost 0.2 s of audio in 1 place (the computer was busy); the gap was "
                              "filled with silence"], "the rest, not the 3 s the fill told"
    jitter = mt.LostLog("The microphone")                                   # a rest within the clocks' jitter
    jitter.filled(int(2.43 * RATE))
    assert jitter.hole(int(2.46 * RATE), 40 * RATE) == int(2.46 * RATE) - int(2.43 * RATE), "written all the same"
    assert jitter.due(0, final=True) == [] and jitter.summary(0) == [], "not told as 'lost 0.0 s'"
    late = mt.LostLog("The microphone")                                     # only late, nothing lost: the credit goes
    late.filled(RATE)                                                       # once as much audio came late as was filled
    for _ in range(10):
        late.block(1600)
    assert late.hole(int(0.5 * RATE), 20 * RATE) == int(0.5 * RATE), "a later hole is filled and told in full"
    assert late.summary(0) == ["The microphone lost 0.5 s of audio in 1 place (the computer was busy); the gap was "
                               "filled with silence"]


def test_overflows_while_paused_or_with_a_hole_are_not_told_as_missing_audio():
    """An overflow while paused (nothing is recorded then), and one that comes with a hole that was filled, or one
    callback after it, is no unexplained overflow; one with no hole near it is."""
    import queue
    q = queue.Queue()
    gate = [False]
    capture = mt.Capture(q, gate, [0])
    _call(capture, 1, 10.0)
    gate[0] = True
    _call(capture, 2, 10.1, overflow=True)                                  # paused
    gate[0] = False
    _call(capture, 3, 30.0)
    _call(capture, 4, 30.5)                                                 # a hole of 0.4 s ...
    _call(capture, 5, 30.6, overflow=True)                                  # ... said one callback late
    _call(capture, 6, 30.7)
    _call(capture, 7, 30.8, overflow=True)                                  # no hole near it: too short to see
    assert capture.overflowed == 3 and capture.unexplained == 1, (capture.overflowed, capture.unexplained)


def test_the_cap_uses_portaudios_callback_time_so_a_callback_held_up_still_fills_the_whole_hole():
    """The callback of the block before the hole ran 3 s late (it waited for the GIL), so the clock read in it is late
    too; PortAudio's currentTime is read before that wait. The hole of 3 s is filled whole; with the clock alone the
    cap (time since the callback before + 2 s) would have cut it to about 2 s."""
    import queue
    q = queue.Queue()
    clock = [500.0]
    capture = mt.Capture(q, [False], [0], clock=lambda: clock[0])
    _call(capture, 1, 7.0, now=7.01)
    clock[0] += 3.0                                                         # the Python callback of block 1 ran 3 s late
    _call(capture, 2, 7.1, now=7.11)                                        # and block 2's at once after it
    clock[0] += 0.01
    _call(capture, 3, 10.2, now=10.21)                                      # 3 s lost between block 2 and block 3
    assert _blocks(q) == [("block", 1, 1600), ("block", 2, 1600), ("lost", 3 * RATE), ("block", 3, 1600)]
    _call(capture, 4, 10.3 + 3600.0, now=10.32)                             # a device time that steps by an hour
    assert _blocks(q) == [("lost", int(round((0.11 + mt.LOST_SLACK_S) * RATE))), ("block", 4, 1600)], \
        "capped by currentTime too"


class _Scripted:
    """sounddevice.InputStream as a script: `script(stream, k)` gives the k-th callback's (value, frames, adc or None,
    overflow[, currentTime]), or None for a turn without a block; a turn takes `every` seconds. `opened` lists every stream opened."""
    def __init__(self, samplerate, channels, dtype, device, callback, **kw):
        self.device, self.callback, self.stop_flag = device, callback, threading.Event()
        self.opened.append(self)
        self.number = len(self.opened)

    def start(self):
        self.started = time.monotonic()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        import numpy as np
        k = 0
        while not self.stop_flag.is_set():
            step = self.script(k)
            if step is not None:
                value, frames, adc, overflow, *now = step
                k += 1
                when = None if adc is None else SimpleNamespace(inputBufferAdcTime=adc, **({"currentTime": now[0]} if now else {}))
                self.callback(np.full((frames, 1), value, dtype="int16"), frames, when,
                              SimpleNamespace(input_overflow=overflow))
            time.sleep(self.every)

    def stop(self):
        self.stop_flag.set()
        self.thread.join(1)

    def close(self):
        pass


def _scripted(monkeypatch, tmp_path, script, every=0.01, api="Core Audio"):
    """`api`: the host API every device belongs to (adc_trusted: only Core Audio's ADC times are the hardware's)."""
    _fake_recording(monkeypatch, tmp_path)
    stream = type("Stream", (_Scripted,), {"script": script, "every": every, "opened": []})
    monkeypatch.setitem(sys.modules, "sounddevice", SimpleNamespace(
        InputStream=stream, query_devices=lambda device=None, kind=None: {"name": "mic", "hostapi": 0},
        query_hostapis=lambda index=None: {"name": api}))
    return stream


def _samples(wav):
    import soundfile as sf
    return sf.read(str(wav), dtype="int16")[0].reshape(-1)


def _zero_runs(data):
    """The runs of zero samples in data: [(start, length)]."""
    import numpy as np
    zero = np.concatenate([[0], (data == 0).astype("int8"), [0]])
    edges = np.flatnonzero(np.diff(zero))
    return [(int(a), int(b - a)) for a, b in zip(edges[::2], edges[1::2])]


def test_record_fills_a_hole_with_silence_in_the_file_and_the_live_feed_alike_and_tells_it(monkeypatch, tmp_path, capsys):
    """0.4 s lost between block 21 and block 22 (and the overflow said with it): 6400 zero samples between them in
    audio.wav and in what the live worker is fed, a timed note at 00:00:02 and a summary at the stop, and @@STAT sys
    still counts the overflow."""
    import numpy as np

    def script(self, k):                                                    # 0.1 s blocks, ten times as fast as real time
        return k + 1, 1600, 1000.0 + 0.1 * k + (0.4 if k >= 21 else 0.0), k == 21
    _scripted(monkeypatch, tmp_path, script)
    fed, workers = [], []

    class FeedTrack:
        def __init__(self, *a, **k):
            pass

        def feed(self, block):
            fed.append(np.asarray(block).reshape(-1).copy())

    class Worker:
        def __init__(self, tracks, **k):
            self.tracks = tracks
            workers.append(self)

        def start(self):
            pass

        def stop(self):
            pass
    monkeypatch.setattr(mt, "LiveTrack", FeedTrack)
    monkeypatch.setattr(mt, "LiveWorker", Worker)
    monkeypatch.setattr(mt, "EVENTS", True)
    notes = []
    folder, wav, _ = mt.record("x", 5 / 3600, None, live={}, notes=notes)
    data = _samples(wav)
    assert _zero_runs(data) == [(21 * 1600, 6400)], _zero_runs(data)
    assert (data[21 * 1600 - 1], data[21 * 1600 + 6400]) == (21, 22), "between block 21 and block 22"
    assert np.array_equal(np.concatenate(fed), data), "the live feed is the file"
    lost = [n for n in notes if "lost" in n]
    assert lost == ["[00:00:02] The microphone lost 0.4 s of audio here (the computer was busy); the gap was filled with silence",
                    "The microphone lost 0.4 s of audio in 1 place (the computer was busy); the gap was filled with silence"]
    out = capsys.readouterr().out
    assert all(f"@@NOTE\t{n}\n" in out for n in lost) and "overflowed" not in out
    assert workers[0].overflows == [1], "the count @@STAT sys audio_overflows reads"
    assert mt.header_notes(lost)[0] == {"t": 2, "note": lost[0][11:]}, "placed at its time in the transcript"


def test_record_fills_nothing_for_jitter_and_without_adc_times_only_says_the_overflows(monkeypatch, tmp_path):
    def jitter(self, k):
        return k + 1, 1600, 300.0 + 0.1 * k + (0.03 if k % 3 == 1 else 0.0), False
    _scripted(monkeypatch, tmp_path, jitter)
    notes = []
    folder, wav, _ = mt.record("x", 4 / 3600, None, notes=notes)
    assert _zero_runs(_samples(wav)) == [] and not [n for n in notes if "lost" in n or "overflowed" in n]
    for adc in (None, 0.0):
        def no_adc(self, k, adc=adc):
            return k + 1, 1600, adc, k in (5, 9, 13)
        _scripted(monkeypatch, tmp_path, no_adc)
        notes = []
        folder, wav, _ = mt.record("x", 4 / 3600, None, notes=notes)
        data = _samples(wav)
        assert _zero_runs(data) == [] and len(data) % 1600 == 0, "nothing filled"
        assert [n for n in notes if "lost" in n or "overflowed" in n] == [
            "The microphone input overflowed 3 times: some audio may be missing"]


def test_a_stall_the_wall_clock_fill_has_written_is_not_filled_again_when_the_blocks_come_back(monkeypatch, tmp_path):
    """Three blocks, then nothing for 3 s of wall clock: record()'s wall-clock fill writes about 2.2 s of silence (and
    says so). The first block after it shows a hole of 4 s: only the rest of the 4 s is written, and only that rest is
    told as lost audio, so the two notes add up to the silence written."""
    def script(self, k):
        if k < 3:
            return k + 1, 1600, 100.0 + 0.1 * k, False
        if time.monotonic() - self.started < 3.0:
            return None                                                     # the device delivers nothing for a while
        return k + 1, 1600, 100.0 + 0.1 * k + 4.0, False
    _scripted(monkeypatch, tmp_path, script)
    notes = []
    folder, wav, _ = mt.record("x", 10 / 3600, None, notes=notes)
    filled = [n for n in notes if n.startswith("A gap of")]
    assert len(filled) == 1, notes
    assert _zero_runs(_samples(wav)) == [(3 * 1600, 4 * RATE)], "4 s of silence in all, not 4 s more"
    _told_the_rest(notes, 4.0)


def _told_the_rest(notes, hole):
    """The wall-clock fill told its part (over 2 s, "A gap of 2 s ..."); the rest of a `hole` s long hole is told as lost
    audio, once in the minute's timed note and once in the summary, with the same length: under hole - 2 s, not 0."""
    gap = [n for n in notes if n.startswith("A gap of")]
    assert len(gap) == 1 and "too busy" in gap[0], notes
    lost = [n for n in notes if " lost " in n]
    assert len(lost) == 2 and lost[0].startswith("[") and lost[1].startswith("The microphone lost"), notes
    rest = {float(n.split(" lost ")[1].split(" s of audio")[0]) for n in lost}
    assert len(rest) == 1 and 0 < rest.pop() < hole - 2.0, notes


@posix_signals
def test_a_pause_is_not_lost_audio(monkeypatch, tmp_path):
    """The device's clock runs on while the recording is paused: the block after the resume is no hole."""
    def script(self, k):
        return k % 30000 + 1, 1600, 20.0 + 0.1 * k, False
    _scripted(monkeypatch, tmp_path, script)
    notes = []
    threading.Timer(0.3, lambda: os.kill(os.getpid(), signal.SIGUSR2)).start()
    threading.Timer(0.9, lambda: os.kill(os.getpid(), signal.SIGUSR2)).start()
    folder, wav, _ = mt.record("x", 12 / 3600, None, notes=notes)
    assert [n for n in notes if "Paused here" in n] and not [n for n in notes if "lost" in n]
    assert _zero_runs(_samples(wav)) == []


def test_many_holes_give_one_note_a_minute_and_a_summary_that_adds_them_up(monkeypatch, tmp_path):
    """A starved recording: a hole of 1 s after every tenth 0.5 s block. One timed note per minute of recording (at its
    first hole, with its seconds and places), not one per hole; the summary is their sum. A minute's note is told once
    that minute is over, while the recording goes on (the app shows it then), not only at the stop."""
    notes, during = [], []

    def script(self, k):
        if k == 150 and not during:                                         # about 90 s recorded: minute 0 is over
            told = any(n.startswith("[00:00:") and "lost" in n for n in notes)
            if not told and time.monotonic() - self.started < 4:
                return None                                                 # the device waits for the loop's next turn
            during.append(told)
        return k % 30000 + 1, 8000, 500.0 + 0.5 * k + (k // 10) * 1.0, False
    _scripted(monkeypatch, tmp_path, script, every=0.005)
    folder, wav, _ = mt.record("x", 130 / 3600, None, notes=notes)
    assert during == [True], "minute 0's note was told while the recording went on"
    timed = [n for n in notes if n.startswith("[") and "lost" in n]
    assert timed[:2] == [
        "[00:00:05] The microphone lost 10 s of audio in 10 places between here and 00:01:00 (the computer was busy); the gaps were filled with silence",
        "[00:01:05] The microphone lost 10 s of audio in 10 places between here and 00:02:00 (the computer was busy); the gaps were filled with silence"]
    minutes = [int(n[1:3]) * 60 + int(n[4:6]) for n in timed]
    holes = _zero_runs(_samples(wav))
    assert minutes == sorted({start // RATE // 60 for start, _ in holes}), "one per minute that lost audio"
    places = sum(int(n.split(" in ")[1].split(" place")[0]) if " in " in n else 1 for n in timed)
    summary = [n for n in notes if n.startswith("The microphone lost")]
    assert summary == [f"The microphone lost {mt.lost_length(places)} of audio in {places} places (the computer was busy); "
                       "the gaps were filled with silence"], (summary, places)
    assert len(_zero_runs(_samples(wav))) == places


def test_a_callback_held_up_past_the_wall_clock_fill_does_not_fill_the_hole_twice(monkeypatch, tmp_path):
    """Real time: 0.1 s blocks. The callback of block 20 is held up 3.2 s (in the Mac, a thread keeping the GIL), so
    record()'s loop sees nothing for that long and fills about 2 to 3 s by the wall clock; then block 20 (captured
    before the gap) comes late, then block 21 shows the 3.2 s the device dropped meanwhile. In all 3.2 s of silence is
    written, not 3.2 s plus the wall-clock fill, block 21 lands where it belongs, and nothing is told twice: the
    wall-clock fill's note tells its part, the lost-audio notes the rest."""
    def script(self, k):
        if k == 20:
            self.__dict__.setdefault("held", time.monotonic())
            if time.monotonic() - self.held < 3.2:
                return None
        adc = 1000.0 + 0.1 * k + (3.2 if k >= 21 else 0.0)
        return k % 30000 + 1, 1600, adc, False, adc + 0.01
    _scripted(monkeypatch, tmp_path, script, every=0.1)
    notes = []
    folder, wav, _ = mt.record("x", 7 / 3600, None, notes=notes)
    data = _samples(wav)
    runs = _zero_runs(data)
    assert sum(length for _, length in runs) == int(round(3.2 * RATE)), (runs, notes)
    start = int(data.tolist().index(22))                                     # block 21 (value 22)
    assert start == 21 * 1600 + int(round(3.2 * RATE)), "on the device's timeline: after 2.1 s of blocks and 3.2 s lost"
    _told_the_rest(notes, 3.2)


def test_both_streams_of_a_call_are_watched_each_on_its_own(monkeypatch, tmp_path):
    def script(self, k):
        hole = 0.4 if self.device == 3 and k >= 21 else 0.0                 # only the computer's sound loses 0.4 s
        return k + 1, 1600, 1000.0 + 0.1 * k + hole, False
    _scripted(monkeypatch, tmp_path, script)
    notes = []
    folder, mic, system = mt.record("x", 5 / 3600, None, 3, notes=notes)
    assert _zero_runs(_samples(mic)) == [] and _zero_runs(_samples(system)) == [(21 * 1600, 6400)]
    assert [n for n in notes if "lost" in n] == [
        "[00:00:02] The computer's sound lost 0.4 s of audio here (the computer was busy); the gap was filled with silence",
        "The computer's sound lost 0.4 s of audio in 1 place (the computer was busy); the gap was filled with silence"]


def test_a_reopened_microphone_starts_afresh(monkeypatch, tmp_path):
    """The microphone stops after 3 s; record() fills the stall by the wall clock and reopens it, and the new stream's
    clock is another one (here 5000 s on): its first block is no hole of 5000 s."""
    def script(self, k):
        if self.number == 1:
            return (k + 1, 1600, 100.0 + 0.1 * k, False) if k < 30 else None
        return k + 1, 1600, 5000.0 + 0.1 * k, False
    stream = _scripted(monkeypatch, tmp_path, script)
    notes = []
    folder, wav, _ = mt.record("x", 12 / 3600, None, notes=notes)
    assert len(stream.opened) == 2 and any("trying to reopen it" in n for n in notes)
    assert not [n for n in notes if "lost" in n] and _seconds(wav) < 30, (notes, _seconds(wav))
