#!/usr/bin/env python3
"""meeting-transcriber: record or load audio -> multilingual transcript (text file) -> translations (text files)."""
import argparse
import collections
import functools
import hashlib
import json
import os
import queue
import re
import struct
import subprocess
import sys
import threading
import time
import unicodedata
from datetime import datetime
from types import SimpleNamespace
from difflib import SequenceMatcher
from pathlib import Path

RATE = 16000
CHUNK_S = 30          # Whisper's native window: a chunk never exceeds it
MIN_S = 5             # a chunk closes at the next pause once it is this long (language is detected per chunk)
# How finely speech is cut before each language decision: (a chunk closes at the next pause once it is this many
# seconds long, a pause of this many milliseconds splits speech). Finer follows quick back-and-forth between
# languages, costs more time (every chunk is a full Whisper window) and gives the detector less audio to judge from.
GRANULARITY = {"coarse": (15, 1000), "normal": (MIN_S, 700), "fine": (2, 350), "finest": (1, 200)}
# adaptive: cut like normal, then re-cut a chunk at the finest settings when its language probabilities look mixed (a
# switch inside the chunk): the finer cuts, and their cost, go only where a switch is likely. See decode_chunk.
GRANULARITY["adaptive"] = GRANULARITY["normal"]
AUTO_GRANULARITY = ("adaptive", "finest")  # "auto": adaptive with no spoken language given, finest when several are chosen (one: normal)
LIVE_CLOSE_S = 3      # live: a stretch of speech shorter than the chunk minimum is decoded once this much silence has followed it
# Adaptive thresholds, measured (10-min en/ru/de dialogue + its English-only twin, turbo): Whisper's chunk-level probabilities
# understate a minority language badly (median 0.94 / 0.046 on truly mixed chunks), so the trigger has to be tight: at 0.99 / 0.03
# it fires on 79 % of the mixed chunks and on 1 of 35 single-language ones; at 0.8 / 0.15 it caught 25 % and lost 48 sentences.
SPLIT_CONF = 0.99     # adaptive: a chunk whose best language is below this, ...
SPLIT_SECOND = 0.03   # ... or whose second-best is above this, is re-cut at the finest settings
# Measured (PR0, 10-min three-language dialogue, large-v3-turbo): normal loses 68 of 167 sentences (WER 50 %), fine 18 (21 %),
# finest 4 (11 %); with 0.25 s gaps between speakers only finest tags anything right. finest costs 1.5x the chunks of fine.
# Adaptive, automatic mode (step 0 of 1.9.2): 11 lost, WER 15 %, every tag right, at 0.96x realtime on that dialogue (finest:
# 0.95x) and 0.35x on its English-only twin (normal: 0.35x, fine: 0.56x).


def resolve_granularity(granularity, languages):
    """'auto' -> 'finest' with several spoken languages (they alternate, often within 0.3 s), 'normal' with one (it is forced:
    nothing to detect), else 'adaptive' (detected, re-cut where a chunk sounds mixed); a preset name stays."""
    if granularity in (None, "auto"):
        return AUTO_GRANULARITY[1] if len(languages) > 1 else "normal" if languages else AUTO_GRANULARITY[0]
    if granularity not in GRANULARITY:
        raise ValueError(f"unknown granularity {granularity!r}; use auto, " + ", ".join(GRANULARITY))
    return granularity

LOW_CONF = 0.5        # below this the language tag is shown as a guess: [ru?]
UNLISTED_CONF = 0.7   # a language outside the chosen list wins a chunk when Whisper is at least this sure of it
UNLISTED_SURE = 0.95  # under this the best listed language is decoded too and the likelier decode kept (decode_unit)


def only_listed():
    """MT_ONLY_LISTED=1: with several chosen languages, a language outside the list never wins a chunk, however sure
    Whisper is (made-up text on noise often comes in a language nobody spoke, and Whisper is sure of it). Off by
    default: a real line in an unlisted language is then decoded in a listed one, that is translated by Whisper."""
    return os.environ.get("MT_ONLY_LISTED", "").strip().lower() in ("1", "true", "yes", "on")
ETA_AFTER = 5         # chunks decoded before an estimate of the remaining time is given (the per-chunk time varies by ~6 %)
BATCH = 80            # lines per translation request (keeps the reply well inside max_tokens)
DATA = Path(os.environ.get("MT_HOME", Path(__file__).parent / "data"))
VERSION = (Path(__file__).parent / "VERSION").read_text().strip()
WHISPER = os.environ.get("MT_WHISPER_MODEL", "large-v3-turbo")
# The Claude model that translates (--claude-model, MT_CLAUDE_MODEL): any model id the API knows. CLAUDE_MODELS are the
# ones the Mac app's menu offers (ClaudeModel in JobSettings.swift: the two lists must stay equal), the default first.
CLAUDE_DEFAULT = "claude-sonnet-5-5"
CLAUDE_MODELS = (CLAUDE_DEFAULT, "claude-sonnet-5-6", "claude-opus-5-6", "claude-opus-5-5", "claude-haiku-5-5", "claude-fable-5-2")
CLAUDE = os.environ.get("MT_CLAUDE_MODEL") or CLAUDE_DEFAULT
# How long Claude thinks before it answers (--claude-effort, MT_CLAUDE_EFFORT; the API's output_config.effort). "" sends
# none: the model's own default (medium on Sonnet 5.6, Opus 5.6, Opus 5.5 and Haiku 5.5, high on the others). At xhigh
# and max the thinking may take far more tokens: the reply gets room for CLAUDE_LONG_TOKENS and is streamed (the SDK
# refuses a request that long without streaming).
CLAUDE_EFFORTS = ("low", "medium", "high", "xhigh", "max")
CLAUDE_LONG_EFFORTS = ("xhigh", "max")
CLAUDE_TOKENS, CLAUDE_LONG_TOKENS = 16000, 64000
# Offline translation: NLLB-200 (Meta, ~200 languages) converted for CTranslate2 by the OpenNMT project. The licence is
# CC-BY-NC 4.0 (non-commercial). MT_NLLB_MODEL can name a smaller one, e.g. JustFrederik/nllb-200-distilled-600M-ct2-int8.
NLLB = os.environ.get("MT_NLLB_MODEL", "OpenNMT/nllb-200-distilled-1.3B-ct2-int8")
# The second offline translator, TranslateGemma 12B on the Apple GPU (see gemma_code); --translator gemma chooses it.
GEMMA = os.environ.get("MT_GEMMA_MODEL", "mlx-community/translategemma-12b-it-4bit")
# The third, Hy-MT3 7B on the Apple GPU (see hy_code); --translator hy chooses it. Unset, MT_HY_MODEL means the pinned and
# checked files of HY_FILES; set, a Hugging Face repo id or a local folder, loaded as it is.
HY_DEFAULT = "netprojects/Hy-MT3-7B-MLX-4bit"
HY = os.environ.get("MT_HY_MODEL") or HY_DEFAULT
TRANSLATOR = os.environ.get("MT_TRANSLATOR", "nllb")     # the offline translator: nllb, gemma or hy
EVENTS = os.environ.get("MT_EVENTS") == "1"   # the Mac app sets this: machine-readable "@@KIND<TAB>fields" lines on stdout
# The output folder (the app's "Output" box): without --out, every result goes to a subfolder of it named after the hour
# the meeting began (`26-11-22 14`: yy-mm-dd hh), the transcript, the translations and the recording's audio together.
OUT = Path(os.environ["MT_OUT"]).expanduser() if os.environ.get("MT_OUT") else None
FFMPEG_DIR = DATA.parent / "ffmpeg"          # where the engine keeps ffmpeg and ffprobe when the system has none
MODELS_DIR = DATA.parent / "models"          # the speaker-separation models (about 47 MB, fetched once)
MAX_HOURS = 8         # the longest recording; the default is 4 h
SILENT_PEAK = 0.002   # a track whose loudest sample stays below this was silent (nothing playing, wrong device)
REOPEN_S = 5          # seconds between attempts to reopen a microphone that stopped
NOTICE_S = 600        # a notice this long before a recording stops at its limit
EXTEND_S = 3600       # what one SIGUSR1 (the app's "Extend") adds to a running recording
# The live worker's scheduler (LiveWorker.step): speech first, the translation one token (or one load slice, one NLLB
# batch) at a time between two decodes, so a line is never held up by a translation (1.13.0).
CUT_EVERY_S = 1.0     # how often the worker looks for chunks to close, as its idle wait did before
LIVE_TR_BEHIND_S = 30  # a live translation more than this behind the audio: the older chunks are left to the final pass
LIVE_TR_DUTY = 0.8    # the share of the trailing minute the live translator may spend; above it no new job starts
LIVE_DRAIN_S = 90     # after the stop, the pending chunks are decoded for at most this long (the app waits 120 s)
STAT_SYS_EVERY_S = 2.0   # @@STAT sys: the process's CPU and memory, this often
STAT_QUEUE_EVERY_S = 1.0  # @@STAT queue: the live translator's queue, this often
LOAD_SLICE_BYTES = 256 << 20   # the live worker evaluates a model's weights in slices of at most this many bytes
DOWNLOAD_STAGE_EVERY_S = 2.0   # a job's model download: its STAGE again with the GB so far, this often


def _cache_mb(value):
    """MT_MLX_CACHE_MB: a whole number of MB (0: no cache); anything else is 1024, with a warning (not a crash)."""
    if value is None:
        return 1024
    if value.strip().isdigit():
        return int(value)
    print(f"MT_MLX_CACHE_MB={value!r} is not a whole number of MB: 1024 is used", file=sys.stderr)
    return 1024


MLX_CACHE_MB = _cache_mb(os.environ.get("MT_MLX_CACHE_MB"))   # the MLX buffer cache of a live process, at most


def claude_effort(value, source="MT_CLAUDE_EFFORT"):
    """An effort as CLAUDE_EFFORT keeps it: one of CLAUDE_EFFORTS, or "" (none sent: the model's default) for nothing,
    "default" or anything else, the last with a warning (not a crash)."""
    value = (value or "").strip().lower()
    if value in ("", "default") or value in CLAUDE_EFFORTS:
        return "" if value == "default" else value
    print(f"{source}={value!r} is not an effort ({', '.join(CLAUDE_EFFORTS)}): the model's default is used", file=sys.stderr)
    return ""


CLAUDE_EFFORT = claude_effort(os.environ.get("MT_CLAUDE_EFFORT"))


def _business_env(value):
    """MT_BUSINESS: "1" is business use; unset, empty or "0" is personal use. Any other value is business use too, with a
    warning: a licence switch that is mistyped ("true", "yes") must not let NLLB-200 run."""
    if value is None or value.strip() in ("", "0"):
        return False
    if value.strip() != "1":
        print(f"MT_BUSINESS={value!r} is not 1 or 0: taken as business use (only 0, empty or unset is personal use)", file=sys.stderr)
    return True


# Business use (MT_BUSINESS=1, or --business on a command; the Mac app sets the variable while its "Business use" tick is
# on): NLLB-200, whose licence is non-commercial, is never downloaded, loaded or run, by any path. Offline translation is
# then Hy-MT3's or TranslateGemma's alone (a line in a language the model lacks stays untranslated, with a note); Claude
# and the transcription are unchanged. Personal use (off) is as before.
BUSINESS = _business_env(os.environ.get("MT_BUSINESS"))
NLLB_NOT_USED = ("NLLB-200 is not used in business use (MT_BUSINESS=1 or --business): its licence, CC-BY-NC 4.0, is "
                 "non-commercial")
NLLB_REFUSED = NLLB_NOT_USED + (". Translate with Claude (leave out --offline) or, on Apple silicon, with --translator hy "
                                "or --translator gemma.")


class BusinessUseError(RuntimeError):
    """NLLB-200 was asked for in business use: refused, never a fallback."""


def business_use():
    """Whether this run is business use (MT_BUSINESS=1 or --business). Read when called (--business sets BUSINESS in
    main(), the tests with monkeypatch)."""
    return BUSINESS


def no_nllb_in_business_use():
    """The last guard before NLLB-200 is downloaded or loaded (get_nllb, _load_nllb, fetch_model): in business use it
    raises. Every path that would reach NLLB is stopped before with its own refusal or note; this one catches a path
    that was missed, so that it fails instead of running NLLB."""
    if business_use():
        raise BusinessUseError(NLLB_REFUSED)


def refuse_business(text):
    """A refusal of business use before any work starts: "error: <text>" on stderr, exit code 2."""
    print(f"error: {text}", file=sys.stderr, flush=True)
    sys.exit(2)


# One event line at a time on stdout: the live worker's thread and the main thread both send events, and print() writes
# a line and its newline separately, so two of them at once could glue ('@@CLEAR@@LEVEL\t0.25', which the app reads as
# text and loses the CLEAR). ev() writes the whole line in one write(), which is what fixes that on CPython's own stdout;
# the lock keeps a line whole on a stdout that writes in pieces too (a wrapper, a free-threaded build), as the test
# test_events_of_two_threads_never_glue_into_one_line checks. Reentrant: a signal handler runs on the main thread,
# possibly while it is inside ev().
EV_LOCK = threading.RLock()
_STAGE = [None]              # the last @@STAGE this process sent: a job that paused for a recording sends it again (1.15.1)


def ev(kind, *fields):
    if kind == "DONE":
        # The work is done: from here on an end of stdin (a front end that closes the pipe on @@DONE) or a late stop or
        # cancel on the control channel changes nothing, as main()'s finally makes it once run() returns. Put in place
        # before the line is printed, so that a close answering it cannot come first and end the process as SIGTERM.
        CONTROL.listen({verb: (lambda: None) for verb in (*CONTROL_VERBS, "eof")})
    clean = [re.sub(r"[\t\r\n]", " ", str(f)) for f in fields]   # only these split a line; other spaces (U+202F ...) are kept
    if kind == "STAGE":
        _STAGE[0] = clean[0] if clean else ""
    line = "@@" + "\t".join([kind, *clean]) + "\n"
    with EV_LOCK:                                      # the whole line in one write, then flushed (see EV_LOCK)
        sys.stdout.write(line)
        sys.stdout.flush()


def note(text):
    """Something the user should see at once (not just in a log): an event for the app, a stderr line otherwise."""
    if EVENTS:
        ev("NOTE", text)
    else:
        print(text, file=sys.stderr)


# Telemetry: "@@STAT<TAB>kind<TAB>{json}" (chunk, tr, trskip, queue, model, sys), for the app's telemetry column only.
# Nothing of it goes into a line, the checkpoint, a file or a NOTE. Seconds are rounded to 0.1, fractions to 0.01;
# strings are cut at 200 characters, and shortened further when a line would be over STAT_LINE_BYTES; a field that is
# None is left out (the app reads a missing key as unknown).
STAT_FINE = frozenset(("progress", "duty", "duty_speech", "duty_tr", "lp", "cr"))
STAT_LINE_BYTES = 1024       # a whole @@STAT line, at most (the app reads up to 4096)


def _stat_value(key, value):
    if value is None or isinstance(value, (bool, int)):
        return value
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return None
        return round(value, 2 if key in STAT_FINE else 1)
    if isinstance(value, str):
        return value[:200]
    if isinstance(value, (list, tuple)):
        return [_stat_value(key, v) for v in value]
    return str(value)[:200]


def stat(kind, **fields):
    """One telemetry event, when the app reads events (EVENTS); a few tens of microseconds, never per token."""
    if not EVENTS:
        return
    clean = {k: _stat_value(k, v) for k, v in fields.items() if v is not None}
    clean = {k: v for k, v in clean.items() if v is not None}
    room = STAT_LINE_BYTES - len(f"@@STAT\t{kind}\t".encode("utf-8"))
    body = json.dumps(clean, separators=(",", ":"), ensure_ascii=False)
    while len(body.encode("utf-8")) > room:            # a long non-ASCII name or error: the longest string or list halved
        long = [k for k, v in clean.items() if isinstance(v, (str, list)) and v]
        if not long:
            break
        k = max(long, key=lambda k: len(json.dumps(clean[k], ensure_ascii=False).encode("utf-8")))
        clean[k] = clean[k][:len(clean[k]) // 2]
        body = json.dumps(clean, separators=(",", ":"), ensure_ascii=False)
    ev("STAT", kind, body)


_DEVICE_INFO = []            # MLX's device_info() once: its memory size and recommended working set do not change


def sys_fields():
    """The process's CPU time, peak memory, threads and, when MLX is loaded, its memory (for @@STAT sys)."""
    fields = {}
    try:
        t = os.times()
        fields.update(cpu_user_s=t.user, cpu_sys_s=t.system)
    except Exception:
        pass
    try:
        import resource                                # not on Windows
        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        fields["rss_max_mb"] = int(peak) >> 20 if sys.platform == "darwin" else int(peak) >> 10   # bytes on macOS, KiB on Linux
    except Exception:
        pass
    fields["threads"] = threading.active_count()
    mx = sys.modules.get("mlx.core")                   # never imported for this: only a process that uses MLX reports it
    if mx is not None:
        metal = getattr(mx, "metal", None)
        for name, key in (("get_active_memory", "mlx_active_mb"), ("get_cache_memory", "mlx_cache_mb"),
                          ("get_peak_memory", "mlx_peak_mb"), ("get_memory_limit", "mlx_limit_mb")):
            fn = getattr(mx, name, None) or getattr(metal, name, None)
            try:
                if callable(fn):
                    fields[key] = int(fn()) >> 20
            except Exception:
                pass
        if not _DEVICE_INFO:
            fn = getattr(mx, "device_info", None) or getattr(metal, "device_info", None)
            try:
                _DEVICE_INFO.append(dict(fn()) if callable(fn) else {})
            except Exception:
                _DEVICE_INFO.append({})
        info = _DEVICE_INFO[0]
        for name, key in (("memory_size", "gpu_mem_mb"), ("max_recommended_working_set_size", "gpu_rec_mb")):
            if isinstance(info.get(name), (int, float)):
                fields[key] = int(info[name]) >> 20
    return fields


def disk_free_mb():
    import shutil
    try:
        return shutil.disk_usage(DATA if DATA.exists() else DATA.parent).free >> 20
    except OSError:
        return None


class SysSampler:
    """@@STAT sys every STAT_SYS_EVERY_S, at a chunk or step boundary on the thread that owns MLX; the free disk every
    10th sample. `clock` is the caller's (a test's virtual one)."""
    def __init__(self, clock=time.monotonic):
        self.clock, self.last, self.n = clock, None, 0

    def due(self):
        now = self.clock()
        if self.last is None:
            self.last = now
            return False
        return now - self.last >= STAT_SYS_EVERY_S

    def send(self, **extra):
        now = self.clock()
        interval = max(1e-9, now - (self.last if self.last is not None else now))
        self.last = now
        self.n += 1
        fields = sys_fields()
        if self.n % 10 == 1:
            fields["disk_free_mb"] = disk_free_mb()
        for key in ("duty_speech", "duty_tr"):
            if key in extra and extra[key] is not None:
                extra[key] = min(1.0, extra[key] / interval)
        fields.update(extra)
        stat("sys", **fields)


# ---------- one translation model per Mac: the LLM slot, and the live marker ----------
LOCK_DIR = None              # where the lock files are; None: the user's cache (macOS) or the temp folder (tests set it)


def lock_dir():
    """~/Library/Caches/meeting-transcriber on macOS (the home, not MT_HOME, so the app's jobs and the command line share
    it), elsewhere <temp>/meeting-transcriber-<uid>."""
    if LOCK_DIR:
        d = Path(LOCK_DIR)
    elif sys.platform == "darwin":
        d = Path.home() / "Library" / "Caches" / "meeting-transcriber"
    else:
        import tempfile
        d = Path(tempfile.gettempdir()) / f"meeting-transcriber-{os.getuid() if hasattr(os, 'getuid') else 'user'}"
    d.mkdir(parents=True, exist_ok=True)
    return d


class FileLock:
    """One flock on one file of lock_dir(). flock belongs to an open file description, so two FileLocks exclude each
    other in one process too. Without fcntl (Windows, where the LLM translators do not exist) it always succeeds; a lock
    folder that cannot be made does too (nothing is worse than before 1.13.0). Process exit releases it in every case."""
    def __init__(self, name):
        self.name, self.fd, self.held = name, None, False

    def _flock(self, flags):
        try:
            import fcntl
        except ImportError:
            return True
        try:
            if self.fd is None:
                self.fd = os.open(str(lock_dir() / self.name), os.O_RDWR | os.O_CREAT, 0o600)
        except OSError:
            return True
        try:
            fcntl.flock(self.fd, flags)
            return True
        except (BlockingIOError, PermissionError):
            return False
        except OSError:
            return True

    def try_take(self, shared=False):
        if self.held:
            return True
        try:
            import fcntl
        except ImportError:
            self.held = True
            return True
        self.held = self._flock((fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        return self.held

    def take(self, shared=False):
        """Blocks until it is held."""
        if self.held:
            return
        try:
            import fcntl
        except ImportError:
            self.held = True
            return
        self.held = self._flock(fcntl.LOCK_SH if shared else fcntl.LOCK_EX)

    def free(self):
        if self.fd is not None:
            try:
                import fcntl
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            except (ImportError, OSError):
                pass
            try:
                os.close(self.fd)
            except OSError:
                pass
        self.fd, self.held = None, False


_SLOT = FileLock("llm.lock")         # held while this process has TranslateGemma or Hy-MT3 loaded (or loading)
_WANT = FileLock("llm-want.lock")    # held by a live recording that waits for the slot: a final job then hands it over


def _probe(name):
    """Whether another holder has `name` (an exclusive try that is let go at once)."""
    probe = FileLock(name)
    free = probe.try_take()
    probe.free()
    return not free


def live_waiting():
    """A live recording waits for the translation model's slot (it holds llm-want.lock)."""
    return _probe("llm-want.lock")


# The live markers this process holds (its recording, its live worker). flock cannot tell this process's shared hold of
# live.lock from another's, so while this set is not empty recording_elsewhere() is false: a process never waits for a
# recording of its own (`record` without --no-transcribe runs its final pass after its recording has freed the marker).
_OWN_MARKERS = set()


class LiveMarker(FileLock):
    """live.lock, held shared by this process while it records or transcribes live (live_marker)."""
    def free(self):
        _OWN_MARKERS.discard(self)
        super().free()


def live_marker():
    """Held (shared) by `record` for its whole recording, live or not, and by a live worker while it exists (record --live,
    follow): a processing job in another process pauses meanwhile (pause_for_recording)."""
    marker = LiveMarker("live.lock")
    marker.take(shared=True)     # blocking: a job's probe (live_running) holds it exclusively only for an instant
    _OWN_MARKERS.add(marker)
    return marker


def live_running():
    return _probe("live.lock")


def recording_elsewhere():
    """Whether another process is recording (it holds live.lock). Never while this process holds a marker itself."""
    return not _OWN_MARKERS and live_running()


_pause = time.sleep          # the wait between two looks at live.lock while paused (a test replaces it)
PAUSE_POLL_S = 0.5           # how often a paused job looks whether the recording has ended
PAUSED_TEXT = "Paused while a recording is in progress"
# A way out of a pause that never ends (1.18.0). A recording nobody stops (an `mt.py record` left running in Terminal, or
# one that lost its window) held a paused job for good, and restarting the app did not help: flock lets go only when the
# holder ends. The pause now names who records (recording_holders), and SIGUSR1 (the window's "Go on anyway", kill -USR1
# on the command line) lets the job go on beside that recording.
HOLDERS_EVERY_S = 30         # how often a paused job (or one that went on beside a recording) looks again who records
MARKER_COMMANDS = ("record", "follow")   # the mt.py commands that hold live.lock: record, and follow's live worker
APP_HOLDER = re.compile(r"\.app/Contents/MacOS/MeetingTranscriber(?:\s|$)")   # the Mac app: it holds live.lock while it records
GO_ON_TEXT = "Going on beside the recording, as asked"
_GO_ON = threading.Event()   # set by SIGUSR1 (main installs on_go_on), cleared by pause_for_recording as a wait begins
_WENT_ON = []                # [the processes this job went on beside: a set of ids, or None for any recording]
_HOLDERS_SEEN = []           # [time.monotonic(), holders]: the last look of a job that went on (lsof is not run per line)
_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


def on_go_on(signum=None, frame=None):
    """SIGUSR1 outside a recording (main installs it; record() has its own "Extend" while it records): a paused job goes on
    beside the recording. Only a flag: pause_for_recording reads it at its next look, at most PAUSE_POLL_S later."""
    _GO_ON.set()


def _etime_seconds(text):
    """ps's elapsed time, [[dd-]hh:]mm:ss, in seconds; None if it is not that."""
    days, dash, clock = text.strip().rpartition("-")
    try:
        parts = [int(p) for p in clock.split(":")]
        d = int(days) if dash else 0                 # int("") fails: "-1:00" is not a time
    except ValueError:
        return None
    if not 2 <= len(parts) <= 3 or d < 0 or min(parts) < 0:
        return None
    h, m, s = ([0] + parts)[-3:]
    return ((d * 24 + h) * 60 + m) * 60 + s


def _mt_command(command_line):
    """The mt.py command of a process's command line ("record" for `…/python3 …/mt.py record --name weekly`), or None
    for a process that is not mt.py. The rest of the line (a meeting's name, a path) is never kept."""
    tokens = command_line.split()
    for i, token in enumerate(tokens):
        if token == "mt.py" or token.endswith("/mt.py"):
            rest = [t for t in tokens[i + 1:] if not t.startswith("-")]
            return rest[0] if rest else ""
    return None


def recording_holders():
    """The other processes that hold live.lock, as [(process id, what, start time or None)], found with lsof (who has the
    file open) and ps (since when, and which program): "mt.py record" and "mt.py follow", the two commands that take the
    marker (live_marker), and "the Meeting Transcriber app", which holds it from Start to the end of each recording it
    makes (RecordingMarker; no start: the app's own is not its recording's). An mt.py of another command that lsof sees
    only looks at the lock for an instant (live_running), and any other program is not a holder; both are left out.
    Nothing but the command's name is kept from a command line. None when this cannot be told (Windows, no lsof, lsof or
    ps failed or took over 5 s): the pause is then said without a name, as before 1.18.0."""
    if sys.platform == "win32":
        return None
    import shutil
    lsof = next((p for p in (shutil.which("lsof"), "/usr/sbin/lsof", "/usr/bin/lsof") if p and os.path.isfile(p)), None)
    ps = next((p for p in (shutil.which("ps"), "/bin/ps", "/usr/bin/ps") if p and os.path.isfile(p)), None)
    if not lsof or not ps:
        return None
    try:
        found = subprocess.run([lsof, "-t", "-w", "--", str(lock_dir() / "live.lock")], capture_output=True, text=True,
                               timeout=5)                # exit 1 and no output: nobody has it open
        pids = sorted({int(p) for p in found.stdout.split() if p.isdigit()} - {os.getpid()})
        holders = []
        for pid in pids:                             # one ps per process: BSD and procps read a list of ids differently
            # -ww: the whole command line; without it both cut it to COLUMNS or the terminal (80 on a CI runner), and a long
            # path to python leaves "mt.py record" out of what is left.
            row = subprocess.run([ps, "-ww", "-o", "etime=,command=", "-p", str(pid)], capture_output=True, text=True,
                                 timeout=5).stdout.strip().split(None, 1)
            command = _mt_command(row[1]) if len(row) == 2 else None
            if command in MARKER_COMMANDS:
                age = _etime_seconds(row[0])
                holders.append((pid, "mt.py " + command, None if age is None else time.time() - age))
            elif command is None and len(row) == 2 and APP_HOLDER.search(row[1]):
                holders.append((pid, "the Meeting Transcriber app", None))
        return holders
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def holders_text(holders, now=None):
    """Who records, for the stage and stderr: "mt.py record (process 4242, since 10:02)", several joined by "; ", the day
    added when the start was not today. Never the word "live": the app reads a stage that begins "Paused" and holds
    "live" as a wait for the live translation (ContentView.pausedForLive)."""
    today = time.localtime(time.time() if now is None else now)

    def since(started):
        if started is None:
            return ""
        t = time.localtime(started)
        day = "" if (t.tm_year, t.tm_yday) == (today.tm_year, today.tm_yday) else f"{t.tm_mday} {_MONTHS[t.tm_mon - 1]} "
        return f", since {day}{t.tm_hour:02d}:{t.tm_min:02d}"
    return "; ".join(f"{what} (process {pid}{since(started)})" for pid, what, started in holders)


def _went_on_beside():
    """Whether this job went on (SIGUSR1) beside the recordings that hold live.lock now: when none could be named, beside
    any; else beside these processes, so a recording another process starts later holds the job again. Looked at again
    at most every HOLDERS_EVERY_S (pause_for_recording runs before every line a 7B model translates)."""
    if not _WENT_ON:
        return False
    if _WENT_ON[0] is None:
        return True
    if not _HOLDERS_SEEN or time.monotonic() - _HOLDERS_SEEN[0] >= HOLDERS_EVERY_S:
        _HOLDERS_SEEN[:] = [time.monotonic(), recording_holders()]
    holders = _HOLDERS_SEEN[1]
    return bool(holders) and all(pid in _WENT_ON[0] for pid, _, _ in holders)


def pause_for_recording(sampler=None):
    """A processing job (a transcription, a final pass, a translation) while another process records (it holds
    live.lock): it waits until the recording has ended, looking every PAUSE_POLL_S, then goes on where it was, so the
    recording has the computer to itself. Before 1.15.1 the job went on beside it at half its GPU duty (its speaker
    separation and NLLB at full speed), and under that load the microphone input could overflow: audio was lost, the
    blocks around it spliced, and Whisper made things up there. Said once per wait as a STAGE (stderr without
    MT_EVENTS), naming who records when it can (recording_holders: "Paused while a recording is in progress: mt.py
    record (process 4242, since 10:02)"; looked at again every HOLDERS_EVERY_S, the stage sent again when that changed);
    the stage before it is sent again when the job goes on. SIGUSR1 (on_go_on: the window's "Go on anyway") ends the
    wait at once: the job goes on beside the processes it named, and waits again only for a recording another process
    starts later; when none could be named, it goes on beside any recording for the rest of the job. A translation model
    the job holds idle is let go when the recording waits for it (hand_over_idle_llm). With the job's SysSampler, @@STAT
    sys says yield true meanwhile. SIGTERM, SIGINT and the control channel's stop and cancel end the wait as they end the
    job. Never in the recording's own process (recording_elsewhere), and never on Windows, where FileLock has no lock to
    see (no fcntl). Returns whether it waited."""
    if not recording_elsewhere():
        _HOLDERS_SEEN.clear()                          # a recording that starts later is looked at afresh: a new process
        return False
    if _went_on_beside():
        return False
    _GO_ON.clear()                                     # before the stage: the window offers "Go on anyway" once it has it
    before = _STAGE[0]
    holders = recording_holders()
    started = {pid: when for pid, _, when in holders or []}   # the first look's start: "since" stays put between looks

    def stage_text():
        named = holders_text([(pid, what, started.get(pid, when)) for pid, what, when in holders or []])
        return f"{PAUSED_TEXT}: {named}" if named else PAUSED_TEXT
    said = stage_text()
    if EVENTS:
        ev("STAGE", said)
    else:
        import signal
        print(said, file=sys.stderr, flush=True)
        if hasattr(signal, "SIGUSR1"):
            print(f"To go on beside it now: kill -USR1 {os.getpid()} (Ctrl+C ends the job)", file=sys.stderr, flush=True)
    if EVENTS and sampler is not None:
        sampler.send(**{"yield": True})
    went_on = False
    looked = time.monotonic()
    while True:
        hand_over_idle_llm()
        if not recording_elsewhere():
            break
        if _GO_ON.is_set():
            went_on = True
            beside = _WENT_ON[0] if _WENT_ON else set()
            _WENT_ON[:] = [None if not holders or beside is None else beside | {pid for pid, _, _ in holders}]
            _HOLDERS_SEEN[:] = [time.monotonic(), holders]
            break
        _pause(PAUSE_POLL_S)
        if time.monotonic() - looked >= HOLDERS_EVERY_S:
            looked = time.monotonic()
            holders = recording_holders()
            for pid, _, when in holders or []:
                started.setdefault(pid, when)
            if stage_text() != said:
                said = stage_text()
                ev("STAGE", said) if EVENTS else print(said, file=sys.stderr, flush=True)
        if EVENTS and sampler is not None and sampler.due():
            sampler.send(**{"yield": True})
    if EVENTS and sampler is not None:
        sampler.send(**{"yield": False})               # going on: the window's "Paused for the recording" goes at once
    if EVENTS:
        ev("STAGE", before or "")                     # "": the app's own words for the work (as before any stage)
    else:
        print(GO_ON_TEXT if went_on else "The recording has ended: going on", file=sys.stderr, flush=True)
    return True


def take_llm_slot():
    """Before TranslateGemma or Hy-MT3 is loaded by a processing job: the slot, waiting while a live recording holds it
    or waits for it (llm-want.lock: the recording would take the free slot at its next try, within 2 s)."""
    if _SLOT.held:                                     # this process has it already (a model loaded again after a hand-over)
        return
    wanted = not _WANT.held and live_waiting()
    if not wanted and _SLOT.try_take():
        return
    text = "Waiting for the live translation of the recording in progress"
    ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
    while wanted and live_waiting():                   # until the recording has the slot (it stops wanting it then)
        time.sleep(0.5)
    _SLOT.take()


def let_llm_go():
    """The translation model let go (for a live recording that waits for it, or to make room for NLLB): a model this
    process's live worker handed on (_LIVE_MODEL, not loaded yet into the cache) goes as well, MLX's cache is emptied
    and the slot given back."""
    _LIVE_MODEL.clear()
    release_llm()


def hand_over_idle_llm():
    """A processing job that keeps its TranslateGemma or Hy-MT3 loaded while it does other work (it transcribes the
    next file of a batch; the model stays loaded between files): when a live recording waits for the one translation
    model, the model is let go at once, so the recording's live translation does not wait through that work. The job's
    next translation takes the slot again (take_llm_slot). Returns whether it let the model go."""
    if not _SLOT.held or not live_waiting():
        return False
    let_llm_go()
    print("The translation model was let go for the recording in progress; it is loaded again when this job translates",
          file=sys.stderr)
    return True


def _mlx_clear_cache():
    """MLX's buffer cache emptied after a model is let go (on the thread that owned it); nothing without MLX."""
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return
    fn = getattr(mx, "clear_cache", None) or getattr(getattr(mx, "metal", None), "clear_cache", None)
    try:
        if callable(fn):
            fn()
    except Exception:
        pass


def check_name(name, what="name"):
    """A recording name or stem becomes a folder and file name, so it cannot hold path separators. On Windows it must also
    be a name Windows accepts (windows_name_problem); elsewhere the rule stays this one, the same as the Mac app's
    (JobSettings.swift validationProblems)."""
    if name and re.search(r"[/\\:\x00]", name):
        sys.exit(f"The {what} {name!r} cannot contain / \\ or : (it becomes a file name). Nothing was started.")
    problem = windows_name_problem(name) if name and sys.platform == "win32" else None
    if problem:
        sys.exit(f"The {what} {name!r} {problem} (it becomes a folder and file name). Nothing was started.")
    return name


# ---------- Windows ----------
# The longest paths mt.py builds under the data folder are an offline translation's log,
#   <DATA>\<yyyymmdd-hhmmss>-<name>\translations\<NLLB code>-<model, / as _>-<16 hex>.jsonl
# (len(DATA) + len(name) + 103 characters with the default NLLB model), and a recording's translation, which stays in
# its data folder without --out or MT_OUT,
#   <DATA>\<yyyymmdd-hhmmss>-<name>\<name>.<Language, as a file name>.txt
# (len(DATA) + 2 * len(name) + len(Language) + 23). Without long paths switched on, Windows allows 259 (MAX_PATH is 260
# with the closing NUL). A name of at most 64 with --to "Brazilian Portuguese" (20) leaves 88 for the data folder: the
# app's %LOCALAPPDATA%\Meeting Transcriber\data with a 20-character user name is 68, this folder's data\ under
# C:\Users\<20 characters>\my-project about 65. Any other case (a longer data folder, --to or model) is refused before
# anything starts (windows_path_problem). Counted in UTF-16 units, as Windows counts.
WIN_NAME_MAX = 64
# Device names Windows reserves in every folder, also with an extension ("NUL.txt" is NUL); ¹ ² ³ count as digits there
# (learn.microsoft.com/windows/win32/fileio/naming-a-file).
WIN_RESERVED = frozenset({"CON", "PRN", "AUX", "NUL"} | {f"{port}{n}" for port in ("COM", "LPT") for n in "123456789¹²³"})


def utf16_len(text):
    return len(text.encode("utf-16-le")) // 2


def windows_name_problem(name):
    """What makes `name` unusable as a Windows file or folder name (as words for the message), or None: the characters
    Windows reserves (< > " | ? * and control characters; / \\ : are refused everywhere already), a dot or space at the
    end (Explorer and most programs cannot open such a folder), a reserved device name, more than WIN_NAME_MAX."""
    if re.search(r'[<>"|?*\x00-\x1f]', name):
        return 'cannot contain < > " | ? * or control characters on Windows'
    if name[-1] in ". ":
        return "cannot end with a dot or a space on Windows"
    if name.split(".")[0].rstrip(" ").upper() in WIN_RESERVED:
        return "is a device name on Windows (CON, PRN, AUX, NUL, COM1 to COM9, LPT1 to LPT9, also with an extension)"
    if utf16_len(name) > WIN_NAME_MAX:
        return (f"is {utf16_len(name)} characters long; on Windows at most {WIN_NAME_MAX} fit (a path there is limited "
                "to 260 characters)")
    return None


def windows_folder_name(name):
    """A data folder's name part on Windows: cut to WIN_NAME_MAX (an input file's own name can be 255 characters, which the
    data folder's path would not hold) without a dot or space at the end. Elsewhere the name as it is."""
    if sys.platform != "win32" or not name:
        return name
    while utf16_len(name) > WIN_NAME_MAX:
        name = name[:-1]
    return name.rstrip(". ") or "x"


def child_options():
    """Keyword arguments for every child process mt.py starts (ffprobe, ffmpeg, sysctl, cp, caffeinate): no stdin, so a
    child never reads the control channel's commands (MT_CONTROL=stdin), and on Windows no console window of its own
    (started from a window app, which has no console, each console program would open one). Nothing a child of mt.py
    does reads stdin: ffmpeg runs with -nostdin, and the Mac app gives mt.py /dev/null as stdin anyway."""
    options = {"stdin": subprocess.DEVNULL}
    if sys.platform == "win32":
        options["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
    return options


def replace_file(src, dst):
    """os.replace, the last step of every save that is whole or absent. On Windows it fails with PermissionError while
    another program holds the target open for a moment (Defender, the search indexer, a sync client): there it is tried
    5 times, 50 to 400 ms apart (0.75 s in all), and a lasting refusal is said, then raised. Elsewhere plain os.replace."""
    if sys.platform != "win32":
        return os.replace(src, dst)
    for wait in (0.05, 0.1, 0.2, 0.4, None):
        try:
            return os.replace(src, dst)
        except PermissionError:
            if wait is None:
                windows_refused("replace", dst)
                raise
            time.sleep(wait)


def windows_refused(what, path):
    """The note for a PermissionError on Windows: who may be holding the file, and Controlled folder access, which
    protects Documents, Desktop and Pictures (where the output folder usually is) from programs it does not know."""
    note(f"Windows refused to {what} {path}: another program keeps it open, or Controlled folder access blocks this "
         "program (Windows Security > Virus & threat protection > Ransomware protection > Allow an app through Controlled "
         "folder access)")


def write_output(path, text):
    """A text file of the output folder, in UTF-8. On Windows a refusal is said (windows_refused), then raised; elsewhere
    path.write_text as it was."""
    try:
        path.write_text(text, encoding="utf-8")
    except PermissionError:
        if sys.platform == "win32":
            windows_refused("write", path)
        raise


def keep_awake(cmd):
    """Keeps the computer awake while a long command runs (not a closed lid): caffeinate on macOS, on Windows the
    execution state of the main thread (ES_CONTINUOUS | ES_SYSTEM_REQUIRED, cleared at exit; the system also clears it
    when the process ends). A failure changes nothing else."""
    if cmd not in LONG_COMMANDS:
        return
    if sys.platform == "darwin":
        try:
            subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())], stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, **child_options())
        except Exception:
            pass
    elif sys.platform == "win32":
        try:
            import atexit
            import ctypes
            state = ctypes.windll.kernel32.SetThreadExecutionState
            state.argtypes, state.restype = [ctypes.c_uint32], ctypes.c_uint32
            state(0x80000000 | 0x00000001)               # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
            atexit.register(state, 0x80000000)           # ES_CONTINUOUS alone: idle sleep is allowed again
        except Exception:
            pass


def total_memory():
    """The computer's memory in bytes, or None: sysctl on macOS, GlobalMemoryStatusEx on Windows (which has no
    os.sysconf), else os.sysconf."""
    try:
        if sys.platform == "darwin":
            out = subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True, timeout=5,
                                 **child_options()).stdout.strip()
            return int(out) if out.isdigit() else None
        if sys.platform == "win32":
            import ctypes

            class MemoryStatus(ctypes.Structure):          # MEMORYSTATUSEX: two DWORDs, then seven DWORDLONGs (64 bytes)
                _fields_ = [("dwLength", ctypes.c_uint32), ("dwMemoryLoad", ctypes.c_uint32)] + [
                    (field, ctypes.c_uint64) for field in ("ullTotalPhys", "ullAvailPhys", "ullTotalPageFile",
                                                           "ullAvailPageFile", "ullTotalVirtual", "ullAvailVirtual",
                                                           "ullAvailExtendedVirtual")]
            status = MemoryStatus()
            status.dwLength = ctypes.sizeof(MemoryStatus)
            return int(status.ullTotalPhys) if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)) else None
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")
    except Exception:
        return None


def wasapi_api(sd):
    """On Windows the index of the WASAPI host API, else None. Windows lists every device once per host API (MME, DirectSound,
    WASAPI, WDM-KS; MME cuts names to 31 characters), so a name there would match three or four inputs: devices are
    matched among the WASAPI ones only (the current endpoints with their full names)."""
    if sys.platform != "win32":
        return None
    try:
        for k, api in enumerate(sd.query_hostapis()):
            if "wasapi" in str(api.get("name", "")).lower():
                return k
    except Exception:
        pass
    return None


def stream_options(sd, device):
    """Extra arguments for sd.InputStream: on Windows a WASAPI device is opened with auto_convert, which lets Windows' own
    mixer convert its shared-mode format (often 48 kHz stereo) to the 16 kHz mono recorded here; without it such an open
    fails. The default input (None) is PortAudio's default, an MME device, which converts by itself. Elsewhere none."""
    if sys.platform != "win32" or device is None:
        return {}
    try:
        api = wasapi_api(sd)
        if api is not None and sd.query_devices(device).get("hostapi") == api:
            return {"extra_settings": sd.WasapiSettings(auto_convert=True)}
    except Exception:
        pass
    return {}


def windows_text(windows, other):
    """A message in its Windows wording on Windows, as it was elsewhere."""
    return windows if sys.platform == "win32" else other


def ffmpeg_hint():
    """How to install ffmpeg when the engine could not fetch it (winget's package of the gyan.dev builds on Windows)."""
    return windows_text("Windows: winget install --id Gyan.FFmpeg -e", "macOS: brew install ffmpeg")


# ---------- the control channel (MT_CONTROL=stdin) ----------
# Windows has no SIGUSR1 or SIGUSR2, and there os.kill() with SIGINT or SIGTERM is TerminateProcess: nothing is cleaned up,
# the WAV header stays up to 30 s stale, no @@DONE comes. With MT_CONTROL=stdin a front end writes one command per line
# to mt.py's stdin instead (case and surrounding spaces do not matter; any other line is a warning on stderr):
#   pause    a running recording pauses (the app's Pause, SIGUSR2); a pause while paused does nothing
#   resume   a paused recording goes on (SIGUSR2 again); a resume while recording does nothing
#   extend   a recording's limit grows by EXTEND_S (SIGUSR1)
#   stop     a recording ends as on Ctrl+C (SIGINT): the files are closed and saved, then transcribed if that was asked;
#            follow finishes its current chunk and ends; any other command gets SIGINT's KeyboardInterrupt
#   cancel   a recording ends as on SIGTERM: the files are kept, nothing is transcribed; follow as on stop; any other
#            command (transcribe, call, translate) ends at once as from SIGTERM, which it has no handler for, after a
#            note naming the cause: what is saved whole-or-absent stays so, and transcribe/call --into goes on from the
#            checkpoint
# The end of stdin (the front end closed the pipe, or died) counts as stop while a recording or follow runs, as cancel
# otherwise: a crashed window still leaves a saved recording and no orphan job. A Windows console has no end that can
# be typed (a line of Ctrl+Z comes back as an empty read): there type stop or press Ctrl+C. In a console the line typed
# shows only once Enter is pressed (see stdin_reader). The record loop and follow act on these at their next turn (0.5 s
# and 1 s); the reader thread itself only sets their flags, or does what the signal's default would. Without MT_CONTROL
# nothing reads stdin: the Mac app's /dev/null means nothing, and it keeps using the signals, which work as before
# either way.
CONTROL_VERBS = ("pause", "resume", "extend", "stop", "cancel")
LONG_COMMANDS = ("record", "call", "transcribe", "translate", "follow")    # kept awake, and read the control channel


def control_wanted():
    return os.environ.get("MT_CONTROL", "").strip().lower() == "stdin"


# Windows errors after which a pipe gives nothing more, so the end of stdin: ERROR_BROKEN_PIPE (the writer closed it and
# all was read), ERROR_BAD_PIPE and ERROR_PIPE_NOT_CONNECTED (a named pipe whose other end disconnected: npfs's NpPeek
# returns STATUS_INVALID_PIPE_STATE or STATUS_PIPE_DISCONNECTED, ReactOS drivers/filesystems/npfs/fsctrl.c), ERROR_NO_DATA
# (being closed), ERROR_INVALID_HANDLE (stdin itself closed).
PIPE_ENDED = (109, 230, 233, 232, 6)


def stdin_reader(fd):
    """A function that returns the next bytes of fd, b"" at its end (the control channel's reader thread calls it).

    Elsewhere a plain os.read. On Windows no read is left waiting on a pipe or a console (two exceptions, marked in the
    code: a "pipe" that cannot be peeked at, and 4096 console keys without a line end). Run 45796780693 (windows-latest,
    "Engine on Windows"): mt.py transcribe with MT_CONTROL=stdin and an open stdin pipe stopped after @@FOLDER and never
    decoded while the reader thread sat in os.read on stdin; without MT_CONTROL the same command took 3.7 s. Run
    45805995625 (windows-latest, the report test in tests/test_windows.py) showed what waits behind a read left pending
    on a stdin pipe: a child process that inherits that stdin (it hung 10 s and came back at once when stdin was
    closed), while os.fstat(0), os.isatty(0), sys.stdin.isatty() and a child started with child_options() (stdin NUL)
    came back at once. So mt.py's own children were not the cause (they all get child_options()); which library starts
    one that inherits stdin is not known. Windows serializes the I/O on a synchronous handle, which stdin is
    (PeekNamedPipe's own page: it "can block thread execution the same way any I/O function can when called on a
    synchronous handle in a multi-threaded application"; CPython issue 78961; libuv src/win/pipe.c). So a pipe is polled
    with PeekNamedPipe and read only for the bytes already in it; a console is read only once a line's end is in its
    input buffer (PeekConsoleInputW); anything else (a file, the NUL device) is read directly, which never waits. The
    cost in a console: it echoes what is typed only while a read takes it in (ENABLE_ECHO_INPUT, SetConsoleMode's page),
    so the line typed shows when Enter is pressed. With a read pending on a console, os.fstat, os.isatty and a
    child_options() child came back at once in the same run; a child inheriting the console was not tried, so the
    console is still read this way."""
    def plain():
        try:
            return os.read(fd, 4096)
        except OSError:
            return b""
    if sys.platform != "win32":
        return plain
    try:
        import ctypes
        import msvcrt
        from ctypes import wintypes
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)      # its own function objects: argtypes stay local
        handle = wintypes.HANDLE(msvcrt.get_osfhandle(fd))
        k32.GetFileType.argtypes, k32.GetFileType.restype = [wintypes.HANDLE], wintypes.DWORD
        k32.GetConsoleMode.argtypes, k32.GetConsoleMode.restype = [wintypes.HANDLE, wintypes.LPDWORD], wintypes.BOOL
        kind, mode = k32.GetFileType(handle), wintypes.DWORD()
        console = kind == 2 and bool(k32.GetConsoleMode(handle, ctypes.byref(mode)))   # FILE_TYPE_CHAR: or NUL
    except Exception:
        return plain
    if kind == 3:                                   # FILE_TYPE_PIPE: an anonymous or a named pipe, or a socket
        k32.PeekNamedPipe.argtypes = [wintypes.HANDLE, wintypes.LPVOID, wintypes.DWORD, wintypes.LPDWORD,
                                      wintypes.LPDWORD, wintypes.LPDWORD]
        k32.PeekNamedPipe.restype = wintypes.BOOL
        available = wintypes.DWORD()
        peeked = warned = plainly = False

        def pipe():
            nonlocal peeked, warned, plainly
            errors = 0
            while not plainly:
                if k32.PeekNamedPipe(handle, None, 0, None, ctypes.byref(available), None):
                    peeked, errors = True, 0
                    if available.value:
                        try:
                            return os.read(fd, min(available.value, 65536))    # there: returns at once
                        except OSError:
                            return b""
                    time.sleep(0.05)
                    continue
                error = ctypes.get_last_error()
                if error in PIPE_ENDED:
                    return b""
                if not peeked:
                    # Not one peek worked: no pipe npfs serves (GetFileType calls a socket a pipe too, and PeekNamedPipe
                    # is not expected to work on one). Read as before, a plain read left waiting.
                    plainly = True
                    break
                # Any other error is not taken for the end, which would cancel a transcription: it may pass (ReactOS's
                # PeekNamedPipe allocates on every call and fails with ERROR_NOT_ENOUGH_MEMORY when that fails,
                # dll/win32/kernel32/client/file/npipe.c). Looked at again, ever more slowly (up to 1 s), and said once.
                errors += 1
                if not warned:
                    warned = True
                    print(f"warning: MT_CONTROL=stdin: Windows error {error} looking at the stdin pipe; still listening",
                          file=sys.stderr, flush=True)
                time.sleep(min(0.05 * errors, 1.0))
            return plain()
        return pipe
    if not console:
        return plain

    class KeyEvent(ctypes.Structure):
        _fields_ = [("down", wintypes.BOOL), ("repeat", wintypes.WORD), ("key", wintypes.WORD),
                    ("scan", wintypes.WORD), ("char", wintypes.WCHAR), ("state", wintypes.DWORD)]

    class Record(ctypes.Structure):                               # INPUT_RECORD; KEY_EVENT_RECORD is its largest member
        _fields_ = [("type", wintypes.WORD), ("event", KeyEvent)]

    k32.GetNumberOfConsoleInputEvents.argtypes = [wintypes.HANDLE, wintypes.LPDWORD]
    k32.GetNumberOfConsoleInputEvents.restype = wintypes.BOOL
    for name in ("PeekConsoleInputW", "ReadConsoleInputW"):
        getattr(k32, name).argtypes = [wintypes.HANDLE, ctypes.POINTER(Record), wintypes.DWORD, wintypes.LPDWORD]
        getattr(k32, name).restype = wintypes.BOOL
    count, got, window = wintypes.DWORD(), wintypes.DWORD(), 4096

    def line_waiting():
        """Whether a line's end is in the console's input buffer (True), not yet (False), or the buffer cannot be looked
        at (None). Drops a buffer of nothing but other events (focus, mouse, size), which a line read would skip anyway,
        so that it does not grow while nobody types."""
        if not k32.GetNumberOfConsoleInputEvents(handle, ctypes.byref(count)):
            return None
        if not count.value:
            return False
        records = (Record * min(count.value, window))()
        if not k32.PeekConsoleInputW(handle, records, len(records), ctypes.byref(got)):
            return None
        seen = records[:got.value]
        # A cooked read ends on the character \r alone (microsoft/terminal src/host/readDataCooked.cpp,
        # UNICODE_CARRIAGERETURN), not on the key: a VK_RETURN whose character is \n (Ctrl+Enter's, it seems), which
        # conhost skips (src/host/stream.cpp, GetChar), ends none, and a read started on it would wait for Enter.
        if any(r.type == 1 and r.event.down and r.event.char == "\r" for r in seen):
            return True
        keys = any(r.type == 1 for r in seen)
        if keys and got.value == window:
            # A full window of keys and no line end in it (some 2000 characters typed or pasted without Enter): read
            # anyway, or a line end beyond it would never be seen. The read reaches that at once, or waits for Enter.
            return True
        if seen and not keys:
            k32.ReadConsoleInputW(handle, records, got.value, ctypes.byref(got))
        return False

    def console_line():
        empty = failed = 0
        while True:
            waiting = line_waiting()
            failed = failed + 1 if waiting is None else 0
            if failed >= 1000:
                # 100 s in a row the buffer could not be looked at: the console is gone (a console has no end of its
                # own; a pipe's end comes as one of PIPE_ENDED). As the reader before did after 1000 failed reads.
                return b""
            if waiting:
                try:
                    data = os.read(fd, 4096)                       # a line is complete: returns at once
                except OSError:
                    data = b""
                if data:
                    return data
                # A line that starts with Ctrl+Z comes back empty (conhost sets the count to 0: microsoft/terminal,
                # src/server/ApiDispatchers.cpp, ProcessControlZ): not the end of a console, which is read on.
                empty += 1
                if empty >= 1000:
                    return b""
            time.sleep(0.1)
    return console_line


class Control:
    """The control channel's reader: a daemon thread turns stdin lines into calls of the handlers the running phase
    registered with listen() (record() and follow(); their handlers only set flags), else into what the signal does."""
    def __init__(self):
        import threading
        self.lock = threading.Lock()
        self.handlers = {}
        self.thread = None

    def listen(self, handlers):
        """Puts `handlers` ({verb or "eof": callable}) in place and returns the ones before, to be put back the same way."""
        with self.lock:
            before, self.handlers = self.handlers, dict(handlers)
        return before

    def start(self, fd=None):
        """Starts reading `fd` (stdin by default) once."""
        import threading
        if self.thread is not None:
            return
        if fd is None:
            try:
                fd = sys.stdin.fileno()
            except (AttributeError, OSError, ValueError):     # pythonw.exe has no stdin at all
                print("warning: MT_CONTROL=stdin, but this process has no stdin to read commands from", file=sys.stderr)
                return
        self.thread = threading.Thread(target=self._read, args=(fd,), daemon=True, name="mt-control")
        self.thread.start()

    def _read(self, fd):
        # os.read on the descriptor, not sys.stdin: a daemon thread blocked in a buffered read holds that reader's lock,
        # and the interpreter then aborts at exit ("could not acquire lock for <_io.BufferedReader name='<stdin>'> at
        # interpreter shutdown", exit status 134: tried on Linux with Python 3.12).
        # On Windows stdin_reader leaves no read waiting on a pipe or a console (see there).
        read = stdin_reader(fd)
        pending = b""
        while True:
            data = read()
            if not data:
                break
            *lines, pending = (pending + data).split(b"\n")
            for raw in lines:
                self.command(raw.decode("utf-8", "replace"))
        if pending.strip():                                   # a last line without a line end still counts
            self.command(pending.decode("utf-8", "replace"))
        self.dispatch("eof")

    def command(self, line):
        verb = line.strip().lstrip("\ufeff").strip().lower()    # a UTF-8 BOM in front of the first line (a .NET writer)
        if not verb:
            return
        if verb not in CONTROL_VERBS:
            print(f"warning: unknown control command {line.strip()!r} ignored; the commands are "
                  + ", ".join(CONTROL_VERBS), file=sys.stderr, flush=True)
            return
        self.dispatch(verb)

    def dispatch(self, verb):
        with self.lock:
            handler = self.handlers.get(verb)
        if handler is not None:
            handler()
        elif verb == "stop":
            import _thread
            _thread.interrupt_main()                          # SIGINT's effect: KeyboardInterrupt in the main thread
        elif verb in ("cancel", "eof"):
            # Said first: the signal's end leaves no trace, and a front end that forgot to give stdin a pipe (NUL, a
            # closed one) would otherwise see only exit code 15.
            note(("cancel on stdin" if verb == "cancel" else "stdin ended") + " (MT_CONTROL=stdin): mt.py ends at once, "
                 "as on SIGTERM")
            self.terminate()
        else:                                                 # as SIGUSR1/SIGUSR2 outside record() (USR1: on_go_on)
            print(f"warning: {verb!r} does nothing now: only a running recording can be paused, resumed or extended",
                  file=sys.stderr, flush=True)

    @staticmethod
    def terminate():
        """What SIGTERM does to a command that has no handler for it: the process ends at once, by that signal (on
        Windows os.kill of oneself is TerminateProcess with exit code 15, what a front end's os.kill(pid, SIGTERM) gives).
        What was printed is flushed first; nothing else runs, exactly as with the signal."""
        import signal
        for stream in (sys.stdout, sys.stderr):
            try:
                stream.flush()
            except Exception:
                pass
        os.kill(os.getpid(), signal.SIGTERM)


CONTROL = Control()


# ---------- storage ----------
def _dir(rec_id):
    if rec_id in (None, "latest"):
        runs = sorted(p for p in DATA.glob("*/transcript.json"))
        if not runs:
            sys.exit("No transcripts yet.")
        return runs[-1].parent
    d = DATA / rec_id
    if not (d / "transcript.json").exists():
        sys.exit(f"No transcript '{rec_id}'. Try: mt.py list")
    return d


def _load(d):
    return json.loads((d / "transcript.json").read_text(encoding="utf-8"))


def _save(d, doc):
    """transcript.json, written whole or not at all (a crash in the middle never leaves a half file)."""
    tmp = d / "transcript.json.tmp"
    tmp.write_text(json.dumps(doc, ensure_ascii=False, indent=1), encoding="utf-8")
    replace_file(tmp, d / "transcript.json")


class RecordingCancelled(Exception):
    """SIGTERM/SIGHUP during a recording (the app's Cancel): the files are closed and kept, nothing is transcribed.
    `folder` is where they are, set by record() before it re-raises (None when the signal came before the folder existed)."""
    folder = None


class WavFile:
    """A mono 16 kHz PCM16 WAV written as it arrives, whose header is patched on every flush: a recording that is cut short
    (kill, crash, a dying computer) is still a valid file up to the last flush."""
    def __init__(self, path, rate=RATE):
        self.path, self.rate, self.samples = Path(path), rate, 0
        self.f = open(self.path, "wb")
        self.f.write(self.header(0))

    def header(self, samples):
        data = samples * 2
        return (b"RIFF" + struct.pack("<I", 36 + data) + b"WAVE" + b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, self.rate, self.rate * 2, 2, 16)
                + b"data" + struct.pack("<I", data))

    def write(self, block):
        import numpy as np
        data = np.ascontiguousarray(block, dtype="<i2").tobytes()
        self.f.write(data)
        self.samples += len(data) // 2

    def flush(self):
        self.f.flush()
        pos = self.f.tell()
        self.f.seek(0)
        self.f.write(self.header(self.samples))
        self.f.seek(pos)
        self.f.flush()
        os.fsync(self.f.fileno())

    def close(self):
        if not self.f.closed:
            self.flush()
            self.f.close()


# ---------- record ----------
def _limit_text(seconds):
    return f"{seconds / 3600:g} h" if seconds % 3600 == 0 else f"{seconds / 60:g} min"


def recording_controls(limit):
    """How a running recording is stopped, extended and paused, for the line it starts with: the signals on macOS and
    Linux (as before), the control channel's lines on Windows, which has no SIGUSR1/SIGUSR2."""
    stops = f"stops by itself after {_limit_text(limit)}"
    typed = "type pause, resume, extend (an hour more), stop or cancel and press Enter"
    if sys.platform == "win32":
        if control_wanted():
            return f"{stops}; {typed}; Ctrl+C also stops"
        return f"Ctrl+C to stop, {stops}; to pause or extend it, start mt.py with MT_CONTROL=stdin and type the commands"
    pid = os.getpid()
    text = f"Ctrl+C to stop, {stops}; kill -USR1 {pid} adds an hour, kill -USR2 {pid} pauses and resumes"
    return text + (f"; or {typed}" if control_wanted() else "")


def pause_note(recorded_s, paused_s):
    """The note for a pause: where in the recording it was (a timed note, placed there in the transcript) and how long."""
    paused = int(round(paused_s))
    length = f"{paused // 60} min {paused % 60} s" if paused >= 60 else f"{paused} s"
    return f"[{hms(recorded_s)}] Paused here for {length}"


LOST_MIN_S = 0.05     # a hole between two blocks of a recording's input shorter than this (or than 1.5 blocks) is jitter
LOST_SLACK_S = 2.0    # a hole is at most the time since the callback before plus this (a clock that steps fills no hours)


def adc_trusted(sd, device):
    """Whether the blocks of an input stream on `device` (None: the default input) carry the time the hardware captured
    them. Core Audio's do: PortAudio takes the HAL's own time stamp of the buffer (pa_mac_core.c). WASAPI's is the clock
    read in the callback plus what is still buffered (pa_win_wasapi.c), so a callback that merely runs late looks like a
    hole there; ALSA's is a status time stamp less a delay the driver updates once a period (pa_linux_alsa.c), so it
    jitters by a period. On those nothing is filled, the overflows are only counted. False when it cannot be told."""
    try:
        return sd.query_hostapis(sd.query_devices(device, "input")["hostapi"])["name"] == "Core Audio"
    except Exception:
        return False


def adc_time(when, field="inputBufferAdcTime"):
    """When the first sample of a block was captured (sounddevice's time.inputBufferAdcTime, in seconds), or 0.0 when the
    host API gives none (it reports 0) or the callback got no time at all. With field="currentTime": when PortAudio
    began this callback, on the same clock (on Core Audio read when the HAL called in, before the Python callback waited
    for the GIL)."""
    try:
        adc = float(getattr(when, field, 0.0) or 0.0)
    except (TypeError, ValueError):
        return 0.0
    return adc if 0.0 < adc < float("inf") else 0.0


class LostAudio:
    """A hole in a recording's input (found by Capture): `samples` of audio the device lost before the block after it."""
    __slots__ = ("samples",)

    def __init__(self, samples):
        self.samples = samples


class Afresh:
    """Put by Capture before a block it could not compare with the block before it (the first block of a stream, the
    first after a pause, a block with no trusted ADC time): silence record() wrote by the wall clock before such a block
    lies behind it (LostLog.afresh). A block without this mark followed the block before it."""
    __slots__ = ()


AFRESH = Afresh()


class Capture:
    """sounddevice's callback for one input stream of record(): callback(indata, frames, time, status); a reopened
    stream gets a new one. It queues a copy of each block, or drops it while the recording is paused (the gate closed),
    and counts the overflows (status.input_overflow: blocks the device dropped because the computer did not take them
    in time).

    The audio dropped would otherwise be missing without a trace, the blocks around it spliced in the file and in the
    live feed, and Whisper makes things up at such a seam (1.15.1). So each block's ADC time (when its first sample was
    captured) is compared with where the block before it ended (that block's ADC time plus its frames): a hole longer
    than LOST_MIN_S and than 1.5 blocks goes into the queue as a LostAudio before the block, and record() writes that
    much silence there, the same into the file and the live feed. Consecutive blocks are compared, never the wall clock,
    so no drift between the two clocks adds up. The first block, the first after a pause, and every block of a host API
    that gives no ADC time start afresh (an Afresh goes into the queue before them): nothing is filled then, the
    overflows are only counted. `trusted` is adc_trusted(): a host API whose ADC time is not the hardware's (WASAPI,
    ALSA) fills nothing either. A hole is never longer than the time since the callback before plus LOST_SLACK_S, so a
    device clock that steps cannot write hours of silence: that time is PortAudio's currentTime of the two callbacks
    (read before the callback waited for the GIL, so a callback held up by another thread does not shorten a real
    hole), or `clock` when the host API gives none.

    `unexplained` counts the overflows record()'s summary tells: those of a block recorded (not paused) with no hole
    found before it or before the block before it (PortAudio may say an overflow one callback late). An overflow whose
    audio was filled is told by that hole's note instead; one too short to fill (under the threshold), or on a host API
    without trusted times, is told by this count. `overflowed` counts them all."""
    def __init__(self, q, gate, overflows, rate=RATE, trusted=True, clock=time.monotonic):
        self.q, self.gate, self.overflows, self.rate = q, gate, overflows, rate
        self.trusted, self.clock = trusted, clock
        self.overflowed = 0                # this stream's overflows (overflows[0] counts every stream's, for @@STAT sys)
        self.unexplained = 0               # those of recorded blocks that no hole found accounts for
        self.measured = False              # a block came with an ADC time it can trust
        self.next_adc = None               # where the next block should begin; None: the next one starts afresh
        self.frames = 0                    # the frames of the block before
        self.called = None                 # (time, "pa" or "clock") when the callback of the block before began
        self.hole_before = False           # a hole was found before the block before

    def __call__(self, x, frames=None, when=None, status=None):
        overflow = status is not None and bool(getattr(status, "input_overflow", False))
        if overflow:
            self.overflows[0] += 1
            self.overflowed += 1
        if self.gate[0]:                   # paused: dropped, and the block after the resume starts afresh
            self.next_adc = None
            return
        n = len(x) if frames is None else int(frames)
        stamp = adc_time(when, "currentTime")
        now = (stamp, "pa") if stamp else (self.clock(), "clock")
        adc = adc_time(when) if self.trusted else 0.0
        hole = False
        if adc and self.next_adc is not None:
            limit = now[0] - self.called[0] + LOST_SLACK_S if self.called[1] == now[1] else float("inf")
            gap = min(adc - self.next_adc, limit)
            if gap > max(LOST_MIN_S, 1.5 * max(n, self.frames) / self.rate):
                self.q.put(LostAudio(int(round(gap * self.rate))))
                hole = True
        else:
            self.q.put(AFRESH)
        if adc:
            self.measured = True
            self.next_adc, self.frames = adc + n / self.rate, n
        else:
            self.next_adc = None
        if overflow and not (hole or self.hole_before):
            self.unexplained += 1
        self.called, self.hole_before = now, hole
        self.q.put(x.copy())


def lost_length(seconds):
    """A length of lost audio for a note: 0.4 s, 12 s, 3 min 5 s."""
    if seconds < 9.95:
        return f"{seconds:.1f} s"
    whole = int(round(seconds))
    return f"{whole // 60} min {whole % 60} s" if whole >= 60 else f"{whole} s"


class LostLog:
    """record()'s account of the audio one track lost (Capture's holes): how much silence each hole gets, and the notes.

    The wall-clock fill of record() (nothing came from a track for a while) may have written part of a hole already,
    and told it in its own note: that silence (`credit`) is not written or counted again; the rest of that hole, if the
    hole is longer, is written and counted here like any hole, so the notes add up to the silence written. The credit
    goes when a block comes that starts afresh (the silence lies behind it) or once the hole after it is filled; a
    block that followed the block before it was captured before the gap and only came late (a callback held up): the
    credit stays for the hole after it, unless more such late audio comes than the credit (then nothing was lost). The notes: one timed note for each minute of the recording that lost audio, at its first hole, with
    that minute's seconds and places (a recording starved for an hour gets 60 notes, not thousands), given once the
    minute is over; and a summary at the stop."""
    def __init__(self, who, rate=RATE):
        self.who, self.rate = who, rate
        self.credit = 0                    # silence the wall-clock fill wrote that no hole has taken yet, in samples
        self.late = 0                      # samples of blocks that came late after that fill (captured before its gap)
        self.minutes = {}                  # minute of the recording -> [position of its first hole, samples lost, places]
        self.samples = self.places = 0     # in all

    def filled(self, samples):
        """The wall-clock fill wrote `samples` of silence on this track."""
        self.credit += samples

    def afresh(self):
        """The next block starts afresh (Afresh): the silence the wall-clock fill wrote lies behind it."""
        self.credit = self.late = 0

    def block(self, samples):
        """A block of `samples` that followed the block before it came."""
        if self.credit:
            self.late += samples
            if self.late >= self.credit:       # as much audio came late as the fill wrote: none was lost
                self.credit = self.late = 0

    def hole(self, samples, at):
        """The samples of silence a hole of `samples` at position `at` (samples written so far) gets: what the wall-clock
        fill has not written yet. That much is counted for the notes (the fill told its own part), unless it is under
        LOST_MIN_S: a rest that small is the jitter between the wall clock and the device's, written but not told."""
        fill = max(0, samples - self.credit)
        self.credit = self.late = 0
        if fill > LOST_MIN_S * self.rate:
            minute = self.minutes.setdefault(at // (60 * self.rate), [at, 0, 0])
            minute[1] += fill
            minute[2] += 1
            self.samples += fill
            self.places += 1
        return fill

    def due(self, position, final=False):
        """The timed notes of the minutes that are over at `position` (samples written), or of all of them with `final`
        (the recording's last minute then ends where the recording does)."""
        out = []
        for minute in sorted(self.minutes):
            end = (minute + 1) * 60
            if not final and position < end * self.rate:
                break
            first, samples, places = self.minutes.pop(minute)
            head = f"[{hms(first / self.rate)}] {self.who} lost {lost_length(samples / self.rate)} of audio "
            out.append(head + ("here (the computer was busy); the gap was filled with silence" if places == 1 else
                               f"in {places} places between here and {hms(min(end, position / self.rate))} (the "
                               "computer was busy); the gaps were filled with silence"))
        return out

    def summary(self, overflows):
        """The notes at the stop: the audio lost in all (the holes filled); and `overflows`, the overflows no hole
        accounts for (Capture.unexplained: on a host API without trusted times, or too short to tell from jitter, under
        LOST_MIN_S or 1.5 blocks), whose length is not known. An empty list when there is nothing to tell."""
        out = []
        if self.places:
            out.append(f"{self.who} lost {lost_length(self.samples / self.rate)} of audio in {self.places} "
                       f"place{'s' if self.places != 1 else ''} (the computer was busy); "
                       + ("the gap was" if self.places == 1 else "the gaps were") + " filled with silence")
        if overflows:
            out.append(f"{self.who} input overflowed {overflows} time{'s' if overflows != 1 else ''}: some audio may be "
                       "missing")
        return out


def resolve_device(spec, what="input"):
    """Turns `--device` / `--system-device` into what sounddevice takes: an index as it is (checked to be an input), a name by
    an exact match among the input devices (the same case first, then any case), else a part of a name that fits exactly
    one of them (so `--device "MacBook Pro Microphone"` and `--device jabra` both work); `name#k` is the k-th input of
    exactly that name, for two identical devices (the app sends this when the chosen microphone has a twin). None stays
    None (the default input). Anything that does not name exactly one device stops here with the list, before the
    recording folder is made. On Windows only the WASAPI host API's inputs count (wasapi_api), indexes too."""
    if spec is None:
        return None
    import sounddevice as sd
    devices = [(i, d) for i, d in enumerate(sd.query_devices()) if d.get("max_input_channels", 0) > 0]
    api = wasapi_api(sd)
    if api is not None:
        devices = [(i, d) for i, d in devices if d.get("hostapi") == api]
    listing = "\n".join(f"  {i:>3}  {d['name']}" for i, d in devices) or "  (none)"
    text = str(spec).strip()
    if text.isdigit():
        if int(text) not in {i for i, _ in devices}:
            sys.exit(f"{text} is not an input device. The input devices are (index  name):\n{listing}\nNothing was started.")
        return int(text)
    twin = re.fullmatch(r"(.+)#(\d+)", text)
    if twin and int(twin.group(2)) >= 1:
        same = [i for i, d in devices if d["name"].strip() == twin.group(1).strip()]
        if len(same) >= int(twin.group(2)):
            return same[int(twin.group(2)) - 1]
        sys.exit(f"{text!r} asks for input number {twin.group(2)} of the name {twin.group(1).strip()!r}, but {len(same)} "
                 f"input{'s' if len(same) != 1 else ''} of that name {'are' if len(same) != 1 else 'is'} connected (index  name):\n{listing}\nNothing was started.")
    same = [i for i, d in devices if d["name"].strip() == text]
    if len(same) == 1:
        return same[0]
    exact = same or [i for i, d in devices if d["name"].strip().lower() == text.lower()]
    if len(exact) == 1:
        return exact[0]
    partial = [i for i, d in devices if text.lower() in d["name"].lower()]
    if len(partial) == 1:
        return partial[0]
    if not exact and not partial:
        sys.exit(f"No {what} device is called {text!r}. The input devices are (index  name):\n{listing}\nNothing was started.")
    found = exact or partial
    sys.exit(f"{len(found)} input devices match {text!r}; give the index instead, or NAME#2 for the second input of a name (index  name):\n"
             + "\n".join(f"  {i:>3}  {dict(devices)[i]['name']}" for i in found) + "\nNothing was started.")


def record(name, hours, device, system_device=None, live=None, notes=None, check=None):
    """Records the microphone (device) to mic.wav, and with system_device (a loopback or monitor input that carries what
    the computer plays: the other side of a call) also to system.wav, both from the same moment. Returns (folder, mic, system).
    The recording stops after `hours` of recorded audio (not wall-clock time: a sleeping computer does not use up the
    limit); NOTICE_S before that a notice is given, and SIGUSR1 (the app's "Extend") adds EXTEND_S. SIGUSR2 (the app's
    "Pause") pauses the recording and, sent again, resumes it: nothing is written meanwhile (the recording and its
    transcript have one timeline without the pause) and a timed note says where and for how long. `live`, when given,
    is a dict of transcription settings (language, granularity, me, them): speech is transcribed while the recording
    goes on, so that only the tail is left to do at the end. `notes`, when given, collects every note the recording gave,
    for the transcription that follows. With MT_CONTROL=stdin the lines pause, resume, extend, stop and cancel do what
    SIGUSR2, SIGUSR1, SIGINT and SIGTERM do (see Control); the signals keep working beside them. `check` goes to _new_dir
    (main's Windows path check, for a folder numbered -2 …). The live marker is held throughout, live or not, so a
    processing job in another process pauses until the recording has ended (pause_for_recording); it is let go on every
    way out, before a final pass of this process begins. Audio an input lost (Capture) is filled with silence and told:
    a timed note per minute that lost any, and a summary at the stop; that needs the hardware's time of each block (Core
    Audio, adc_trusted): elsewhere, and for overflows too short to fill, the summary says how often the input overflowed."""
    marker = live_marker()
    try:
        return _record(name, hours, device, system_device, live, notes, check)
    finally:
        marker.free()


def _record(name, hours, device, system_device, live, notes, check):
    """record()'s work, with its live marker held."""
    import signal
    extensions = [0]
    gate = [False]                             # closed while paused: the capture callbacks drop their blocks at once
    toggles = []                               # when each pause/resume came, for the bookkeeping in the loop
    collected = notes if notes is not None else []

    def tell(text):
        collected.append(text)
        note(text)

    def on_extend(*_):
        extensions[0] += 1

    def on_pause(*_):
        gate[0] = not gate[0]                  # takes effect in the next audio callback: nothing said after Pause is queued
        toggles.append(time.monotonic())

    overflows = [0]                            # blocks the audio device dropped (sounddevice's input_overflow): @@STAT sys

    def on_cancel(signum, _):
        raise RecordingCancelled(signal.Signals(signum).name)

    # The control channel (MT_CONTROL=stdin; see Control): its reader thread only sets what the loop below acts on at its
    # next turn. Pause and resume close and open the gate at once, as the SIGUSR2 handler does, but say which: a second
    # pause is not a resume. Extend, stop and cancel wait in `commands` for the loop (stop leaves it the way Ctrl+C does,
    # cancel raises RecordingCancelled there); the end of stdin is a stop.
    commands = []

    def set_gate(closed):
        def act():
            if gate[0] != closed:
                gate[0] = closed
                toggles.append(time.monotonic())
        return act
    # The handlers go in before the slow imports: an "Extend" sent while the recorder is still starting must count, not kill it
    # (main() makes SIGUSR1 a harmless flag even earlier, on_go_on), and a Cancel must save what there is.
    previous = {}
    for sig_name, handler in (("SIGUSR1", on_extend), ("SIGUSR2", on_pause), ("SIGTERM", on_cancel), ("SIGHUP", on_cancel)):
        if hasattr(signal, sig_name):
            previous[sig_name] = signal.signal(getattr(signal, sig_name), handler)
    previous_control = CONTROL.listen({"pause": set_gate(True), "resume": set_gate(False),
                                       "extend": lambda: commands.append("extend"), "stop": lambda: commands.append("stop"),
                                       "cancel": lambda: commands.append("cancel"), "eof": lambda: commands.append("stop")})
    cancelled = None
    import sounddevice as sd

    def release():                                 # before the folder exists: the handlers back as the caller had them
        for sig_name, handler in previous.items():
            signal.signal(getattr(signal, sig_name), handler)
        CONTROL.listen(previous_control)

    if "cancel" in commands:                       # cancelled while starting, before the folder exists (as SIGTERM then)
        release()
        raise RecordingCancelled("cancel on stdin")
    try:
        d = _new_dir(name, check)                  # another recording of that name in the same second takes -2
    except BaseException:                          # no folder (refused by `check`, or DATA unusable): nothing was recorded
        release()
        raise
    if EVENTS:
        ev("FOLDER", d)                            # the app keeps a folder being recorded out of its lists
    mic_wav = d / ("mic.wav" if system_device is not None else "audio.wav")
    sys_wav = d / "system.wav" if system_device is not None else None
    last_sync = time.time()
    tracks = [(mic_wav, device)] + ([(sys_wav, system_device)] if sys_wav else [])
    queues = [queue.Queue() for _ in tracks]
    captures = [[] for _ in tracks]          # every Capture of a track (a reopened stream has a new one)
    lost = [LostLog("The microphone" if i == 0 else "The computer's sound") for i in range(len(tracks))]
    limit = int(round(hours * 3600))         # recorded seconds
    written = [0] * len(tracks)              # samples written per track; the recording's clock is the longer one
    noticed = False
    peaks, level_sq, level_n, last_level = [0.0] * len(tracks), 0.0, 0, time.monotonic()   # the loudest sample per track
    t0 = time.monotonic()
    last_block = [t0] * len(tracks)          # when each track last delivered sound
    stalled, reopened, next_reopen = False, 0, 0.0
    paused, pause_began, paused_total = False, 0.0, 0.0   # wall seconds spent paused: taken out of every wall-clock comparison
    print(f"Recording to {d} ({recording_controls(limit)})", file=sys.stderr)
    files, streams, worker = [], [], None

    trusted = [adc_trusted(sd, dev) for _, dev in tracks]    # ADC times stamped by the hardware (Core Audio): holes filled

    def capture(i):
        callback = Capture(queues[i], gate, overflows, trusted=trusted[i])
        captures[i].append(callback)
        return callback

    def take(i, item):
        """One item of track i's queue into its file and the live feed: a block, or the silence for a hole (LostAudio)
        less what the wall-clock fill below has written of it already (LostLog.hole); an Afresh only tells LostLog."""
        if isinstance(item, Afresh):
            lost[i].afresh()
            return
        if isinstance(item, LostAudio):
            n = lost[i].hole(item.samples, written[i])
            if not n:
                return
            import numpy as np
            item = np.zeros((n, 1), dtype="int16")
        else:
            lost[i].block(len(item))
        files[i].write(item)
        if worker:
            worker.tracks[i].feed(item)
        written[i] += len(item)
    if live is not None:
        allowed = parse_languages(live.get("language"))
        names = [live.get("me", "You"), live.get("them", "Them")] if sys_wav else [None]
        live_tracks = [LiveTrack(str(wav), d, f".{k}" if sys_wav else "", wav, allowed, live.get("granularity", "auto"),
                                 speaker_name(names[k - 1], ("You", "Them")[k - 1]) if sys_wav else None, engine_name(),
                                 mic=k == 1)
                       for k, (wav, _) in enumerate(tracks, 1)]
        worker = LiveWorker(live_tracks, targets=live.get("targets") or (), offline=live.get("offline", False),
                            hand_on=live.get("hand_on", False))
        worker.overflows = overflows
        worker.start()
    try:
        for i, (wav, dev) in enumerate(tracks):
            files.append(WavFile(wav))
            streams.append(sd.InputStream(samplerate=RATE, channels=1, dtype="int16", device=dev, callback=capture(i),
                                          **stream_options(sd, dev)))
        for stream in streams:
            stream.start()
        while max(written) < limit * RATE:
            time.sleep(0.5)
            now = time.monotonic()
            while toggles:                             # "Pause" / "Resume" (SIGUSR2): the gate closed or opened at that moment
                at = toggles.pop(0)
                if not paused:
                    paused, pause_began = True, at
                    print("paused", file=sys.stderr)
                else:
                    paused = False
                    paused_total += at - pause_began
                    last_block = [now] * len(tracks)   # the stall check starts afresh: nothing was expected meanwhile
                    tell(pause_note(max(written) / RATE, at - pause_began))
                    print("recording", file=sys.stderr)
            stopping = False
            while commands:                            # the control channel's extend, stop and cancel (MT_CONTROL=stdin)
                verb = commands.pop(0)
                if verb == "extend":
                    extensions[0] += 1                 # counted here, on the loop's thread: applied below, as SIGUSR1's
                elif verb == "cancel":
                    raise RecordingCancelled("cancel on stdin")
                else:
                    stopping = True
            if stopping:
                break                                  # as Ctrl+C: the finally below closes, drains and saves
            arrived = [False] * len(tracks)
            for i, q in enumerate(queues):
                while not q.empty():                   # only what the open gate let through (nothing from the pause)
                    block = q.get()
                    take(i, block)
                    if isinstance(block, (LostAudio, Afresh)):   # silence for audio the input lost, or a mark
                        continue
                    arrived[i] = True
                    import numpy as np
                    samples = np.asarray(block, dtype="float32") / 32768.0
                    peaks[i] = max(peaks[i], float(np.max(np.abs(samples))) if samples.size else 0.0)
                    if i == 0:
                        level_sq += float(np.sum(samples * samples)); level_n += samples.size
                for text in lost[i].due(written[i]):   # a minute that lost audio is over: its note
                    tell(text)
            if paused:
                if EVENTS and now - last_level >= 1:
                    ev("LEVEL", 0.0)
                    level_sq, level_n, last_level = 0.0, 0, now
                continue
            now = time.monotonic()
            for i in range(len(tracks)):
                if arrived[i]:
                    last_block[i] = now
            if arrived[0]:
                stalled = False
            if EVENTS and now - last_level >= 1 and level_n:
                ev("LEVEL", round(min(1.0, (level_sq / level_n) ** 0.5 * 4), 3))      # a speaking voice reaches about 0.25 RMS
                level_sq, level_n, last_level = 0.0, 0, now
            # A microphone that stops delivering (unplugged, the headset that was the input gone): say so and try to reopen
            # it a few times, REOPEN_S apart, whether or not anything arrives meanwhile.
            quiet = now - last_block[0]
            if not arrived[0] and quiet > 5:
                if not stalled:
                    stalled = True
                    tell(f"No sound has come from the microphone for {int(quiet)} s" + (": trying to reopen it" if reopened < 3 else ""))
                if reopened < 3 and now >= next_reopen:
                    reopened += 1
                    next_reopen = now + REOPEN_S
                    try:
                        streams[0].stop(); streams[0].close()
                        streams[0] = sd.InputStream(samplerate=RATE, channels=1, dtype="int16", device=device,
                                                    callback=capture(0), **stream_options(sd, device))
                        streams[0].start()
                    except Exception as e:
                        tell(f"The microphone could not be reopened: {e}" + (f"; trying again in {REOPEN_S} s" if reopened < 3 else ""))
            # Each track's clock is the samples written to it. When the wall clock has run far ahead of a track while nothing
            # arrived on it (the computer slept, that device went away), that track's gap is filled with silence, so the
            # timelines stay right; a track that goes on delivering is not touched.
            for i, f in enumerate(files):
                gap = (now - t0 - paused_total) * RATE - written[i]
                if not arrived[i] and gap > 2 * RATE:
                    import numpy as np
                    silence = np.zeros((int(gap), 1), dtype="int16")
                    f.write(silence)
                    if worker:
                        worker.tracks[i].feed(silence)
                    written[i] += int(gap)
                    lost[i].filled(int(gap))           # not filled again when the stream's next block shows the hole
                    which = "" if len(files) == 1 else (" on the microphone" if i == 0 else " on the computer's sound")
                    tell(f"A gap of {lost_length(gap / RATE)} with no sound{which} (the computer slept or was too busy, or the device went away) was filled with silence")
            if extensions[0]:
                limit += EXTEND_S * extensions[0]
                extensions[0] = 0
                noticed = False
                tell(f"Recording extended: it now stops after {_limit_text(limit)}")
            if not noticed and limit > NOTICE_S and max(written) >= (limit - NOTICE_S) * RATE:
                noticed = True
                left = NOTICE_S // 60 and f"{NOTICE_S // 60} minutes" or f"{NOTICE_S} seconds"
                tell(f"The recording stops in {left} ({_limit_text(limit)} limit)")
            if time.time() - last_sync > 30:          # the header is patched too: the file is valid up to here if the app dies
                for f in files:
                    f.flush()
                last_sync = time.time()
            if not EVENTS:                             # the window has its own timer; and a fragment without a line end
                print(f"\r{max(written) // RATE // 60:>4} min", end="", file=sys.stderr)   # would glue itself to the next event
        else:
            tell(f"Recording stopped at the {_limit_text(limit)} limit")
    except KeyboardInterrupt:
        pass
    except RecordingCancelled as e:
        cancelled = e
    finally:
        for name, handler in previous.items():
            signal.signal(getattr(signal, name), handler)
        # The loop no longer reads `commands`: from here on (the live tail can take a while) a cancel on stdin is what
        # SIGTERM now is, the end of the process at once (Control.dispatch with no handler for it); stop, the end of
        # stdin, pause, resume and extend change nothing.
        CONTROL.listen({verb: (lambda: None) for verb in ("pause", "resume", "extend", "stop", "eof")})
        if toggles and not paused:                     # a Pause that came just before the stop
            paused, pause_began = True, toggles[0]
        if paused:                                     # stopped while paused: the pause is still told
            tell(pause_note(max(written) / RATE, time.monotonic() - pause_began))
        for stream in streams:
            for step in (stream.stop, stream.close):
                try:
                    step()
                except Exception as e:                 # a vanished device must not keep the files from being closed
                    print(f"warning: {e}", file=sys.stderr)
        for i, (f, q) in enumerate(zip(files, queues)):
            while not q.empty():
                take(i, q.get())
            f.close()
        if worker:
            if EVENTS:
                ev("STAGE", "Finishing what was transcribed live")
            worker.stop()
        CONTROL.listen(previous_control)           # last: an end of stdin while the live tail was finished changed nothing
    print(f"\nSaved {d}", file=sys.stderr)
    for i, log in enumerate(lost):                 # the audio the inputs lost: the minutes not told yet, then in all
        for text in log.due(written[i], final=True):
            tell(text)
        for text in log.summary(sum(c.unexplained for c in captures[i])):
            tell(text)
    if written[0] > RATE * 10 and peaks[0] < SILENT_PEAK:
        tell("The recording is silent: was the right microphone chosen, and is it allowed under "
             + windows_text("Settings > Privacy & security > Microphone (Let desktop apps access your microphone)?",
                            "Privacy & Security?"))
    if sys_wav and written[1] > RATE * 10 and peaks[1] < SILENT_PEAK:
        tell("The computer's sound was silent for the whole recording: was anything playing, and is the right loopback device "
             "chosen (see `devices`" + windows_text("; on Windows a Stereo Mix input or a virtual audio cable", "") + ")?")
    if cancelled:
        cancelled.folder = d                      # main() names the folder the audio was kept in
        raise cancelled
    return d, mic_wav, sys_wav


# ---------- transcribe ----------
def group_spans(spans, rate=RATE, min_s=MIN_S, max_s=CHUNK_S):
    """Merge VAD speech spans (in samples) into chunks of min_s..max_s seconds, split at pauses."""
    chunks = []
    for s in spans:
        if chunks and chunks[-1][1] - chunks[-1][0] < min_s * rate and s["end"] - chunks[-1][0] <= max_s * rate:
            chunks[-1][1] = s["end"]
        else:
            chunks.append([s["start"], s["end"]])
    return chunks


def audio_tracks(src):
    """Number of audio tracks in the file (0 for a silent video); None when ffprobe cannot tell."""
    ensure_ffmpeg()
    try:
        done = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=index",
                               "-of", "csv=p=0", str(src)], capture_output=True, encoding="utf-8", errors="replace",
                              **child_options())   # ffprobe writes UTF-8 (a path in an error); a cp1252 decode would fail
    except FileNotFoundError:
        return None
    return len(done.stdout.split()) if done.returncode == 0 else None


def cut_short_wav(src):
    """Whether src is a WAV in the layout WavFile and the app's WavWriter write (one 16-byte PCM fmt chunk, then the data,
    a 44-byte header) whose header counts less sound than the file holds: a recording cut short before its header was
    patched (the app's headers are patched every 30 s and at Stop; in 1.10.0 a Stop that never finished left one stale).
    ffmpeg stops at the header's count, so such a file is read with -ignore_length. A file whose extra bytes begin like a
    chunk (an imported WAV's LIST or id3 metadata after its data) is not one: those bytes are not sound."""
    try:
        with open(src, "rb") as f:
            head = f.read(48)
            if (len(head) < 44 or head[:4] != b"RIFF" or head[8:16] != b"WAVEfmt " or head[36:40] != b"data"
                    or struct.unpack("<IH", head[16:22]) != (16, 1)):
                return False
            counted = struct.unpack("<I", head[40:44])[0]
            size = os.path.getsize(src)
            if 44 + counted >= size:
                return False
            f.seek(44 + counted)
            after = f.read(4)
        return not (len(after) == 4 and all(48 <= c <= 57 or 65 <= c <= 90 or 97 <= c <= 122 or c == 32 for c in after))
    except (OSError, struct.error):
        return False


def load_audio(src, track=None):
    """The sound of any audio or video file ffmpeg can read -> mono 16 kHz float32 samples.

    A video's picture is dropped. With several audio tracks the first is used unless track (0-based) says otherwise."""
    import numpy as np

    n = audio_tracks(src)
    if n == 0:
        raise RuntimeError(f"{src} has no audio track")
    if track is not None and n is not None and track >= n:
        raise RuntimeError(f"{src} has {n} audio track(s); --track {track} does not exist (numbering starts at 0)")
    if n and n > 1 and track is None:
        print(f"note: {src} has {n} audio tracks; using track 0 (choose with --track N, from 0 to {n - 1})",
              file=sys.stderr)
    ensure_ffmpeg()
    whole = ["-ignore_length", "1"] if cut_short_wav(src) else []      # read past a stale header to the end of the file
    try:
        raw = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", *whole, "-i", str(src), "-map", f"0:a:{track or 0}",
                              "-vn", "-f", "f32le", "-ac", "1", "-ar", str(RATE), "-"], capture_output=True, **child_options())
    except FileNotFoundError:
        raise RuntimeError("ffmpeg is not available: the engine could not fetch it (no internet?) and the system has none "
                           f"({ffmpeg_hint()})")
    if raw.returncode:
        raise RuntimeError(f"ffmpeg could not read {src}: {raw.stderr.decode(errors='replace').strip()[:300]}")
    return np.frombuffer(raw.stdout, np.float32)


@functools.lru_cache(maxsize=1)
def cpu_threads():
    """All cores; on Apple silicon the performance cores only (the efficiency cores slow a shared workload down).
    MT_THREADS overrides it: the app sets it to half the cores for a recording (or a call's follower) started while a
    processing job runs (since 1.15.1 a job does not start beside a recording, and pauses while one runs)."""
    if os.environ.get("MT_THREADS", "").isdigit() and int(os.environ["MT_THREADS"]) > 0:
        return int(os.environ["MT_THREADS"])
    try:
        if sys.platform == "darwin":
            out = subprocess.run(["sysctl", "-n", "hw.perflevel0.physicalcpu"], capture_output=True, text=True, timeout=5,
                                 **child_options())
            if out.returncode == 0 and out.stdout.strip().isdigit():
                return int(out.stdout.strip())
    except Exception:
        pass
    return os.cpu_count() or 4


# ---------- the GPU: CUDA through CTranslate2, with the CPU to fall back on ----------
def compute_device():
    """MT_DEVICE: auto (the default: CUDA when CTranslate2 counts an NVIDIA GPU, the CPU when CUDA then fails to load or
    to decode; see gpu_checked), cuda (CUDA only: a failure is an error, not the fallback; for testing a GPU), cpu (never
    CUDA)."""
    choice = os.environ.get("MT_DEVICE", "auto").strip().lower() or "auto"
    if choice not in ("auto", "cuda", "cpu"):
        sys.exit(f"MT_DEVICE={choice!r} is not available; use auto, cuda or cpu. Nothing was started.")
    return choice


def gpu_checked():
    """Whether a CUDA model is tried at load (a warm-up decode or translation) and, with MT_DEVICE=auto, replaced by the
    CPU when that fails: on Windows, where a driver without CUDA 12 or cuBLAS is common, and wherever MT_DEVICE is set.
    On macOS and Linux without MT_DEVICE the models load exactly as before 1.11.0 (CUDA with no warm-up when a GPU is
    counted, a CUDA fault an error); the Mac counts no GPU, so it never gets here."""
    return sys.platform == "win32" or bool(os.environ.get("MT_DEVICE", "").strip())


_NVIDIA_HANDLES = []          # the DLL folders added and the libraries loaded, kept for the life of the process


def site_packages():
    """This Python's own site-packages folders (a venv's, the user's when it is in use, the installation's), absolute:
    where pip puts the nvidia-* wheels."""
    import site
    import sysconfig
    folders = []
    for get in (lambda: site.getsitepackages(), lambda: [site.getusersitepackages()] if site.ENABLE_USER_SITE else [],
                lambda: [sysconfig.get_paths()["purelib"], sysconfig.get_paths()["platlib"]]):
        try:
            folders += [f for f in get() if f and os.path.isabs(f) and f not in folders]
        except Exception:
            pass
    return folders


@functools.lru_cache(maxsize=1)
def nvidia_libraries():
    """Windows: the CUDA libraries pip installs from requirements-cuda-windows.txt (site-packages\\nvidia\\<lib>\\bin) made
    findable for CTranslate2, which loads cuBLAS by name (cublas64_12.dll) only when it first computes on the GPU, from
    folders Windows does not search. Each bin folder goes onto the DLL search path (os.add_dll_directory) and in front of
    PATH (for a library that searches the classic way), and cuBLASLt, cuBLAS and NVRTC (which cuBLAS requires) are loaded
    by full path at once: a later load by name then finds the module already in the process (os.add_dll_directory alone
    covers only loads that ask for it; critic.md 3.7). NVRTC's .alt.dll twin is not loaded. cuDNN is not loaded: the
    Windows ctranslate2.dll 4.9.1 names no cuDNN library or function (its Conv1D has its own GPU code), so the dispatcher
    cudnn64_9.dll its wheel ships stays unused. Only this Python's own site-packages folders are searched, never the
    current folder or another sys.path entry: a DLL found there would be loaded into the process (a planted
    cublas64_12.dll in a downloads folder). Every step may fail (no wheels, a missing dependency): nothing is said here,
    a CUDA model that then cannot load falls back to the CPU with a note. Returns the names of the libraries loaded."""
    if sys.platform != "win32":
        return []
    loaded = []
    try:
        import ctypes
        folders = []
        for entry in site_packages():
            root = Path(entry) / "nvidia"
            if root.is_dir():
                folders += [b for b in sorted(root.glob("*/bin")) if b.is_dir() and b not in folders]
        for folder in folders:
            try:
                _NVIDIA_HANDLES.append(os.add_dll_directory(str(folder)))
            except Exception:
                pass
        if folders:
            os.environ["PATH"] = os.pathsep.join([str(f) for f in folders] + [os.environ.get("PATH", "")])
        seen = set()
        for pattern in ("cublasLt64_12.dll", "cublas64_12.dll", "nvrtc64_12*.dll", "nvrtc-builtins64_12*.dll"):
            for folder in folders:
                for dll in sorted(folder.glob(pattern)):
                    if dll.name.lower() in seen or dll.name.lower().endswith(".alt.dll"):
                        continue
                    seen.add(dll.name.lower())
                    try:
                        _NVIDIA_HANDLES.append(ctypes.WinDLL(str(dll)))
                        loaded.append(dll.name)
                    except OSError:
                        pass
    except Exception:
        pass
    return loaded


def import_ctranslate2():
    if sys.platform == "win32" and compute_device() != "cpu":
        nvidia_libraries()
    import ctranslate2
    return ctranslate2


def cuda_wanted(ctranslate2):
    """Whether a model is first tried on CUDA: MT_DEVICE=cuda, or auto with a GPU that CTranslate2 counts."""
    choice = compute_device()
    if choice != "auto":
        return choice == "cuda"
    try:
        return ctranslate2.get_cuda_device_count() > 0
    except Exception:
        return False


def gpu_failed(what, error):
    """A model could not use the GPU: a note (it then runs on the CPU), or with MT_DEVICE=cuda the error itself."""
    if compute_device() == "cuda":
        raise error
    first = (str(error).strip().splitlines() or [""])[0][:200]
    note(f"The GPU could not be used for {what} ({type(error).__name__}: {first}); it runs on the CPU instead "
         "(MT_DEVICE=cpu skips the attempt)")


def warm_up_whisper(model):
    """One decode of a second of silence: CTranslate2 loads cuBLAS and runs its first CUDA kernels only when it first
    computes, so a GPU without a working CUDA 12 / cuBLAS fails here, where the CPU can still take over, rather than in
    the middle of a job."""
    import numpy as np
    segments, _ = model.transcribe(np.zeros(RATE, dtype=np.float32), language="en", beam_size=1, vad_filter=False,
                                   condition_on_previous_text=False)
    list(segments)


@functools.lru_cache(maxsize=1)
def get_model():
    """The Whisper model on CTranslate2: on CUDA in float16 when a GPU is counted (MT_DEVICE), on the CPU in int8 when that
    fails to load or to decode (with a note; gpu_checked), and as always on the CPU in int8 otherwise."""
    ctranslate2 = import_ctranslate2()
    from faster_whisper import WhisperModel

    def load(**kw):
        try:
            return WhisperModel(WHISPER, local_files_only=True, cpu_threads=cpu_threads(), **kw)   # no network when the model is already here
        except Exception as e:
            # On CUDA it is fetched only when it is not downloaded yet (huggingface_hub's LocalEntryNotFoundError is a
            # FileNotFoundError): a GPU that fails otherwise leaves the model to the CPU at once, not after a request to
            # the Hub that fails the same way (or waits for its timeout offline).
            if kw.get("device") == "cuda" and not isinstance(e, FileNotFoundError):
                raise
            return WhisperModel(WHISPER, cpu_threads=cpu_threads(), **kw)
    if cuda_wanted(ctranslate2):
        if not gpu_checked():
            return load(compute_type="float16")         # as before 1.11.0: CTranslate2's own choice of device, CUDA
        try:
            model = load(device="cuda", compute_type="float16")
            warm_up_whisper(model)
            return model
        except Exception as e:
            gpu_failed("the speech model", e)
            return load(device="cpu", compute_type="int8")
    if compute_device() == "cpu":
        return load(device="cpu", compute_type="int8")
    return load(compute_type="int8")                    # as before: CTranslate2's own choice of device, with no GPU the CPU


@functools.lru_cache(maxsize=None)
def ensure_ffmpeg():
    """ffmpeg and ffprobe on PATH: the system's when present, else the ones the engine fetches once (the static-ffmpeg
    package, about 80 MB, kept in FFMPEG_DIR beside the data folder). Returns True when both can be used."""
    import shutil
    if shutil.which("ffmpeg") and shutil.which("ffprobe"):
        return True
    try:
        from static_ffmpeg import run
    except ImportError:
        return False
    try:
        if not FFMPEG_DIR.exists():
            text = "Fetching ffmpeg and ffprobe (once, about 80 MB)"
            ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
        # The archive holds a platform folder (darwin_arm64, darwin, ...) that static-ffmpeg unpacks beside download_dir,
        # then looks for the binaries inside download_dir: so download_dir must be that platform folder.
        ffmpeg, ffprobe = run.get_or_fetch_platform_executables_else_raise(download_dir=str(FFMPEG_DIR / run.get_platform_key()))
    except Exception as e:
        print(f"warning: ffmpeg could not be fetched: {e}", file=sys.stderr)
        return False
    for tool in (ffmpeg, ffprobe):
        folder = os.path.dirname(tool)
        if folder not in os.environ.get("PATH", "").split(os.pathsep):
            os.environ["PATH"] = folder + os.pathsep + os.environ.get("PATH", "")
    return bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))


def _decode_signals(temperature, compression_ratio):
    """The temperature the decode ended at and its compression ratio, when the engine reports them (screen_made_up reads
    them: a decode that still fails Whisper's thresholds at a temperature above 0 is one Whisper itself rejected)."""
    out = {}
    if temperature is not None:
        out["temp"] = float(temperature)
    if compression_ratio is not None:
        out["cr"] = float(compression_ratio)
    return out


def _segment(s):
    return {"start": float(s.start), "end": float(getattr(s, "end", s.start)), "text": s.text,
            "logprob": float(getattr(s, "avg_logprob", 0.0) or 0.0),
            **_decode_signals(getattr(s, "temperature", None), getattr(s, "compression_ratio", None))}


class CT2Engine:
    """faster-whisper on CTranslate2 (the CPU, or CUDA when present). A chunk is encoded once: the language probabilities
    and the decoding both come from that one encoder pass (faster-whisper's own transcribe() encodes twice when it has to
    detect the language). When the library's internals are not as expected, transcribe() is used as before."""
    name = "ct2"

    def __init__(self, model):
        self.model = model
        self.single_pass = False
        try:
            import dataclasses
            import inspect
            from faster_whisper.audio import pad_or_trim
            from faster_whisper.transcribe import Tokenizer, TranscriptionOptions, get_suppressed_tokens

            self._tokenizer, self._options, self._suppressed, self._pad = Tokenizer, TranscriptionOptions, get_suppressed_tokens, pad_or_trim
            self._defaults = {k: v.default for k, v in inspect.signature(model.transcribe).parameters.items()}
            self._fields = [f.name for f in dataclasses.fields(TranscriptionOptions)]
            self.single_pass = (all(hasattr(model, a) for a in ("feature_extractor", "encode", "generate_segments", "hf_tokenizer"))
                                and hasattr(model.model, "detect_language")
                                and all(n in self._defaults or n == "temperatures" for n in self._fields))
        except Exception:
            self.single_pass = False

    def analyse(self, chunk, detect=True):
        """What a chunk needs before decoding. `.probs` = [(language, probability), ...] best first (None without detection)."""
        if not self.single_pass:
            state = SimpleNamespace(chunk=chunk, probs=None, decoded=None, segments=None)
            if detect:
                segs, info = self.model.transcribe(chunk, language=None, vad_filter=False, condition_on_previous_text=False)
                probs = info.all_language_probs or [(info.language, info.language_probability)]
                state.probs = sorted(probs, key=lambda x: -x[1])
                state.decoded, state.segments = info.language, [_segment(s) for s in segs]
            return state
        features = self.model.feature_extractor(chunk)
        # Exactly the window generate_segments() encodes for its first (and, for a chunk of at most 30 s, only) pass:
        # the last frame is left out (content_frames = frames - 1), then padded to 30 s.
        window = min(self.model.feature_extractor.nb_max_frames, features.shape[-1] - 1)
        enc = self.model.encode(self._pad(features[..., :window]))
        probs = None
        if detect:
            if getattr(self.model.model, "is_multilingual", True):
                probs = [(token[2:-2], prob) for token, prob in self.model.model.detect_language(enc)[0]]
            else:
                probs = [("en", 1.0)]
        return SimpleNamespace(chunk=chunk, features=features, enc=enc, probs=probs)

    def decode(self, state, language):
        """The segments of a chunk decoded in `language`: [{start, end, text, logprob}, ...], times within the chunk."""
        if not self.single_pass:
            if state.segments is not None and state.decoded == language:
                return state.segments
            segs, _ = self.model.transcribe(state.chunk, language=language, vad_filter=False, condition_on_previous_text=False)
            return [_segment(s) for s in segs]
        tokenizer = self._tokenizer(self.model.hf_tokenizer, getattr(self.model.model, "is_multilingual", True),
                                    task="transcribe", language=language)
        values = dict(self._defaults, condition_on_previous_text=False)
        opts = {}
        for name in self._fields:
            if name == "temperatures":
                t = values["temperature"]
                opts[name] = list(t) if isinstance(t, (list, tuple)) else [t]
            elif name == "suppress_tokens":
                opts[name] = self._suppressed(tokenizer, values[name]) if values[name] else values[name]
            else:
                opts[name] = values[name]
        segments = self.model.generate_segments(state.features, tokenizer, self._options(**opts), False, state.enc)
        return [_segment(s) for s in segments]


# The Apple-GPU engine: mlx-whisper on Apple silicon (macOS 14 or newer, Python 3.10 or newer; requirements-mlx.txt).
# MT_WHISPER_MODEL names the size for both engines; MT_MLX_MODEL names an MLX repository outright.
MLX_MODELS = {"large-v3-turbo": "mlx-community/whisper-large-v3-turbo", "turbo": "mlx-community/whisper-large-v3-turbo",
              "large-v3": "mlx-community/whisper-large-v3-mlx", "medium": "mlx-community/whisper-medium-mlx",
              "small": "mlx-community/whisper-small-mlx", "base": "mlx-community/whisper-base-mlx",
              "tiny": "mlx-community/whisper-tiny-mlx"}


def mlx_repo():
    named = os.environ.get("MT_MLX_MODEL")
    if named:
        return named
    return WHISPER if "/" in WHISPER else MLX_MODELS.get(WHISPER, f"mlx-community/whisper-{WHISPER}")


def mlx_available():
    """Apple silicon with the mlx-whisper package installed."""
    import importlib
    import platform

    if sys.platform != "darwin" or platform.machine() != "arm64":
        return False
    try:
        importlib.import_module("mlx_whisper")
        return True
    except Exception:
        return False


def engine_name():
    """Which engine a run uses (without loading it): a checkpoint written by one engine is not continued by another.
    MT_ENGINE=auto (the default) takes the Apple GPU when it can, else the CPU; ct2 or mlx force one."""
    choice = os.environ.get("MT_ENGINE", "auto")
    if choice == "auto":
        return "mlx" if mlx_available() else "ct2"
    if choice == "mlx" and not mlx_available():
        sys.exit("MT_ENGINE=mlx needs Apple silicon and the mlx-whisper package (pip install -r requirements-mlx.txt).")
    if choice not in ("ct2", "mlx"):
        sys.exit(f"MT_ENGINE={choice!r} is not available; use auto, ct2 or mlx.")
    return choice


class MLXEngine:
    """mlx-whisper on the Apple GPU. The language probabilities come from one encoder pass over the chunk's mel
    spectrogram; mlx_whisper.transcribe() decodes it (with its own encoder pass, cheap on the GPU)."""
    name = "mlx"

    def __init__(self, repo):
        import mlx.core as mx
        import mlx_whisper
        from mlx_whisper import audio as mlx_audio
        from mlx_whisper.transcribe import ModelHolder

        self.repo, self.mx, self.lib, self.audio = repo, mx, mlx_whisper, mlx_audio
        self.model = ModelHolder.get_model(repo, mx.float16)

    def analyse(self, chunk, detect=True):
        probs = None
        if detect:
            mel = self.audio.log_mel_spectrogram(chunk, n_mels=self.model.dims.n_mels)
            mel = self.audio.pad_or_trim(mel, self.audio.N_FRAMES, axis=-2).astype(self.mx.float16)
            _, table = self.model.detect_language(mel)
            probs = sorted(table.items(), key=lambda x: -x[1])
        return SimpleNamespace(chunk=chunk, probs=probs)

    def decode(self, state, language):
        result = self.lib.transcribe(state.chunk, path_or_hf_repo=self.repo, language=language,
                                     condition_on_previous_text=False, verbose=None)
        return [{"start": float(s["start"]), "end": float(s["end"]), "text": s["text"],
                 "logprob": float(s.get("avg_logprob", 0.0) or 0.0),
                 **_decode_signals(s.get("temperature"), s.get("compression_ratio"))} for s in result.get("segments", [])]


@functools.lru_cache(maxsize=None)
def get_engine():
    engine = MLXEngine(mlx_repo()) if engine_name() == "mlx" else CT2Engine(get_model())
    if EVENTS:
        ev("CHECK", "engine", engine.name)
    return engine


def release_engine():
    """Frees the speech model (about 1.6 GB) before another large model is loaded."""
    import gc
    get_engine.cache_clear()
    get_model.cache_clear()
    holder = getattr(sys.modules.get("mlx_whisper.transcribe"), "ModelHolder", None)
    if holder is not None:                     # mlx-whisper keeps its last model in a class attribute: let it go too
        holder.model = None
        holder.model_path = None
    gc.collect()
    _mlx_clear_cache()


def model_identity(engine):
    """The model a checkpoint was made with: the MLX repository for the GPU engine, else the Whisper model name."""
    return mlx_repo() if engine == "mlx" else WHISPER


# The language codes Whisper knows (faster_whisper.tokenizer._LANGUAGE_CODES; a test compares them).
WHISPER_LANGS = frozenset(
    "af am ar as az ba be bg bn bo br bs ca cs cy da de el en es et eu fa fi fo fr gl gu ha haw he hi hr ht hu hy id is "
    "it ja jw ka kk km kn ko la lb ln lo lt lv mg mi mk ml mn mr ms mt my ne nl nn no oc pa pl ps pt ro ru sa sd si sk "
    "sl sn so sq sr su sv sw ta te tg th tk tl tr tt uk ur uz vi yi yo zh yue".split())


# Whisper's own English names for its languages (openai/whisper's LANGUAGES table), with its aliases, so every language
# Whisper supports can be chosen by name, not only the ones that can also be translated.
WHISPER_NAMES = {
    "en": "english", "zh": "chinese|mandarin", "de": "german", "es": "spanish|castilian", "ru": "russian", "ko": "korean",
    "fr": "french", "ja": "japanese", "pt": "portuguese", "tr": "turkish", "pl": "polish", "ca": "catalan|valencian",
    "nl": "dutch|flemish", "ar": "arabic", "sv": "swedish", "it": "italian", "id": "indonesian", "hi": "hindi",
    "fi": "finnish", "vi": "vietnamese", "he": "hebrew", "uk": "ukrainian", "el": "greek", "ms": "malay", "cs": "czech",
    "ro": "romanian|moldavian|moldovan", "da": "danish", "hu": "hungarian", "ta": "tamil", "no": "norwegian",
    "th": "thai", "ur": "urdu", "hr": "croatian", "bg": "bulgarian", "lt": "lithuanian", "la": "latin", "mi": "maori",
    "ml": "malayalam", "cy": "welsh", "sk": "slovak", "te": "telugu", "fa": "persian", "lv": "latvian", "bn": "bengali",
    "sr": "serbian", "az": "azerbaijani", "sl": "slovenian", "kn": "kannada", "et": "estonian", "mk": "macedonian",
    "br": "breton", "eu": "basque", "is": "icelandic", "hy": "armenian", "ne": "nepali", "mn": "mongolian",
    "bs": "bosnian", "kk": "kazakh", "sq": "albanian", "sw": "swahili", "gl": "galician", "mr": "marathi",
    "pa": "punjabi|panjabi", "si": "sinhala|sinhalese", "km": "khmer", "sn": "shona", "yo": "yoruba", "so": "somali",
    "af": "afrikaans", "oc": "occitan", "ka": "georgian", "be": "belarusian", "tg": "tajik", "sd": "sindhi",
    "gu": "gujarati", "am": "amharic", "yi": "yiddish", "lo": "lao", "uz": "uzbek", "fo": "faroese",
    "ht": "haitian creole|haitian", "ps": "pashto|pushto", "tk": "turkmen", "nn": "nynorsk", "mt": "maltese",
    "sa": "sanskrit", "lb": "luxembourgish|letzeburgesch", "my": "myanmar|burmese", "bo": "tibetan", "tl": "tagalog",
    "mg": "malagasy", "as": "assamese", "tt": "tatar", "haw": "hawaiian", "ln": "lingala", "ha": "hausa", "ba": "bashkir",
    "jw": "javanese", "su": "sundanese", "yue": "cantonese",
}
_WHISPER_BY_NAME = {re.sub("[^a-z]", "", alias): code for code, names in WHISPER_NAMES.items() for alias in names.split("|")}


def whisper_code(name):
    """'ru', 'Russian', 'Latin', 'Brazilian Portuguese' (or an NLLB code like 'rus_Cyrl') -> the code Whisper uses; None if unknown."""
    key = (name or "").strip().lower()
    if key in WHISPER_LANGS:
        return key
    if re.sub("[^a-z]", "", key) in _WHISPER_BY_NAME:
        return _WHISPER_BY_NAME[re.sub("[^a-z]", "", key)]
    code = nllb_code(name)
    if code == "zho_Hant":
        return "zh"                                  # Whisper has one Chinese
    for alias in (NLLB_LANGS.get(code) or "").split("|"):
        if alias in WHISPER_LANGS:
            return alias
    return None


def parse_languages(spec):
    """'ru, English;de' -> ['ru', 'en', 'de'] (Whisper codes, no repeats). Empty -> []. Raises ValueError on unknown names."""
    names = [n.strip() for n in re.split(r"[,;\n]", spec or "") if n.strip()]
    codes, unknown = [], []
    for name in names:
        code = whisper_code(name)
        if not code:
            unknown.append(name)
        elif code not in codes:
            codes.append(code)
    if unknown:
        raise ValueError("Whisper does not know " + ", ".join(map(repr, unknown)) + ". Use a name or code such as "
                         "English, ru, Brazilian Portuguese (up to the ~100 languages Whisper supports).")
    return codes


def best_allowed(probs, allowed):
    """The most probable of the allowed languages: probs is Whisper's [(code, probability), ...] for all languages.
    The probability returned is the language's own (not renormalised), so a chunk spoken in a language that is not
    in the list gets a low value and the line is tagged as a guess."""
    table = dict(probs or [])
    best = max(allowed, key=lambda code: table.get(code, 0.0))
    return best, round(table.get(best, 0.0), 2)


def choose_language(probs, allowed):
    """(language, confidence, guess) for a chunk from Whisper's probabilities (best first) and the chosen languages.
    With several chosen languages a language outside the list still wins when Whisper is sure of it (UNLISTED_CONF):
    the words are kept in their own language and the line is tagged as a guess, instead of being decoded, that is
    translated by Whisper, in a listed language. When Whisper is unsure, the likeliest listed language is used."""
    if not probs:
        return (allowed[0] if allowed else "en"), 0.0, True
    top, p = probs[0]
    if len(allowed) > 1 and top not in allowed:
        if p >= UNLISTED_CONF and only_listed():   # sure of an unlisted language, which may not win: the best listed one,
            lang, conf = best_allowed(probs, allowed)        # tagged as a guess
            return lang, conf, True
        if p >= UNLISTED_CONF:
            return top, round(p, 2), True
        lang, conf = best_allowed(probs, allowed)
        return lang, conf, False
    return top, round(p, 2), False


def runner_up(probs, allowed, lang):
    """The likeliest of the chosen languages other than `lang`, or None."""
    table = dict(probs or [])
    others = [c for c in allowed if c != lang]
    return max(others, key=lambda c: table.get(c, 0.0)) if others else None


def mean_logprob(segs):
    return sum(s["logprob"] for s in segs) / len(segs) if segs else float("-inf")


def hms(seconds):
    t = int(seconds)
    return f"{t // 3600:02}:{t % 3600 // 60:02}:{t % 60:02}"


class Checkpoint:
    """What a transcription has done so far, in its data folder: partial<tag>.json (what the work is: the source and the
    settings, and the chunk list) and partial<tag>.jsonl (one record per finished chunk). A rerun with the same fingerprint
    goes on from the last finished chunk; anything else starts over. Removed once transcript.json is written."""
    def __init__(self, folder, tag=""):
        self.meta = Path(folder) / f"partial{tag}.json"
        self.log = Path(folder) / f"partial{tag}.jsonl"
        self.handle = None
        self.was_live = False                          # resume() found a live checkpoint (reused or not)

    @staticmethod
    def _same(a, b, live):
        if live:                                       # a live checkpoint was written while the file still grew
            a, b = dict(a, size=None, mtime=None), dict(b, size=None, mtime=None)
        return a == b

    def resume(self, fingerprint):
        """-> (chunks, {chunk index: lines}, covered) of an earlier run with the same fingerprint, else (None, {}, 0).
        `covered` is how many samples a live run had cut into chunks; the rest of the audio is still to be cut."""
        try:
            meta = json.loads(self.meta.read_text(encoding="utf-8"))
            self.was_live = bool(meta.get("live"))
            if not self._same(meta.get("fingerprint"), fingerprint, meta.get("live")):
                earlier = meta.get("fingerprint") or {}
                changed = sorted(k for k in set(earlier) | set(fingerprint or {}) if earlier.get(k) != (fingerprint or {}).get(k)
                                 and not (meta.get("live") and k in ("size", "mtime")))
                note("Starting over: the earlier run in this folder used another " + (", ".join(changed) or "setting")
                     + ", so its chunks cannot be reused")
                return None, {}, 0
            done = {}
            if self.log.exists():
                for raw in self.log.read_text(encoding="utf-8").splitlines():
                    try:
                        rec = json.loads(raw)
                        if Checkpoint.is_failure(rec["lines"]):
                            done.pop(rec["i"], None)   # a chunk the model choked on is tried again, not counted as done
                        else:                          # business use: without what NLLB-200 translated in an earlier run
                            done[rec["i"]] = without_nllb_translations(rec["lines"])
                    except Exception:
                        pass                           # a record cut short by the crash
            chunks = [tuple(c) for c in meta["chunks"]]
            return chunks, done, (meta.get("covered", 0) if meta.get("live") else -1)
        except Exception:
            return None, {}, 0

    @staticmethod
    def is_failure(lines):
        """The lines a chunk got when the model raised: one note starting with 'chunk failed'."""
        return len(lines) == 1 and str(lines[0].get("note", "")).startswith("chunk failed")

    def start(self, fingerprint, chunks, live=False, covered=0, keep_log=False):
        self.meta.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.meta.with_suffix(".json.tmp")
        tmp.write_text(json.dumps({"fingerprint": fingerprint, "chunks": [list(c) for c in chunks], "live": live,
                                   "covered": covered}), encoding="utf-8")
        replace_file(tmp, self.meta)
        if not live and not keep_log and self.log.exists():
            self.log.unlink()

    def record(self, i, lines):
        if self.handle is None:
            self.handle = open(self.log, "a", encoding="utf-8")
        self.handle.write(json.dumps({"i": i, "lines": lines}, ensure_ascii=False) + "\n")
        self.handle.flush()

    def finish(self):
        if self.handle:
            self.handle.close()
            self.handle = None
        for p in (self.meta, self.log):
            if p.exists():
                p.unlink()

    def finish_log_only(self):
        """Closes the log but keeps the checkpoint: the final pass continues from it."""
        if self.handle:
            self.handle.close()
            self.handle = None


def fingerprint(src, allowed, granularity, speaker, engine, track=None):
    try:
        st = Path(src).stat()
        size, mtime = st.st_size, int(st.st_mtime)
    except OSError:
        size = mtime = None
    return {"source": str(src), "size": size, "mtime": mtime, "model": model_identity(engine), "engine": engine,
            "languages": list(allowed), "granularity": granularity, "speaker": speaker, "track": track, "format": 1,
            **({"only_listed": True} if only_listed() and len(allowed) > 1 else {})}


def _speed_file():
    return DATA / ".speed.json"


def load_speed(key):
    """Seconds per chunk this computer needed last time with this engine and model, or None."""
    try:
        return float(json.loads(_speed_file().read_text(encoding="utf-8"))[key])
    except Exception:
        return None


def save_speed(key, seconds):
    try:
        data = json.loads(_speed_file().read_text(encoding="utf-8")) if _speed_file().exists() else {}
    except Exception:
        data = {}
    data[key] = round(seconds, 3)
    try:
        _speed_file().parent.mkdir(parents=True, exist_ok=True)
        _speed_file().write_text(json.dumps(data), encoding="utf-8")
    except OSError:
        pass


# ---------- who spoke: speaker separation (diarization) ----------
# Measured (PR0, the 10-min six-voice three-language dialogue, 4-core Xeon, sherpa-onnx 2.0.1): segmentation pyannote-3.0 +
# 3D-Speaker ERes2Net embeddings. Number of speakers found by clustering (threshold 0.9): 6 of 6, DER 9.4 %, 96 % of the sentences
# labelled right, 78 of 83 speaker changes caught; thresholds 0.5/0.6/0.7/0.8 found 23/17/9/7 speakers (DER 37/23/11/10 %); with
# the count given instead: DER 25 %, 81 % right (the clustering then cannot use the threshold). 0.42x realtime on one thread,
# about 500 MB. The English CAM++ embeddings told the voices apart far worse (DER 62 %). Overlapping speech (3 s, two voices) is
# reported as two speakers, with 0.02 s of false overlap elsewhere. Synthetic voices are a hard case: real voices differ more.
SHERPA_RELEASES = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
SEGMENTATION_MODEL = ("sherpa-onnx-pyannote-segmentation-3-0", f"{SHERPA_RELEASES}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2")
EMBEDDING_MODEL = ("3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx",
                   f"{SHERPA_RELEASES}/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx")
PYANNOTE_PIPELINE = "pyannote/speaker-diarization-community-1"
DIARIZERS = ("sherpa", "pyannote")
CLUSTER_THRESHOLD = 0.9   # how different two voices must be to count as two speakers when their number is not given (measured: 0.9 best)
TURN_JOIN_S = 0.5         # same speaker again within this: one turn
TURN_MIN_S = 1.0          # a shorter turn does not cut a chunk (it joins its neighbour)
OVERLAP_MIN_S = 0.5       # two speakers at once for at least this long: a note in the transcript


def _download(url, dest):
    """Fetches url into dest (a temporary file beside it first, so a cut-off download never looks complete)."""
    import urllib.request
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    with urllib.request.urlopen(url, timeout=60) as r, open(part, "wb") as f:
        shutil_copy(r, f)
    replace_file(part, dest)


def shutil_copy(src, dst):
    import shutil
    shutil.copyfileobj(src, dst, 1 << 20)


def ensure_diarization_models():
    """The two sherpa-onnx models in MODELS_DIR, fetched once (about 47 MB): the segmentation model (pyannote 3.0, MIT) and
    the speaker-embedding model (3D-Speaker ERes2Net, Apache-2.0). Returns their paths."""
    import tarfile
    seg = MODELS_DIR / SEGMENTATION_MODEL[0] / "model.onnx"
    emb = MODELS_DIR / EMBEDDING_MODEL[0]
    if not (seg.exists() and emb.exists()):
        text = "Fetching the speaker-separation models (once, about 47 MB)"
        ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
    if not seg.exists():
        archive = MODELS_DIR / (SEGMENTATION_MODEL[0] + ".tar.bz2")
        _download(SEGMENTATION_MODEL[1], archive)
        member = f"{SEGMENTATION_MODEL[0]}/model.onnx"
        with tarfile.open(archive, "r:bz2") as tar:
            info = tar.getmember(member)                       # only this one file, never arbitrary paths from the archive
            if not info.isfile() or ".." in info.name:
                raise RuntimeError(f"unexpected archive content: {info.name}")
            seg.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(info) as src, open(seg.with_suffix(".part"), "wb") as dst:
                shutil_copy(src, dst)
            replace_file(seg.with_suffix(".part"), seg)
        archive.unlink()
    if not emb.exists():
        _download(EMBEDDING_MODEL[1], emb)
    return seg, emb


def diarize(audio, speakers="auto", backend="sherpa"):
    """Who spoke when: [(start, end, k)] in seconds, speakers numbered 0.. in order of first appearance, sorted by start.
    speakers: "auto" (found by clustering) or how many there are. backend: sherpa (built in) or pyannote (optional, slower
    on a CPU, better; needs its packages and a Hugging Face token once)."""
    import numpy as np
    n = -1 if speakers in (None, "auto", "") else int(speakers)
    samples = np.asarray(audio, dtype="float32")
    if backend == "pyannote":
        raw = _diarize_pyannote(samples, n)
    elif backend == "sherpa":
        raw = _diarize_sherpa(samples, n)
    else:
        raise ValueError(f"unknown diarizer {backend!r}; use " + " or ".join(DIARIZERS))
    order = {}
    out = []
    for start, end, k in sorted(raw):
        out.append((round(float(start), 3), round(float(end), 3), order.setdefault(k, len(order))))
    return out


def _diarize_sherpa(samples, n):
    try:
        import sherpa_onnx
    except ImportError:
        raise RuntimeError("speaker separation needs the sherpa-onnx package: pip install -r requirements.txt")
    seg, emb = ensure_diarization_models()
    threads = cpu_threads()
    cfg = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(seg)), num_threads=threads),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(emb), num_threads=threads),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=n, threshold=CLUSTER_THRESHOLD),
        min_duration_on=0.3, min_duration_off=0.5)
    if not cfg.validate():
        raise RuntimeError("the speaker-separation models could not be loaded")
    sd = sherpa_onnx.OfflineSpeakerDiarization(cfg)

    def progress(done, total):
        if EVENTS:
            ev("PROG", int(done), int(total))
        return 0
    result = sd.process(samples, callback=progress).sort_by_start_time()
    return [(r.start, r.end, int(r.speaker)) for r in result]


def _diarize_pyannote(samples, n):
    try:
        from pyannote.audio import Pipeline
        import torch
    except ImportError:
        raise RuntimeError("the pyannote backend needs its packages: pip install -r requirements-pyannote.txt "
                           "(and a Hugging Face token in HF_TOKEN for the one-time model download)")
    token = os.environ.get("HF_TOKEN") or None
    pipeline = Pipeline.from_pretrained(PYANNOTE_PIPELINE, token=token)
    if pipeline is None:
        raise RuntimeError(f"{PYANNOTE_PIPELINE} could not be loaded: accept its conditions on huggingface.co and set HF_TOKEN")
    output = pipeline({"waveform": torch.from_numpy(samples)[None], "sample_rate": RATE}, **({"num_speakers": n} if n > 0 else {}))
    annotation = getattr(output, "speaker_diarization", output)           # pyannote 4 wraps the annotation
    labels = {}
    return [(turn.start, turn.end, labels.setdefault(label, len(labels)))
            for turn, _, label in annotation.itertracks(yield_label=True)]


def turn_cuts(segments):
    """The moments the speaker changes, in seconds: a chunk must not span one. Gaps under TURN_JOIN_S between the same speaker
    do not count; a turn shorter than TURN_MIN_S makes no cut (it joins its neighbour)."""
    turns = []
    for start, end, k in segments:
        if turns and turns[-1][2] == k and start - turns[-1][1] <= TURN_JOIN_S:
            turns[-1][1] = max(turns[-1][1], end)
        else:
            turns.append([start, end, k])
    cuts = []
    for prev, cur in zip(turns, turns[1:]):
        if cur[1] - cur[0] >= TURN_MIN_S and prev[1] - prev[0] >= TURN_MIN_S:
            cuts.append(round((prev[1] + cur[0]) / 2, 3))
    return cuts


def split_at(chunks, cuts, rate=RATE, margin_s=0.5):
    """Chunks (sample pairs) split at the cuts (seconds) that fall at least margin_s inside them."""
    out = []
    for a, b in chunks:
        pieces, start = [], a
        for c in cuts:
            at = int(c * rate)
            if start + margin_s * rate < at < b - margin_s * rate:
                pieces.append((start, at))
                start = at
        pieces.append((start, b))
        out.extend(pieces)
    return out


def speaker_label(k, prefix="Speaker"):
    return f"{prefix} {k + 1}"


def label_speakers(lines, segments, prefix="Speaker"):
    """Gives every spoken line the speaker whose segments overlap it most (by [t, end]; a line without end counts 2 s).
    A line no segment touches keeps no label."""
    out = []
    for line in lines:
        if "text" not in line or line.get("t") is None:
            out.append(line)
            continue
        t0, t1 = line["t"], line.get("end") or line["t"] + 2.0
        totals = {}                                    # speaker -> seconds of the line that are theirs, over all their turns
        for start, end, k in segments:
            if start >= t1:
                break
            overlap = min(end, t1) - max(start, t0)
            if overlap > 0:
                totals[k] = totals.get(k, 0.0) + overlap
        new = dict(line)
        if totals:
            best = max(totals, key=lambda k: (totals[k], -k))   # the most time; the earlier speaker on a tie
            new["speaker"] = speaker_label(best, prefix)
        out.append(new)
    return out


def overlap_notes(segments, prefix="Speaker"):
    """A note for every stretch of OVERLAP_MIN_S or more in which two speakers talk at once."""
    notes = []
    for i, (s1, e1, k1) in enumerate(segments):
        for s2, e2, k2 in segments[i + 1:]:
            if s2 >= e1:
                break
            if k2 == k1:
                continue
            start, end = max(s1, s2), min(e1, e2)
            if end - start >= OVERLAP_MIN_S:
                a, b = speaker_label(min(k1, k2), prefix), speaker_label(max(k1, k2), prefix)
                notes.append({"t": round(start, 1), "note": f"overlap {hms(start)}\u2013{hms(end)} {a} / {b}"})
    return notes


def with_notes(lines, notes):
    """Spoken lines and notes together, in time order (a note sorts before a line at the same second)."""
    return sorted(lines + notes, key=lambda l: (l.get("t") if l.get("t") is not None else -1, "text" in l))


def transcribe_lines(src, language=None, track=None, granularity="auto", speaker=None, position=None, checkpoint=None,
                     speakers=None, diarizer="sherpa", label="Speaker", context="media", mic=False):
    """The lines of one audio file (speaker, when given, is put on every line). granularity: auto or a key of GRANULARITY, how finely speech is cut into chunks. language: None = Whisper detects each chunk among all its languages; one language = forced for the whole file;
    several (a list or 'ru,en,de') = detected per chunk, but only among these (a language Whisper is sure of still wins, tagged as a guess).
    position: (track, tracks) of a call, for the progress. A chunk in which nothing was recognised becomes a note line, so the
    transcript shows where speech was lost; a note at the end says how much. context: "recording" (a recording or a
    call) or "media" (an imported file), for screen_made_up; mic: the file is a microphone track (a recording's
    audio.wav, a call's microphone; see made_up)."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    allowed = parse_languages(language) if isinstance(language, str) or language is None else list(language)
    forced = allowed[0] if len(allowed) == 1 else None

    pause_for_recording()                              # a job started while another process records waits before it loads
    hand_over_idle_llm()                               # before the audio and the speech model are loaded (a batch's next file)
    audio = load_audio(src, track)
    total = len(audio) / RATE
    resolved = resolve_granularity(granularity, allowed)
    min_s, pause_ms = GRANULARITY[resolved]
    engine = get_engine()
    cp = Checkpoint(checkpoint, f".{position[0]}" if position else "") if checkpoint else None
    fp = fingerprint(src, allowed, resolved, speaker, engine_name(), track)    # the same source as a live track's
    chunks, done, covered = cp.resume(fp) if cp else (None, {}, 0)
    # A live run whose chunks cannot be reused (its languages or granularity were changed): the window still shows its
    # lines, which this run decodes again; it starts empty (a call's tracks are sent again after the merge).
    restart_window = bool(cp and cp.was_live and chunks is None and EVENTS and position is None)
    segments = None
    if speakers is not None:
        pause_for_recording()                          # the separation takes minutes and cannot pause once it runs
        if EVENTS:
            ev("STAGE", "Separating speakers" + (f" (track {position[0]} of {position[1]})" if position else ""))
        segments = diarize(audio, speakers, diarizer)
        hand_over_idle_llm()                           # the speaker separation of a long file takes minutes
        found = len({k for _, _, k in segments})
        note(f"{found} speaker{'s' if found != 1 else ''} found" + (f" on track {position[0]}" if position else ""))
    if chunks is None:
        chunks = cut_chunks(audio, 0, pause_ms, min_s)
        if segments:                                   # a chunk never spans a speaker change
            chunks = split_at(chunks, turn_cuts(segments))
        if cp:
            cp.start(fp, chunks)
    else:
        if covered >= 0:                               # a live run: its chunks stay, the tail is still to be cut
            tail = cut_chunks(audio, covered, pause_ms, min_s)
            rewritten = False
            if segments:                               # the live run knew no speakers: its chunks may span a change of speaker
                cuts = turn_cuts(segments)
                split, tail = split_at(chunks, cuts), split_at(tail, cuts)
                if split != chunks:
                    kept = {split.index(chunks[i - 1]) + 1: lines for i, lines in done.items()
                            if 0 < i <= len(chunks) and chunks[i - 1] in split}
                    redo = len(done) - len(kept)
                    chunks, done = split, kept
                    if redo:
                        note(f"{redo} chunk{'s' if redo != 1 else ''} transcribed live span a change of speaker and are decoded again")
                    if cp:                             # the log is written anew: its records are numbered by the new list
                        cp.start(fp, chunks + tail)
                        for i, lines_done in sorted(done.items()):
                            cp.record(i, lines_done)
                        rewritten = True
            chunks = chunks + tail
            if cp and not rewritten:
                cp.start(fp, chunks, keep_log=True)    # the full list, as a normal checkpoint; the finished chunks stay
        if done:
            note(f"Going on from an earlier run: {len(done)} of {len(chunks)} chunks were already done")
    lines, started, unrecognised, speech, failed, decoded, made = [], time.monotonic(), 0.0, 0.0, 0, 0, 0
    hidden = []                                        # the made-up lines left out so far: they count toward a repeated outro
    speed_key = f"{engine.name}:{model_identity(engine.name)}"
    chunk_times, last_tick = [], time.monotonic()
    if restart_window:
        ev("CLEAR")
    if EVENTS and len(chunks) > len(done):
        remembered = load_speed(speed_key)         # how long a chunk took last time: an estimate before the first one is done
        if remembered is not None:
            ev("ETA", round(remembered * (len(chunks) - len(done))))
    sampler = SysSampler()
    for i, (a, b) in enumerate(chunks, 1):
        speech += (b - a) / RATE
        took, signals = 0.0, {}
        if i in done:
            new = done[i]
        else:
            if pause_for_recording(sampler):           # another process records: this job waits until it has ended
                last_tick = time.monotonic()           # the wait is not a chunk's time (the ETA, the remembered speed)
                if EVENTS:
                    ev("PROG", i - 1, len(chunks))     # the bar again (a STAGE clears it)
            t0 = time.monotonic()
            try:
                new = decode_chunk(engine, audio[a:b], a, allowed, forced, speaker, adaptive=resolved == "adaptive",
                                   context=context, stats=signals, mic=mic)
            except Exception as e:                     # one bad chunk must not cost the hours already done
                failed += 1
                print(f"warning: chunk {i} at {hms(a / RATE)} failed: {type(e).__name__}: {e}", file=sys.stderr)
                new = [{"t": round(a / RATE, 1), "note": f"chunk failed ({type(e).__name__}: {e})"}]
            took = time.monotonic() - t0
            if cp:
                cp.record(i, new)
            decoded += 1
            hand_over_idle_llm()                       # a batch's next file: a model kept from the last one is not held idle
            chunk_times.append(time.monotonic() - last_tick)
        last_tick = time.monotonic()
        screened = screen_made_up(new, context=context, mic=mic)   # also a checkpoint's lines from before the screening
        new = without_made_up(screened)
        hidden.extend(l for l in screened if l.get("made_up"))
        made += len(screened) - len(new)
        chunk_stat = None
        if EVENTS and i not in done:
            spoken = [l for l in new if "text" in l]
            chunk_stat = dict(src="final", track=position[0] - 1 if position else 0, i=i, a=a / RATE, b=b / RATE,
                              dec_ms=int(took * 1000), rtf=(b - a) / RATE / took if took > 0 else None, lines=len(spoken),
                              made_up=len(screened) - len(new), pending=len(chunks) - i, lang=_main_language(spoken), **signals)
        for line in new:                               # the chunk, or the pieces of a re-cut chunk, that gave nothing
            lost = re.match(r"speech not recognised for (\d+) s", str(line.get("note", "")))
            if lost:
                unrecognised += int(lost.group(1))
        lines.extend(new)
        times = [l["t"] for l in new if "text" in l]
        remarked = mark_doubt(lines, total, since=min(times)) if times else []   # earlier lines a copy joined too
        if EVENTS:
            ev("PROG", i, len(chunks))
            ev("POS", round(b / RATE, 1), round(total, 1))
            for line in new:
                ev("LINE", json.dumps(line, ensure_ascii=False))
            here = {id(l) for l in new}
            for line in remarked:
                if id(line) not in here:
                    ev("LINE", json.dumps(line, ensure_ascii=False))
            if decoded >= ETA_AFTER and i < len(chunks):
                ev("ETA", round(sorted(chunk_times)[len(chunk_times) // 2] * (len(chunks) - i)))   # the median: start-up is in chunk 1
            if chunk_stat:                             # telemetry after the chunk's own events
                stat("chunk", **chunk_stat)
            if sampler.due():
                sampler.send(**{"yield": False})       # true only while paused (pause_for_recording)
        else:
            print(f"\r{i}/{len(chunks)} chunks", end="", file=sys.stderr)
    if not EVENTS:
        print(file=sys.stderr)
    if len(chunk_times) >= ETA_AFTER:
        save_speed(speed_key, sorted(chunk_times)[len(chunk_times) // 2])
    if failed and failed == len(chunks):
        raise RuntimeError(f"every chunk failed; the last error is in the log")
    redone, kept, gone = 0, 0, []
    if not forced:                                     # a line in a language heard nowhere else on the track
        lines, redone, kept, gone = redo_islands(engine, audio, lines, context, mic)
        hidden.extend(gone)
        made += len(gone)
        if redone or kept:
            text = island_note(redone, kept, position)
            lines.append({"t": round(total, 1), "note": text})
            note(text)
    lines, again = drop_repeated_outros(lines, left_out=hidden)
    made += again
    remarked = mark_doubt(lines, total)                # the islands decoded again, the outros left out
    if made:
        text = made_up_note(made, position)
        lines.append({"t": round(total, 1), "note": text})
        note(text)
    doubtful = sum(1 for l in lines if l.get("doubtful"))
    if doubtful and position is None:                  # a call counts both sides once merged (transcribe_call)
        text = doubt_note(doubtful)
        lines.append({"t": round(total, 1), "note": text})
        note(text)
    if unrecognised:
        text = (f"decoded {round(100 * (speech - unrecognised) / speech)} % of the speech found"
                f" ({round(unrecognised)} s not recognised" + (f" on track {position[0]}" if position else "") + ")")
        lines.append({"t": round(total, 1), "note": text})
        note(text)
    if segments is not None:
        lines = with_notes(label_speakers(lines, segments, label), overlap_notes(segments, label))
    # The window gets every line again when the labels came at the end, when outros it was already shown were left out,
    # or when lines it was shown were decoded again (a call's track does not: the call sends its merged lines again once
    # both tracks are done).
    if EVENTS and (segments is not None or ((again or redone or kept or gone) and position is None)):
        ev("CLEAR")
        for line in lines:
            ev("LINE", json.dumps(line, ensure_ascii=False))
    elif EVENTS and position is None:                  # a line marked doubtful (or no longer) only now: sent again
        for line in remarked:
            ev("LINE", json.dumps(line, ensure_ascii=False))
    if not any("text" in l for l in lines):
        text = no_speech_text(src, position)
        lines.append({"t": round(total, 1), "note": text})
        note(text)
    return lines


def no_speech_text(src, position=None):
    """The note for a file, or a call track (position = (track, tracks)), in which nothing was spoken."""
    if position and position[0] == 2:
        return "No speech was found in the computer's sound: the other side is missing from the transcript (was anything playing?)"
    if position:
        return "No speech was found in your microphone: your side is missing from the transcript"
    return f"No speech was found in {Path(src).name}"


VAD_WINDOW_S = 600    # the VAD looks at the audio in windows of this length (its copies of a 4 h file would take 2 GB)


def speech_spans(audio, start, pause_ms, window_s=VAD_WINDOW_S):
    """Speech spans of audio[start:] as {start, end} in samples of the whole audio. The VAD runs on windows of
    window_s; a span that reaches a window's end is left to the next window, which starts where the last whole span
    ended, so no stretch of speech is cut in two."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    options = VadOptions(max_speech_duration_s=CHUNK_S, min_silence_duration_ms=pause_ms, min_speech_duration_ms=250)
    spans, pos, size = [], start, window_s * RATE
    while pos < len(audio):
        end = min(len(audio), pos + size)
        found = get_speech_timestamps(audio[pos:end], options)
        last = end >= len(audio)
        if not last:
            margin = int(RATE * pause_ms / 1000)
            whole = [sp for sp in found if sp["end"] + margin < end - pos]
            partial = [sp for sp in found if sp["end"] + margin >= end - pos]     # reaches the window's end: next window's
            if partial and partial[0]["start"] > 0:
                found, next_pos = whole, pos + partial[0]["start"]
            elif partial:                                   # speech from the window's start to its end: keep it as it is
                next_pos = end
            else:
                next_pos = pos + whole[-1]["end"] if whole else end
            if next_pos <= pos:
                next_pos = end
        else:
            next_pos = end
        spans.extend({"start": sp["start"] + pos, "end": sp["end"] + pos} for sp in found)
        pos = next_pos
    return spans


def cut_chunks(audio, start, pause_ms, min_s):
    """The chunks of audio[start:] (sample offsets in the whole audio): speech spans found by the VAD, grouped."""
    if start >= len(audio):
        return []
    return [tuple(c) for c in group_spans(speech_spans(audio, start, pause_ms), min_s=min_s)]


# ---------- live: transcribing while the recording goes on ----------
class LiveTrack:
    """One growing track: new samples are fed in, and once a stretch of speech is closed (a pause follows it, and the
    chunk is long enough) it is handed out as a chunk. The chunks and lines go to a live checkpoint, which the final
    pass continues from, so at the end only the tail is still to be decoded."""
    def __init__(self, name, folder, tag, src, allowed, granularity, speaker, engine_name, position=None, mic=False):
        import numpy as np

        self.name, self.speaker, self.position = name, speaker, position
        self.mic = mic                                 # the microphone, not the computer's sound (made_up)
        self.allowed = allowed
        self.forced = allowed[0] if len(allowed) == 1 else None
        self.granularity = resolve_granularity(granularity, allowed)
        self.min_s, self.pause_ms = GRANULARITY[self.granularity]
        # Only the audio from `base` on is kept (what the pending chunks and the next cut need): chunk offsets are absolute
        # in the whole track, so a recording of any length holds about a minute of samples here, not all of them.
        import threading

        self.audio = np.zeros(0, dtype="float32")
        self.base = 0                                  # the track position of audio[0]
        self.blocks = []                               # fed, not yet joined onto audio (one join per cut, not per block)
        self.handoff = threading.Lock()                # feed() runs on the recording's thread, _settle() on the worker's
        self.fed = 0                                   # samples fed in all
        self.covered = 0                               # samples cut into chunks so far
        self.chunks = []                               # (a, b) handed out
        self.pending = []                              # chunks waiting for the worker
        self.shown = []                                # the lines shown in the window so far (LiveWorker.resend)
        self.outro_count = collections.Counter()       # outros decoded so far, and the shown copies (mark_repeated_outros)
        self.shown_outros = collections.defaultdict(list)
        self.outro_chunks = {}                         # chunk index -> (its lines, how many were marked) while a shown outro is in it
        self.withdrawn = False                         # a shown line was marked made up since the window was last sent
        self.cp = Checkpoint(folder, tag)
        # The final pass fingerprints without a speaker (a call's labels come from the merge), so the live one does too.
        self.fp = dict(fingerprint(src, allowed, resolve_granularity(granularity, allowed), None, engine_name), size=None, mtime=None)
        self.cp.start(self.fp, [], live=True, covered=0)

    def feed(self, block):
        import numpy as np

        samples = np.asarray(block).reshape(-1).astype("float32") / 32768.0
        with self.handoff:
            self.blocks.append(samples)
            self.fed += len(samples)

    def _settle(self):
        """Joins the fed blocks onto the kept audio and drops what no chunk needs any more (in steps of 30 s, so the
        copy is not made at every call). The blocks are taken under the lock, so a block fed during the copy is not lost."""
        import numpy as np

        with self.handoff:
            blocks, self.blocks = self.blocks, []
        if blocks:
            self.audio = np.concatenate([self.audio] + blocks)
        needed = min([self.covered] + [a for a, _ in self.pending])
        if needed - self.base >= RATE * 30:
            self.audio = self.audio[needed - self.base:].copy()
            self.base = needed

    def cut(self, final=False):
        """Closes the chunks that can be closed: speech that ends a pause before the end of what was fed (or everything,
        when final). Returns the number of new chunks."""
        self._settle()
        end = self.base + len(self.audio)              # the track position just past the audio kept
        if end - self.covered < RATE * (0.5 if final else 2):
            return 0
        new = [(a + self.base, b + self.base) for a, b in cut_chunks(self.audio, self.covered - self.base, self.pause_ms, self.min_s)]
        if not new:
            if not final and end - self.covered > RATE * 60:   # a minute without speech: nothing to come back to
                self.covered = end - RATE * 2
            return 0
        if not final:
            keep = end - int(RATE * self.pause_ms / 1000) - RATE // 2
            closed = [(a, b) for a, b in new if b <= keep]
            # The last chunk may still grow when the next span arrives (group_spans joins a short chunk with what follows),
            # so a short one is held back; but only while the silence after it is short. Held back for good, a short answer
            # on one side of a call ("Yes, Friday works") would not appear until that side spoke again, and a short test
            # would show no line at all (1.9.11).
            if closed and closed[-1] == new[-1] and (closed[-1][1] - closed[-1][0]) < self.min_s * RATE \
                    and end - closed[-1][1] < LIVE_CLOSE_S * RATE:
                closed = closed[:-1]
            new = closed
        if not new:
            return 0
        self.chunks.extend(new)
        self.pending.extend(new)
        self.covered = new[-1][1]
        self.cp.start(self.fp, self.chunks, live=True, covered=self.covered)
        return len(new)

    def decode(self, engine, translate=None):
        """Decodes one pending chunk; returns its lines or None. `translate`, when given, is called with the shown lines
        (LiveTranslator.enqueue: it queues them and returns at once); their translations come later, each line sent again
        with it, and the chunk is written to the checkpoint again then, so the final pass has them too. The chunk's
        index and all its lines (the made-up ones too) are in `decoded_chunk` during that call."""
        if not self.pending:
            return None
        self._settle()
        a, b = self.pending.pop(0)
        i = self.chunks.index((a, b)) + 1
        clock = getattr(self, "clock", None) or time.monotonic
        signals, t0 = {}, clock()
        try:
            lines = decode_chunk(engine, self.audio[a - self.base:b - self.base], a, self.allowed, self.forced, self.speaker,
                                 adaptive=self.granularity == "adaptive", context="recording", stats=signals,
                                 mic=getattr(self, "mic", False))
        except Exception as e:
            lines = [{"t": round(a / RATE, 1), "note": f"chunk failed ({type(e).__name__}: {e})"}]
        took = clock() - t0
        if mark_repeated_outros(self, lines):          # an outro come again and again: its shown copies are withdrawn too
            self.withdrawn = True
            self._record_withdrawn()
        shown = without_made_up(lines)                 # what Whisper made up on noise: kept for the final count, never shown
        if any(is_outro(l) for l in shown):            # a copy that may be withdrawn later: its chunk is written again then
            vars(self).setdefault("outro_chunks", {})[i] = (lines, sum(1 for l in lines if l.get("made_up")))
        track_shown = vars(self).setdefault("shown", [])
        track_shown.extend(shown)
        times = [l["t"] for l in shown if "text" in l]
        remarked = mark_doubt(track_shown, since=min(times)) if times else []    # the final pass marks them anew
        if EVENTS:
            for line in shown:
                ev("LINE", json.dumps(dict(line, live=True), ensure_ascii=False))
            here = {id(l) for l in shown}
            for line in remarked:
                if id(line) not in here:
                    ev("LINE", json.dumps(dict(line, live=True), ensure_ascii=False))
        self.decoded_chunk = (i, lines)
        if translate and any("text" in l for l in shown):
            translate(shown)                           # queued: the line is on screen already, its translation follows
        self.cp.record(i, lines)
        if EVENTS:
            fed = getattr(self, "fed", 0)
            spoken = [l for l in shown if "text" in l]
            stat("chunk", src="live", track=getattr(self, "index", 0), i=i, a=a / RATE, b=b / RATE, dec_ms=int(took * 1000),
                 rtf=(b - a) / RATE / took if took > 0 else None, lines=len(spoken),
                 made_up=sum(1 for l in lines if l.get("made_up")), pending=len(self.pending), fed_s=fed / RATE,
                 lag_s=(fed - b) / RATE, lang=_main_language(spoken), **signals)
            # Live: x of y counts what is decoded (the end of this chunk), not what is cut into chunks (1.13.0).
            ev("POS", round(b / RATE, 1), round(fed / RATE, 1))
        return shown

    def _record_withdrawn(self):
        """Writes the earlier chunks whose shown outro was just withdrawn to the checkpoint again, with the mark: resume
        keeps the last record of a chunk, so the final pass neither shows nor sends them again, and its note still
        counts each copy once. A chunk is forgotten here once it holds no unmarked outro. The chunk being decoded is
        not among them yet (decode adds it after this call, and writes it at its end)."""
        chunks = vars(self).setdefault("outro_chunks", {})
        for j, (lines, marked) in list(chunks.items()):
            now = sum(1 for l in lines if l.get("made_up"))
            if now > marked:
                self.cp.record(j, lines)
                chunks[j] = (lines, now)
            if not any(is_outro(l) and not l.get("made_up") for l in lines):
                del chunks[j]

    def close(self):
        self.cp.finish_log_only()


class LiveWorker:
    """A thread that decodes the closed chunks of one or more live tracks, round-robin, as long as the recording runs.
    With `targets`, every decoded line is translated into them as well (offline with the local model beside the speech
    model, or with Claude), so the window shows the translation beside the transcript while the meeting goes on.

    One thread owns the GPU (Whisper, Hy-MT3, TranslateGemma and their loads; mlx-lm's wired limit must not change while
    another thread's work is in flight), and it never waits for a translation: step() decodes a pending chunk whenever
    there is one, and otherwise does one step of the translation (LiveTranslator: one token, one load slice, one NLLB
    batch, or a look at a request running on a helper thread). So a line is shown within CUT_EVERY_S plus one such step
    of its chunk closing, whatever the translation costs (1.13.0; before, a chunk's every line was translated into every
    target before the next chunk was decoded)."""
    def __init__(self, tracks, targets=(), offline=False, source=None, hand_on=False):
        self.tracks = tracks
        self.targets, self.offline, self.source = list(targets), offline, source
        self.hand_on = hand_on                         # a final pass of this process follows: a loaded 7B is handed on to it
        self.clock = time.monotonic                    # a test's virtual clock goes here
        self.stop_flag = threading.Event()
        self.engine_ready = threading.Event()          # set once the speech model is loaded (until then nothing is written)
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.lines = 0
        self.failed = None                             # the error that ended the worker early, if one did
        self.engine = None
        self.current_track = None                      # the track whose chunk is being decoded (for the translator)
        self.overflows = [0]                           # record() puts its count of dropped audio blocks here
        self.marker = None
        self.marker_lock = threading.Lock()            # free_marker may come from follow()'s parent watcher and stop()
        self.rr = 0
        self.last_cut = None
        self.just_decoded = False
        self.speech_busy = 0.0                         # decode seconds since the last @@STAT sys
        self.cut_ms = []
        self.sampler = None
        for k, track in enumerate(tracks):
            try:
                track.index = k                        # for @@STAT chunk
                track.clock = lambda: self.clock()
            except AttributeError:
                pass
        self.translator = LiveTranslator(self)

    # What 1.12.0's callers and tests read on the worker; the translator holds it now.
    @property
    def translation_off(self):
        return self.translator.off

    @translation_off.setter
    def translation_off(self, value):
        self.translator.off = value

    @property
    def models_here(self):
        return self.translator.models_here

    @property
    def models_loaded(self):
        return self.translator.ready

    @property
    def waiting_told(self):
        return self.translator.waiting_told

    def start(self):
        self.marker = live_marker()                    # a processing job in another process pauses (pause_for_recording)
        self.thread.start()

    def fetch_models(self):
        self.translator.fetch_models()

    def load_models(self):
        self.translator.load_models()

    def translate(self, lines):
        """Queues the targets' translations of the lines of one chunk (LiveTranslator.enqueue); returns at once."""
        self.translator.enqueue(lines)

    def _cap_mlx_cache(self, engine):
        """In a live process MLX's buffer cache is capped (MT_MLX_CACHE_MB, 1 GB): unbounded, it may grow to nearly the
        recommended working set beside a 7B translator."""
        mx = getattr(engine, "mx", None)
        if getattr(engine, "name", None) != "mlx" or mx is None:
            return
        fn = getattr(mx, "set_cache_limit", None) or getattr(getattr(mx, "metal", None), "set_cache_limit", None)
        try:
            if callable(fn):
                fn(MLX_CACHE_MB << 20)
        except Exception as e:
            print(f"warning: the MLX cache limit could not be set ({type(e).__name__}: {e})", file=sys.stderr)

    def run(self):
        try:
            started = time.monotonic()
            engine = get_engine()
            self.engine = engine
            stat("model", role="speech", name=mlx_repo() if getattr(engine, "name", None) == "mlx" else WHISPER,
                 engine=getattr(engine, "name", None), state="ready", load_ms=int((time.monotonic() - started) * 1000))
            self._cap_mlx_cache(engine)
            self.translator.start(engine)
            self.engine_ready.set()
            if self.stop_flag.is_set():                # stopped while the model loaded: the final pass does everything
                self.translator.halt()
                return
            self.sampler = SysSampler(self.clock)
            while not self.stop_flag.is_set():
                if not self.step():
                    self.stop_flag.wait(self.idle_wait())
            self.drain()
        except Exception as e:                         # the model could not be loaded, the VAD failed …: said, not silent
            self.failed = e
            self.engine_ready.set()
            if EVENTS:                                 # the window stops saying that the model is loading
                ev("CHECK", "live", "failed")
            note(f"Live transcription stopped ({type(e).__name__}: {e}); the recording goes on and everything is transcribed at the end")
            try:
                self.translator.halt()
            except Exception:
                pass

    def idle_wait(self):
        """How long run() waits when step() found nothing to do: until the next look for chunks (CUT_EVERY_S), or a
        short while when a translation is under way on a helper thread or waits for its turn."""
        now = self.clock()
        until_cut = CUT_EVERY_S if self.last_cut is None else max(0.0, self.last_cut + CUT_EVERY_S - now)
        return max(0.005, min(until_cut, 0.05 if self.translator.active() else CUT_EVERY_S))

    def _next_track(self):
        n = len(self.tracks)
        for k in range(n):
            track = self.tracks[(self.rr + k) % n]
            if getattr(track, "pending", None):
                self.rr = (self.rr + k + 1) % n
                return track
        return None

    def _cut(self, final=False):
        t0 = time.perf_counter()
        for track in self.tracks:
            track.cut(final=final)
        self.cut_ms.append((time.perf_counter() - t0) * 1000)

    def _decode(self, track):
        self.current_track = track
        t0 = self.clock()
        lines = track.decode(self.engine, translate=self.translate) if self.targets else track.decode(self.engine)
        self.speech_busy += self.clock() - t0
        if lines is not None:
            self.lines += sum(1 for l in lines if "text" in l)
        if any(getattr(t, "withdrawn", False) for t in self.tracks):
            self.resend()
        if self.translator.suspended() and getattr(self.engine, "name", None) == "mlx":
            # A translation is suspended between two tokens: its one token in flight is done before anything else runs
            # (belt and braces; Whisper's results are read back already, so this costs about nothing).
            sync = getattr(getattr(self.engine, "mx", None), "synchronize", None)
            if callable(sync):
                sync()
        return lines

    def step(self):
        """One decision of the scheduler, on the worker's thread: look for chunks to close (every CUT_EVERY_S, and after
        each decode), then decode the next pending chunk (round-robin over the tracks) if there is one, else do one step
        of the translation. Returns whether it did any work."""
        now = self.clock()
        if self.last_cut is None or self.just_decoded or now - self.last_cut >= CUT_EVERY_S:
            self._cut()
            self.last_cut = now
        track = self._next_track()
        if track is not None:
            self._decode(track)
            self.just_decoded = True
            self._telemetry()
            return True
        self.just_decoded = False
        worked = False
        if self.targets:
            try:
                worked = self.translator.step(now)
            except Exception as e:                     # the transcript goes on; the translation is made at the end
                self.translator.fail(e)
                worked = True
        self._telemetry()
        return worked

    def _telemetry(self):
        if not EVENTS:
            return
        if self.targets:
            self.translator.queue_stat()
        if self.sampler is None:
            self.sampler = SysSampler(self.clock)
        if self.sampler.due():
            cut = self.cut_ms
            self.sampler.send(cut_ms=sum(cut) / len(cut) if cut else None, duty_speech=self.speech_busy,
                              duty_tr=self.translator.take_busy() if self.targets else 0.0,
                              audio_overflows=self.overflows[0], **{"yield": False})
            self.speech_busy, self.cut_ms = 0.0, []

    def drain(self):
        """After the stop: the translation stops at once (what is queued is left to the final pass, which makes the same
        text with the same model), and the pending speech chunks are decoded for at most LIVE_DRAIN_S. A chunk left
        undecoded is not in the checkpoint's records, so the final pass decodes it."""
        self.translator.halt()
        started = self.clock()
        while True:
            self._cut()
            track = self._next_track()
            if track is None:
                break
            if self.clock() - started >= LIVE_DRAIN_S:
                left = sum(len(getattr(t, "pending", [])) for t in self.tracks)
                print(f"Finishing the live transcript took more than {LIVE_DRAIN_S} s: the {left} chunk(s) left are "
                      "transcribed now with the rest", file=sys.stderr)
                break
            self._decode(track)
            self._telemetry()

    def resend(self):
        """The window again without the lines withdrawn since they were shown (an outro said again and again): @@CLEAR,
        then every track's shown lines that stand, by time, with their translations. One worker sends every @@LINE of a
        recording, so one CLEAR covers both tracks of a call."""
        kept = []
        for track in self.tracks:
            track.withdrawn = False
            track.shown = [l for l in getattr(track, "shown", []) if not l.get("made_up")]
            kept.extend(track.shown)
        if EVENTS:
            ev("CLEAR")
            for line in in_time_order(kept):
                ev("LINE", json.dumps(dict(line, live=True), ensure_ascii=False))

    def stop(self, wait=120):
        """Ends the worker and waits for it: its checkpoint is handed to the final pass only once nothing writes to it. A
        worker still loading the speech model has written nothing and is not waited for (the final pass does the work).
        The worker stops translating at once and decodes for at most LIVE_DRAIN_S (drain)."""
        self.stop_flag.set()
        try:
            self.thread.join(wait)
            if self.thread.is_alive() and not self.engine_ready.is_set():
                note("The speech model was still loading when the recording stopped: nothing was transcribed live, everything is transcribed now")
            else:
                while self.thread.is_alive():          # a slow computer: the current chunk still decodes; say so and wait on
                    print("Still finishing what was transcribed live", file=sys.stderr)
                    self.thread.join(wait)
            for track in self.tracks:
                track.close()
        finally:
            self.free_marker()                         # nothing is transcribed live here any more: a job need not wait for it

    def free_marker(self):
        """Lets go of the live marker taken in start(): a processing job in another process no longer waits for this one.
        Once only, from any thread."""
        with self.marker_lock:
            marker, self.marker = self.marker, None
        if marker is not None:
            marker.free()


class _Job:
    """One unit of the live translation: one line into one target (TranslateGemma, Hy-MT3), or the lines of one chunk
    into one target (NLLB, Claude)."""
    __slots__ = ("kind", "target", "lines", "pair", "track", "chunk", "end", "seq", "enqueued", "started", "gen", "future",
                 "active", "prefill", "stats", "first")

    def __init__(self, kind, target, lines, track, chunk, seq, enqueued, pair=None):
        self.kind, self.target, self.lines, self.pair, self.track, self.chunk = kind, target, lines, pair, track, chunk
        self.end = max(float(l.get("end", l.get("t", 0.0)) or 0.0) for l in lines)
        self.seq, self.enqueued, self.started = seq, enqueued, None
        self.gen = self.future = None
        self.active, self.prefill, self.stats, self.first = 0.0, None, {}, True

    def key(self):
        return (self.end, self.seq)


class LiveTranslator:
    """The live translation of a LiveWorker: the queue of jobs, the one in progress, the model's state and its helper
    threads. Everything that touches MLX or a line runs on the worker's thread (step, enqueue, halt); the prepare
    thread downloads, checks the files, loads the tokenizer and NLLB, and warms the page cache, and calls no MLX; a
    daemon helper thread (_DaemonHelper) runs Claude's requests and, beside the GPU engine, NLLB on the CPU.

    The model's states (@@STAT model and queue): off -> downloading -> checking -> waiting (another process has the
    translation model's slot) -> loading (progress) -> ready <-> behind; failed; nllb (a low-memory Mac); stopped."""
    def __init__(self, worker):
        self.w = worker
        self.targets, self.offline, self.source = worker.targets, worker.offline, worker.source
        self.off = False                               # after a failure: said once, the rest is translated at the end
        self.models_here = threading.Event()           # the models are on disk (fetched in the background)
        self.prepared = threading.Event()              # the prepare thread is done (or there was nothing to prepare)
        self.waiting_told = False
        self.ready = False
        self.stopped = False
        self.state = "off"
        self.queue = []                                # jobs not started, by line end (then as queued)
        self.current = None
        self.seq = 0
        self.chunks = {}                               # (id(track), i) -> [track, i, lines, open jobs, dirty]
        self.newest = {}                               # id(track) -> the newest chunk index enqueued
        self.translated = self.skipped = 0
        self.work = collections.deque()              # (when, seconds) of translation work in the trailing minute
        self.active_sum = 0.0
        self.busy = 0.0                                # seconds of translation work since the last @@STAT sys
        self.started_at = None
        self.last_skip = None
        self.last_skip_told = False
        self.last_queue = None
        self.last_progress = None
        self.duty_blocked = False
        self.llm = None                                # the prepare thread's parts: model folder, tokenizer, bytes
        self.model = self.tok = None
        self.loader = None
        self.took_slot = False                         # this translator took the LLM slot (only then may it free it)
        self.load_started = None
        self.next_slot_try = 0.0
        self.nllb = None                               # NLLB (translator, tokenizer) once loaded
        self.executor = None
        self.engine = None
        self.low_memory = None
        total = total_memory() if offline_llm(self.targets, self.offline) else None
        if total and total < (12 if TRANSLATOR == "hy" else 16) * 2**30:   # the thresholds of preflight's advice
            self.low_memory = total
        self.use_llm = offline_llm(self.targets, self.offline) and not self.low_memory
        # Business use: NLLB never translates live. Where it would take the whole live translation (a low-memory Mac;
        # NLLB as the translator, which _need_key refuses before) the live translation is off from the start and the
        # final pass translates; the lines of a language the model lacks are left out of the queue (enqueue).
        self.business_off = bool(self.targets and self.offline and not self.use_llm and business_use())
        self.business_told = False
        if self.business_off:
            self.off = True
        if self.targets and not self.offline:          # Claude: nothing to load
            self.models_here.set()
            self.prepared.set()
            self.ready = True
            self.state = "ready"

    # ---- the model ----
    def _gpu_model(self):
        """Whether the translator named in telemetry is TranslateGemma or Hy-MT3 (also when business use has turned the
        live translation off, NLLB is not named)."""
        return self.use_llm or (self.business_off and llm_on())

    def model_name(self):
        return claude_label() if not self.offline else llm_repo() if self._gpu_model() else NLLB

    def set_state(self, state, **fields):
        changed = state != self.state
        self.state = state
        if changed or fields:
            stat("model", role="translator", name=self.model_name(),
                 engine="api" if not self.offline else "mlx" if self._gpu_model() else "ct2", state=state, **fields)
        if changed:
            self.queue_stat(force=True)

    def start(self, engine):
        """On the worker's thread once the speech model is loaded: the model's preparation starts beside the work at
        once (not at the first line, which used to stop the transcript for the whole load)."""
        self.engine = engine
        self.started_at = self.w.clock()
        if not self.targets:
            return
        if not self.offline:
            self.set_state("ready")
            return
        if self.business_off:                          # nothing is fetched or loaded live (see __init__)
            if self.low_memory:
                print(f"On this {self.low_memory // 2**30} GB Mac the live translation is off: NLLB-200, which translates "
                      f"live on a Mac this small, is not used in business use; {llm_label()} translates at the end",
                      file=sys.stderr)
            else:
                print(f"Live translation is off: {NLLB_NOT_USED}", file=sys.stderr)
            stat("model", role="translator", name=self.model_name(), engine="mlx" if self._gpu_model() else "ct2", state="off")
            self.models_here.set()
            self.prepared.set()
            return
        if self.low_memory:
            print(f"On this {self.low_memory // 2**30} GB Mac the live translation uses NLLB; {llm_label()} translates at "
                  "the end", file=sys.stderr)
            stat("model", role="translator", name=llm_repo(), engine="mlx", state="nllb")
        if self.use_llm:
            try:
                import mlx_lm  # noqa: F401  mlx-lm makes its generation stream when imported: on this thread, not the prepare thread's
            except Exception as e:
                self.fail_load(e)
                self.prepared.set()
                return
        threading.Thread(target=self.prepare, daemon=True).start()

    def fetch_models(self):
        """On a thread of its own: the translation models downloaded if they are not here yet (7 GB for TranslateGemma,
        4.2 GB for Hy-MT3 the first time), so that neither the recording nor the live transcript waits for them."""
        try:
            for repo, size in translation_models(self.targets, self.offline):
                try:
                    fetch_model(repo, size, stage=False)
                except Exception as e:
                    if repo == NLLB and llm_on():      # TranslateGemma's or Hy-MT3's lines go on; NLLB's wait for the end
                        print(f"NLLB could not be fetched ({type(e).__name__}); the lines {llm_label()} does not cover "
                              "are translated at the end", file=sys.stderr)
                        continue
                    raise
        except Exception as e:
            self.off = True
            self.set_state("failed", error=f"{type(e).__name__}: {e}")
            note(f"Live translation is off ({type(e).__name__}: {e}): the translation model could not be fetched; "
                 "the lines are transcribed live and translated when the recording ends")
        finally:
            self.models_here.set()

    def _download_progress(self, done):
        """@@STAT model downloading with the bytes so far, twice a second: the size of the partial files in the Hugging
        Face cache (best effort: huggingface_hub writes a download to blobs/<hash>.incomplete); the total is known for
        the pinned Hy-MT3 files only."""
        repos = [repo for repo, _ in translation_models(self.targets, self.offline)]
        total = sum(size for repo, _, _, size, _ in HY_FILES) if TRANSLATOR == "hy" and HY == HY_DEFAULT and self.use_llm else None
        while not done.wait(0.5):
            got = hf_partial_bytes(repos)
            if got is not None:
                stat("model", role="translator", name=self.model_name(), engine="mlx" if self.use_llm else "ct2",
                     state="downloading", done_bytes=got, total_bytes=total,
                     progress=min(1.0, got / total) if total else None)

    def prepare(self):
        """The prepare thread: all the I/O and CPU work of the translation model, and no MLX. Downloads (fetch_models),
        the pinned Hy-MT3 files' check (once per process: _HY_FILES_CHECKED), the tokenizer, the page cache warmed with
        the weights, and NLLB when it is the translator. The worker then evaluates the weights in slices."""
        try:
            if not all(model_present(repo) for repo, _ in translation_models(self.targets, self.offline)):
                self.set_state("downloading")
                done = threading.Event()
                threading.Thread(target=self._download_progress, args=(done,), daemon=True).start()
                try:
                    self.fetch_models()
                finally:
                    done.set()
            else:
                self.models_here.set()
            if self.off or self.stopped:
                return
            try:
                if self.use_llm:
                    self.set_state("checking")
                    self.llm = llm_live_parts(lambda: self.stopped)
                else:
                    self.set_state("loading")
                    started = time.monotonic()
                    self.nllb = get_nllb(keep_engine=True)
                    self.set_state("nllb" if self.low_memory else "ready", load_ms=int((time.monotonic() - started) * 1000))
                    self.ready = True
            except Exception as e:                     # no memory, a broken download: the transcript goes on live
                self.fail_load(e)
        finally:
            self.prepared.set()

    def fail_load(self, e):
        self.off = True
        self.set_state("failed", error=f"{type(e).__name__}: {e}")
        note(f"Live translation is off ({type(e).__name__}: {e}): the translation model could not be loaded; "
             "the lines are transcribed live and translated when the recording ends")

    def load_models(self):
        """The 1.12.0 way, all at once on the caller's thread: the model that takes most lines, TranslateGemma or Hy-MT3
        when a target is one of its languages, else NLLB."""
        if llm_on() and any(llm_code(t) for t in self.targets):
            if TRANSLATOR == "hy" and HY == HY_DEFAULT:
                fetch_hy(stage=False, refetch=False)   # checked here first: a file to download again waits for the final pass
            get_llm(keep_engine=True)
        else:
            get_nllb(keep_engine=True)

    def _load_step(self, now):
        """One step of TranslateGemma's or Hy-MT3's load on the worker's thread: take the slot (or wait for it), build
        the model with lazy weights, or evaluate one slice of them. Returns whether it did work. A failure (no memory)
        ends the live translation with a note; the transcript goes on."""
        try:
            return self._load_one(now)
        except Exception as e:
            self.loader = None
            self.model = None
            _mlx_clear_cache()
            self._free_slot()
            _WANT.free()
            self.fail_load(e)
            return True

    def _free_slot(self):
        """The LLM slot given back, but only by the translator that took it: _SLOT is one object per process, and a
        final pass of this process may hold it for its own model (a stop that gave up waiting for a worker whose speech
        model was still loading, which then halts late)."""
        if self.took_slot:
            self.took_slot = False
            _SLOT.free()

    def _load_one(self, now):
        if self.model is None:
            if now < self.next_slot_try:
                return False
            # A processing job has the model loaded: it hands it over. One of this process counts as busy too (try_take
            # returns at once when the process holds the slot), so the slot is never taken twice nor freed for another.
            if _SLOT.held or not _SLOT.try_take():
                _WANT.try_take()
                if self.state != "waiting":
                    self.set_state("waiting")
                self.next_slot_try = now + 2.0
                return False
            self.took_slot = True
            _WANT.free()
            self.load_started = now
            self.set_state("loading", progress=0.0, bytes=self.llm.bytes)
            t0 = self.w.clock()
            self.model = llm_live_model(self.llm.path)
            self.loader = eval_in_slices(self.model)
            self.add_busy(t0, duty=False)
            return True
        t0 = self.w.clock()
        try:
            done, total = next(self.loader)
        except StopIteration:
            self.loader = None
            self.tok = self.llm.tok
            self.ready = True
            self.set_state("ready", progress=1.0, load_ms=int((self.w.clock() - self.load_started) * 1000), bytes=self.llm.bytes)
            return True
        self.add_busy(t0, duty=False)
        progress = done / total if total else 1.0
        if progress >= 1.0 or self.last_progress is None or self.w.clock() - self.last_progress >= 0.5:
            self.last_progress = self.w.clock()
            stat("model", role="translator", name=self.model_name(), engine="mlx", state="loading", progress=progress,
                 done_bytes=done, total_bytes=total)
        return True

    # ---- the queue ----
    def enqueue(self, shown):
        """Called by LiveTrack.decode with the shown lines of one chunk (on the worker's thread): one job per line and
        target for TranslateGemma or Hy-MT3 (a line already in the target gets its text at once), one per chunk and
        target for NLLB and Claude. Returns at once."""
        if not self.targets:
            return
        spoken = [l for l in shown if "text" in l]
        if not spoken:
            return
        track = self.w.current_track
        info = getattr(track, "decoded_chunk", None) if track is not None else None
        i, lines = info if info else (None, shown)
        if self.off or self.stopped:
            self.skip_lines([(l, list(self.targets)) for l in spoken], "stop" if self.stopped else "off")
            return
        if self.offline and not self.models_here.is_set() and not self.waiting_told:
            self.waiting_told = True
            print("Live translation starts once the translation model is downloaded; until then the lines are "
                  "translated at the end", file=sys.stderr)
        now = self.w.clock()
        jobs, at_once = [], []
        for target in self.targets:
            rest = []
            for line in spoken:
                pair = llm_pair(line.get("lang"), target, self.source) if self.use_llm else None
                if pair and same_language(*pair):     # already in the target: its own text, at once (as translate_texts)
                    self.apply(line, target, line["text"], llm_repo())
                    at_once.append(line)
                elif pair:
                    jobs.append(_Job("llm", target, [line], track, i, self._seq(), now, pair=pair))
                else:
                    rest.append(line)
            if rest:
                if self.offline and business_use():    # NLLB-200 is not used in business use: no NLLB job, live or later
                    self.skip_lines([(l, [target]) for l in rest], "business")
                    if not self.business_told:
                        self.business_told = True
                        print(f"The lines {llm_label()} does not cover are not translated, live or at the end: NLLB-200 is "
                              "not used in business use", file=sys.stderr)
                elif self.use_llm and _NLLB_FAILED:    # NLLB could not be loaded beside the model: those wait for the end
                    self.skip_lines([(l, [target]) for l in rest], "off")
                else:
                    jobs.append(_Job("nllb" if self.offline else "claude", target, rest, track, i, self._seq(), now))
        if EVENTS:
            for line in {id(l): l for l in at_once if not l.get("made_up")}.values():
                ev("LINE", json.dumps(dict(line, live=True, tr_ms={t: 0 for t in (line.get("tr") or {})}), ensure_ascii=False))
        if i is not None and track is not None:
            entry = self.chunks.setdefault((id(track), i), [track, i, lines, 0, False])
            entry[3] += len(jobs)
            entry[4] = entry[4] or bool(at_once)
            self.newest[id(track)] = max(i, self.newest.get(id(track), 0))
        for job in jobs:
            import bisect
            keys = [j.key() for j in self.queue]
            self.queue.insert(bisect.bisect(keys, job.key()), job)

    def _seq(self):
        self.seq += 1
        return self.seq

    def apply(self, line, target, text, by):
        """A translation onto its line, exactly as translate_live puts it (tr, tr_of, tr_by, tr_offline)."""
        line.setdefault("tr", {})[target] = text
        line["tr_of"] = line["text"]
        line.setdefault("tr_by", {})[target] = by
        line["tr_offline"] = bool(self.offline)

    def _chunk_done(self, job, changed):
        """One job of a chunk finished or was left out: once its chunk has none left, the chunk is written to the
        checkpoint again with its translations (resume keeps a chunk's last record)."""
        if job.chunk is None or job.track is None:
            return
        entry = self.chunks.get((id(job.track), job.chunk))
        if entry is None:
            return
        entry[3] -= 1
        entry[4] = entry[4] or changed
        if entry[3] <= 0:
            del self.chunks[(id(job.track), job.chunk)]
            if entry[4]:
                self._record(entry)

    def _record(self, entry):
        cp = getattr(entry[0], "cp", None)
        if cp is not None:
            cp.record(entry[1], entry[2])

    def flush_records(self):
        """At the stop: every chunk with a translation not yet written is written again."""
        for key, entry in list(self.chunks.items()):
            if entry[4]:
                self._record(entry)
            del self.chunks[key]

    def skip_lines(self, items, reason, jobs=()):
        """Lines left to the final pass: each sent once with tr_skip (event only), and one @@STAT trskip; its total counts
        only those the final pass translates (not reason "business", whose lines it keeps in the original). A line withdrawn
        from the window since it was queued (made_up: an outro said again and again, then @@CLEAR) is not sent again: the
        final pass leaves it out too."""
        merged = {}
        for line, targets in items:
            if line.get("made_up"):
                continue
            merged.setdefault(id(line), [line, []])
            merged[id(line)][1].extend(t for t in targets if t not in merged[id(line)][1])
        if not merged:
            return
        if reason != "business":                   # those are not translated at the end either: kept in the original
            self.skipped += len(merged)
        if EVENTS:
            for line, targets in merged.values():
                ev("LINE", json.dumps(dict(line, live=True, tr_skip=targets), ensure_ascii=False))
        stat("trskip", reason=reason, lines=len(merged), targets=list(dict.fromkeys(t for _, ts in merged.values() for t in ts)),
             total=self.skipped)

    def _skip_jobs(self, jobs, reason):
        self.skip_lines([(l, [job.target]) for job in jobs for l in job.lines], reason)
        for job in jobs:
            self._chunk_done(job, False)

    def behind(self, job):
        """How far a job's lines are behind the audio fed to their track, in audio seconds."""
        return getattr(job.track, "fed", 0) / RATE - job.end if job.track is not None else 0.0

    def _skip_to_newest(self, now):
        """When the oldest queued job is more than LIVE_TR_BEHIND_S behind, every queued job of a chunk older than its
        track's newest decoded chunk is left to the final pass: the translations come back to "now" (a job already
        started is finished). A job that has waited in the queue longer than LIVE_TR_BEHIND_S goes too (its chunk may be
        the newest when nobody speaks): started, it would come later than G2's bound (measured in the lag grid: 43 s on
        a call at 6 s a line). The state is `behind` until no skip has happened for 60 s."""
        if self.state == "behind" and (self.last_skip is None or now - self.last_skip > 60):
            self.set_state("ready")                    # (only a ready translator is ever behind: see below)
        if not self.queue:
            return
        behind = self.behind(self.queue[0]) > LIVE_TR_BEHIND_S
        old = [j for j in self.queue if (behind and j.chunk is not None and j.track is not None and j.chunk < self._newest(j.track))
               or now - j.enqueued > LIVE_TR_BEHIND_S]
        if not old:
            return
        gone = {id(j) for j in old}
        self.queue = [j for j in self.queue if id(j) not in gone]
        lines = len({id(l) for j in old for l in j.lines})
        # Why they aged: waiting for the slot another process holds, the duty cap, or the translation being slower.
        self._skip_jobs(old, "slot" if self.state == "waiting" else "duty" if self.duty_blocked else "behind")
        self.last_skip = now
        if self.state != "behind" and (self.ready or not self.last_skip_told):
            self.last_skip_told = True
            print(f"Live translation is behind: {lines} lines are left for the translation at the end", file=sys.stderr)
            if self.ready:                             # while downloading or loading, that state stays on show
                self.set_state("behind")

    def _newest(self, track):
        """The index of the newest chunk decoded on a track (chunks are decoded in order)."""
        chunks, pending = getattr(track, "chunks", None), getattr(track, "pending", None)
        if isinstance(chunks, list) and isinstance(pending, list):
            return len(chunks) - len(pending)
        return self.newest.get(id(track), 0)

    def duty(self, now):
        while self.work and self.work[0][0] < now - 60:
            self.active_sum -= self.work.popleft()[1]
        return self.active_sum

    def add_busy(self, t0, job=None, duty=True):
        """Time spent on the worker's thread: in @@STAT sys duty_tr, and (not a load's: duty=False) in the trailing
        minute's duty that LIVE_TR_DUTY caps, so the jobs that waited during a load are not held back by it."""
        now = self.w.clock()
        d = max(0.0, now - t0)
        if duty:
            self.work.append((now, d))
            self.active_sum += d
        self.busy += d
        if job is not None:
            job.active += d
        return d

    def take_busy(self):
        busy, self.busy = self.busy, 0.0
        return busy

    def active(self):
        """Whether a step could do something soon (run() then waits only a short while)."""
        if self.off or self.stopped:
            return False
        if self.current is not None or self.loader is not None:
            return True
        if self.prepared.is_set() and not self.ready and self.use_llm:
            return True
        return bool(self.queue) and self.ready

    def suspended(self):
        return self.current is not None and self.current.gen is not None

    def has_work(self):
        """Queued or running work, or a model still to prepare (for a test that drives the steps itself)."""
        if self.off or self.stopped:
            return False
        return bool(self.queue) or self.current is not None or not self.prepared.is_set() or (self.use_llm and not self.ready)

    # ---- one step ----
    def step(self, now):
        """One unit of translation work; returns whether it did any."""
        if not self.targets or self.stopped:
            return False
        if self.off:
            if self.queue or self.current is not None:
                self._drop(self.queue + ([self.current] if self.current is not None else []), "off")
            return False
        if not self.ready:
            self._skip_to_newest(now)                  # lines queued during a long download or load age too (A5)
            if not self.prepared.is_set() or not self.use_llm:
                return False
            return self._load_step(now)
        if self.current is not None:
            return self._advance()
        self._skip_to_newest(now)
        if not self.queue:
            return False
        self.duty_blocked = self.duty(now) > LIVE_TR_DUTY * 60.0   # the jobs that wait age, and the rule above skips them
        if self.duty_blocked:
            return False
        job = self.queue.pop(0)
        job.started = now
        self._begin(job)
        self.current = job
        return self._advance()

    def _begin(self, job):
        if job.kind == "llm":
            _thread_stream()                           # mlx-lm's generation stream on this thread
            if TRANSLATOR == "hy":
                job.gen = hy_steps(job.pair[0], job.lines[0]["text"], llm_code(job.target), self.model, self.tok, job.stats)
            else:
                job.gen = gemma_steps(job.pair[0], job.lines[0]["text"], llm_code(job.target), self.model, self.tok, job.stats)
        elif job.kind == "nllb":
            if getattr(self.engine, "name", None) != "mlx" and self.nllb is not None:
                job.gen = _nllb_text_steps(job.lines, job.target, self.source, self.nllb)    # inline: Whisper is on the CPU too
            else:                                      # beside the GPU engine: on the CPU, on the helper thread
                nllb = self.nllb
                job.future = self._executor().submit(lambda: _collect(_nllb_text_steps(job.lines, job.target, self.source, nllb)))
        else:
            job.future = self._executor().submit(translate_texts, job.lines, job.target, False, self.source)

    def _executor(self):
        if self.executor is None:
            self.executor = _DaemonHelper("mt-live-helper")
        return self.executor

    def _advance(self):
        job = self.current
        if job.future is not None:
            if not job.future.done():
                return False
            self.current = None
            try:
                result = job.future.result()
            except Exception as e:
                if job.kind == "nllb" and self.use_llm:  # NLLB beside the model: its lines wait for the final pass
                    _NLLB_FAILED.append(e)
                    print(f"NLLB could not be loaded ({type(e).__name__}: {e}); the lines {llm_label()} does not cover are "
                          "translated at the end", file=sys.stderr)
                    self._skip_jobs([job], "off")
                    return True
                self.fail(e, job)
                return True
            job.active = max(job.active, self.w.clock() - job.started)
            self._finish(job, result)
            return True
        t0 = self.w.clock()
        try:
            next(job.gen)
        except StopIteration as done:
            self.add_busy(t0, job)
            self.current = None
            self._finish(job, done.value)
            return True
        except Exception as e:
            self.current = None
            self.fail(e, job)
            return True
        d = self.add_busy(t0, job)
        if job.first:
            job.first, job.prefill = False, d
        return True

    def _finish(self, job, value):
        if job.kind == "llm":
            text, cut = value if TRANSLATOR == "hy" else (value, False)
            if cut:
                print("1 line(s) ran to the token limit and may be cut short or repeat", file=sys.stderr)
            if job.stats.get("replies"):
                print(reply_note(1, llm_label(), job.target), file=sys.stderr)
            texts, by = [text], llm_repo()
        else:
            texts, by = value, NLLB if job.kind == "nllb" else claude_by()
        ms = int(job.active * 1000)
        changed = False
        for line, text in zip(job.lines, texts):
            if text is None:
                continue
            self.apply(line, job.target, text, by)
            changed = True
            if EVENTS and not line.get("made_up"):   # withdrawn since it was queued (resend): not shown again
                ev("LINE", json.dumps(dict(line, live=True, tr_ms={job.target: ms}), ensure_ascii=False))
        self.translated += len(job.lines)
        if EVENTS:
            st = job.stats
            gen_s = job.active - (job.prefill or 0.0)
            stat("tr", src="live", track=getattr(job.track, "index", 0), t=job.lines[0].get("t"), target=job.target,
                 model=("hy" if TRANSLATOR == "hy" else "gemma") if job.kind == "llm" else job.kind, lines=len(job.lines),
                 ms=ms, wait_ms=int(max(0.0, job.started - job.enqueued) * 1000),
                 prefill_ms=int(job.prefill * 1000) if job.prefill is not None else None, in_tok=st.get("in_tok"),
                 out_tok=st.get("out_tok"), tps=st["out_tok"] / gen_s if st.get("out_tok") and gen_s > 0 else None,
                 finish=st.get("finish"), lag_s=self.behind(job), queue=len(self.queue))
        self._chunk_done(job, changed)

    def _drop(self, jobs, reason):
        for job in jobs:
            if job.gen is not None:
                try:
                    job.gen.close()                    # runs mlx-lm's wired_limit finally: synchronizes, restores the limit
                except Exception:
                    pass
        self.current = None
        self.queue = []
        self._skip_jobs(jobs, reason)

    def fail(self, e, job=None):
        """A translation failed (no network, the model): the live translation ends with a note, the transcript goes on."""
        if self.off:
            return
        self.off = True
        note(f"Live translation stopped ({type(e).__name__}: {e}); the translation is made when the recording ends")
        self.set_state("failed", error=f"{type(e).__name__}: {e}")
        self._drop(([job] if job is not None else []) + ([self.current] if self.current is not None else []) + self.queue,
                   "off")

    def queue_stat(self, force=False):
        """@@STAT queue every STAT_QUEUE_EVERY_S (and at a change of state)."""
        if not EVENTS or not self.targets:
            return
        now = self.w.clock()
        if self.last_queue is not None and now - self.last_queue < (STAT_QUEUE_EVERY_S / 2 if force else STAT_QUEUE_EVERY_S):
            return                                     # at most 2 a second, state changes included
        self.last_queue = now
        tracks = self.w.tracks
        jobs = list(self.queue) + ([self.current] if self.current is not None else [])
        oldest = max((self.behind(j) for j in jobs), default=None)
        window = min(60.0, max(1.0, now - self.started_at)) if self.started_at is not None else 60.0
        behind_s = []
        for t in tracks:
            pending = getattr(t, "pending", None) or []
            behind_s.append(max(0.0, (getattr(t, "fed", 0) - pending[0][1]) / RATE) if pending and isinstance(pending[0], tuple) else 0.0)
        stat("queue", state=self.state, jobs=len(jobs), oldest_s=oldest, duty=self.duty(now) / window,
             translated=self.translated, skipped=self.skipped, pending=[len(getattr(t, "pending", None) or []) for t in tracks],
             behind_s=behind_s)

    def halt(self):
        """The recording stopped (on the worker's thread): the job in progress is closed and every queued one is left to
        the final pass; a loaded model is handed to this process's final pass (record without --no-transcribe), a
        half-loaded one let go."""
        if self.stopped:
            return
        self.stopped = True
        jobs = ([self.current] if self.current is not None else []) + self.queue
        if jobs:
            self._drop(jobs, "stop")
        self.flush_records()
        if self.loader is not None:
            try:
                self.loader.close()
            except Exception:
                pass
            self.loader = None
        if self.ready and self.model is not None and self.w.hand_on:
            _LIVE_MODEL[(TRANSLATOR, llm_repo())] = (self.model, self.tok)   # the slot stays held with it
            self.took_slot = False                     # it is the final pass's now, with the model (_load_hy, _load_gemma)
        elif self.use_llm:
            if self.model is not None:
                self.model = None
                _mlx_clear_cache()
            self._free_slot()
        _WANT.free()
        self.model = self.tok = None
        if self.executor is not None:
            self.executor.shutdown(wait=False)
        if self.targets:
            self.set_state("stopped")


class _DaemonHelper:
    """One daemon thread that runs the submitted calls in order, each giving a concurrent.futures.Future. Unlike a
    ThreadPoolExecutor's thread (joined when the interpreter exits), a call still running after the stop (a Claude
    request on a stalled network, a CPU NLLB batch) does not keep the process from ending: its result is not wanted."""

    def __init__(self, name):
        import queue
        self.calls = queue.SimpleQueue()
        self.thread = threading.Thread(target=self._run, name=name, daemon=True)
        self.thread.start()

    def _run(self):
        while True:
            item = self.calls.get()
            if item is None:
                return
            future, fn, args = item
            if not future.set_running_or_notify_cancel():
                continue
            try:
                future.set_result(fn(*args))
            except BaseException as e:
                future.set_exception(e)

    def submit(self, fn, *args):
        from concurrent.futures import Future
        future = Future()
        self.calls.put((future, fn, args))
        return future

    def shutdown(self, wait=False):
        self.calls.put(None)
        if wait:
            self.thread.join()


def hf_partial_bytes(repos):
    """The bytes of the downloads in progress (blobs/*.incomplete) of these repos in the Hugging Face cache, or None."""
    try:
        from huggingface_hub import constants
        cache = Path(constants.HF_HUB_CACHE)
    except Exception:
        cache = Path(os.environ.get("HF_HUB_CACHE") or Path.home() / ".cache" / "huggingface" / "hub")
    total, found = 0, False
    for repo in repos:
        if HY == HY_DEFAULT and repo == HY_DEFAULT:
            names = {r for r, *_ in HY_FILES}
        else:
            names = {repo}
        for name in names:
            for blob in (cache / f"models--{name.replace('/', '--')}" / "blobs").glob("*.incomplete"):
                try:
                    total += blob.stat().st_size
                    found = True
                except OSError:
                    pass
    return total if found else None


def offline_llm(targets, offline):
    """Whether the offline translation of `targets` goes to TranslateGemma or Hy-MT3 (a target among its languages)."""
    return bool(offline and targets and llm_on() and any(llm_code(t) for t in targets))


def looks_mixed(probs):
    """Adaptive chunking: do a chunk's language probabilities suggest more than one language in it?"""
    if not probs:
        return False
    second = probs[1][1] if len(probs) > 1 else 0.0
    return probs[0][1] < SPLIT_CONF or second > SPLIT_SECOND


def retry_language(probs, allowed, lang, conf, guess):
    """The second language decode_unit decodes a unit in, or None (decode once). Not sure (conf under LOW_CONF, not a
    guess): the runner-up, that is the likeliest other chosen language, or without a list Whisper's own second choice.
    A language outside the chosen list that won (a guess, UNLISTED_CONF or more) but under UNLISTED_SURE: the likeliest
    listed language, since Whisper is often that sure of a listed language it heard wrong and of what it makes up on
    noise (one recording with two listed languages, judged line by line from the text alone: of its 45 unlisted lines
    between 0.7 and 0.97, 20 were in the wrong language, 2 made up and 6 real, 17 unclear; of the 6 at 0.97 or more, 4
    were real)."""
    if not guess and conf < LOW_CONF:
        if len(allowed) > 1:
            return runner_up(probs, allowed, lang)
        return probs[1][0] if not allowed and probs and len(probs) > 1 else None
    if guess and len(allowed) > 1 and lang not in allowed and conf < UNLISTED_SURE:
        return best_allowed(probs, allowed)[0]
    return None


def decode_unit(engine, state, allowed, forced):
    """Language decision and decoding of one analysed unit (a chunk, or a piece of one): (segments, lang, conf, guess).
    When the decision is in doubt (retry_language) the unit is decoded in a second language as well and the decode
    Whisper found likelier (mean log-probability; the first on a tie) is kept; conf and guess stay those of the first
    decision, so a line moved from an unlisted language to a listed one keeps its ? tag."""
    if forced:
        lang, conf, guess = forced, 1.0, False
    else:
        lang, conf, guess = choose_language(state.probs, allowed)
    segs = engine.decode(state, lang)
    other = None if forced else retry_language(state.probs, allowed, lang, conf, guess)
    if other:
        alt = engine.decode(state, other)
        if mean_logprob(alt) > mean_logprob(segs):
            segs, lang = alt, other
    return segs, lang, conf, guess


# ---------- what Whisper makes up on noise ----------
# Whisper learned from subtitled video: on silence, music or noise it writes the credits and outros of those subtitles
# ("Субтитры сделал DimaTorzok", "Редактор субтитров А.Синецкая Корректор А.Егорова", "Subtitles by the Amara.org
# community": openai/whisper discussions 928, 1873 and 2608; Barański et al. 2025, "Investigation of Whisper ASR
# Hallucinations Induced by Non-Speech Audio"). Its own no-speech score does not catch them: such a line is decoded with
# confidence, and large-v3-turbo reports a no-speech probability of about 0 even for silence (SYSTRAN/faster-whisper#1128).
# MADE_UP_ALWAYS (and MADE_UP_CAPTION): text that is essentially never real speech (subtitle credits, Amara.org, named
# subtitle authors, sound captions); MADE_UP_MEDIA: the phrases of a published video ("Thanks for watching", channel
# plugs, broadcaster tags, "Продолжение следует"): in a recording or a call they are dropped like a credit (and cut
# off the end of a real line), in an imported file (which may be such a video) only with a sign that nobody said them;
# MADE_UP_DOUBTFUL: outros and plugs people really say in meetings too ("Спасибо за внимание", "Subscribe to the
# channel", "Captions by Friday"), dropped only with a sign that nobody said them; MADE_UP_MEETING: the same, but never
# counted as repeated (goodbyes several people say: "Bis zum nächsten Mal", "See you tomorrow"); MADE_UP_SHORT: short thanks and goodbyes ("Thank you.", "Спасибо."), never
# dropped by their text, only alone in their chunk and timed by Whisper past the end of the audio (made_up). The signs:
# stretched over near-silence (_stretched), timed far past the end of the chunk's audio (OVERHANG_S), a decode that still
# fails Whisper's own thresholds after its temperature fallback (_failed, for MADE_UP_MEDIA in an imported file only),
# or 3 times or more on one track (MADE_UP_MEDIA and MADE_UP_DOUBTFUL). Every
# pattern matches a whole sentence (^...$), never a part of a longer one. The lists were collected from the reports and
# from the filters of other projects (Vexa, hex, Speech-Translate, BeniaBot, NeuroMita, Lapsus, Sharrnah, tapeback) and
# checked against real sentences in the tests.
MADE_UP_ALWAYS = [re.compile(p, re.I) for p in (
    # Субтитры сделал/создавал/делал/добавил DimaTorzok; bare DimaTorzok; 'канал Субтитры сделал DimaTo...; repeated
    # without a break; run into 'Продолжение следует' ('Субтитры сделал DimaTorzok, Продолжение следует...')
    r"^[\W_]*(?:(?:канал\W+)?(?:субтитры\W+)?(?:\w+\W+)?dima\W?torzok[\W_]*)+(?:продолжение\W+следует[\W_]*)?$",
    # Субтитры подогнал «Симон»!
    r"^[\W_]*субтитры\W+подогнал\W+симон[\W_]*$",
    # Редактор субтитров А.Синецкая/А.Семкин/М.Лосева/Е.Воинова Корректор А.Егорова/А.Кулакова; Редакто...; also run
    # into 'Продолжение следует...' without a sentence break
    r"^[\W_]*(?:редактор|субтитры)\W+субтитров\W+(?-i:[А-ЯЁ])(?:\.\s?|\s)(?-i:[А-ЯЁ][а-яё]+(?:-[А-ЯЁ][а-яё]+)?)(?:\W+корректор\W+(?-i:[А-ЯЁ])(?:\.\s?|\s)(?-i:[А-ЯЁ][а-яё]+(?:-[А-ЯЁ][а-яё]+)?))?(?:\W+продолжение\W+следует)?[\W_]*$",
    # Корректор А.Егорова / Корректор А.Кулакова as a separate segment (the tail of the editor credit); also glued
    # without the initial, 'Корректор .Кулакова' (tapeback _quality.py): the dot right before the surname, never a
    # plain 'Корректор Егорова' or 'Корректор. Егорова.' (a proofreader named in an editorial meeting)
    r"^[\W_]*корректор(?:\W+(?-i:[А-ЯЁ])(?:\.\s?|\s)|\s?\.)(?:егорова|кулакова)[\W_]*$",
    # Субтитры А.Синецкая (NeuroMita whisper_recognizer.py)
    r"^[\W_]*субтитры\W+(?-i:[А-ЯЁ])\.\s?синецкая[\W_]*$",
    # Субтитры и корректура Оксаны Каменской (NeuroMita)
    r"^[\W_]*субтитры\W+и\W+корректура\W+оксаны\W+каменской[\W_]*$",
    # www.northstarit.co.uk (openai/whisper discussion 928)
    r"^[\W_]*(?:www\W+)?northstarit\W+co\W+uk[\W_]*$",
    # This video is a derivative work of the Touhou Project (openai/whisper discussion 1873)
    r"^[\W_]*this\W+video\W+is\W+a\W+derivative\W+work\W+of\W+the\W+touhou\W+project[\W_]*$",
    # Спасибо за субтитры Алексею Дубровскому!
    r"^[\W_]*спасибо\W+за\W+субтитры\W+алексею\W+дубровскому[\W_]*$",
    # Субтитрувальниця Оля Шор, also with 'Дякую за перегляд!' in front in the same segment
    r"^[\W_]*(?:дякую\W+за\W+перегляд\W+)?субтитрувальниц[яі]\W+оля\W+шор[\W_]*$",
    # Upper-case Russian sound captions: ДИНАМИЧНАЯ МУЗЫКА, ВЕСЕЛАЯ МУЗЫКА, АПЛОДИСМЕНТЫ, СМЕХ. Case-se...
    r"^[\W_]*(?-i:(?:[А-ЯЁ]+\s)?(?:МУЗЫКА|АПЛОДИСМЕНТЫ|СМЕХ|ПЕРЕСТРЕЛКА|ВЗРЫВ|ВЫСТРЕЛЫ?|ГРОМ|ПЛАЧ|КРИК|СТУК|ГУДОК|СИРЕНА|ЛАЙ\sСОБАК))[\W_]*$",
    # Amara.org credits in about 15 languages: Subtitles by the Amara.org community; Sous-titres réalis...
    r"^[\W_]*(?:[\w'’]+\W+(?:e|i|and|und|et|y|и|ja)\W+|a\W+)?(?:小[编編])?(?:subtit\w*|sous\W?titr\w*|untertitel\w*|sottotitol\w*|subt[ií]t[uo]l\w*|legenda\w*|napis\w*|ondertitel\w*|undertext\w*|felirat\w*|субтитр\w*|титр\w*|字幕|자막|transcri\w*|tłumacz\w*|traduc\w*|übersetz\w*|caption\w*)(?:\W+(?:by|the|par|para|per|la|de|d|des|du|die|från|von|der|pela|pelo|da|do|das|przez|door|dalla|dal|por|del|en|español|réalisés?|créés?|stworzone|wykonane|robione|ingediend|gemaakt|creati|realizados|creados|hechos|aufgrund|community|comm?unauté|comunidade|comunidad|comunitat|comunità|społeczność|gemeenschap|gemeinschaft|közösség\w*|készítette|az|a|e|i|und|and|et|y|и|сообществом|создавались|созданы|сделаны|subtítulos|legendas|napisy)\b|\W*(?:由|字幕|社[区區群])){0,6}?\W*amara\W*org(?:\W+(?:community|comm?unauté|gemeinschaft|gemenskapen|gemeenschap|comunidade|comunidad|comunitat|comunità|społeczność|közösség\w*|сообщества?)\b|\W*(?:社[区區群](?:提供)?|提供))?[\W_]*$",
    # Amara.org (optionally plus 'community' in a few languages) as the whole segment
    r"^[\W_]*(?:www\W+)?amara\W*org(?:\W+(?:community|communauté|gemeinschaft|gemeenschap|comunidade|comunidad|comunità|społeczność|közösség|сообщество))?[\W_]*$",
    # 由 Amara.org 社群提供的字幕
    r"^[\W_]*由\W*amara\W*org\W*社[群区區]提供的字幕[\W_]*$",
    # Untertitel im Auftrag des ZDF (für funk), 2017-2021; Untertitelung des ZDF für funk, 2017; Untertitelung des ZDF.;
    # Untertitelung. BR 2018: 'des/der <broadcaster>' or '<broadcaster> <year>' (a plain 'Untertitel für ARD und ZDF.' or
    # 'Untertitel vom ZDF.' is said at work); not asked ('Untertitel des ZDF?' is a question in a meeting)
    r"^[\W_]*untertitel(?:ung)?(?:\W+im\W+auftrag)?\W+(?:(?:des|der)\W+(?:ard|zdf|ndr|wdr|swr|br|mdr|hr|rbb|funk|deutschen\W+welle)|(?:ard|zdf|ndr|wdr|swr|br|mdr|hr|rbb|funk|deutschen\W+welle)\W+(?:19|20)\d\d)(?:\W+(?:des|der|von|vom|für|und|ard|zdf|ndr|wdr|swr|br|mdr|hr|rbb|funk|deutschen\W+welle|(?:19|20)\d\d))*(?:(?!\?)[\W_])*$",
    # Untertitel von Stephanie Geiges
    r"^[\W_]*untertitel(?:ung)?\W+(?:von\W+)?stephanie\W+geiges[\W_]*$",
    # Copyright WDR 2021; (C) TV GELDERLAND 2021; © BF-WATCH TV 2021 (© is removed by the end-stripping)
    r"^[\W_]*(?:copyright|\(?c\)?)\W+(?:wdr|swr|ndr|zdf|ard|br|mdr|tv\W+gelderland|bf\W*watch\W*tv)(?:\W+(?:19|20)\d\d)?[\W_]*$",
    # BF-WATCH TV 2021
    r"^[\W_]*bf\W*watch\W*tv(?:\W+(?:19|20)\d\d)?[\W_]*$",
    # Sous-titrage Société Radio-Canada; Sous-titrage ST' 501; Sous-titres par SousTitreur.com. 'J'écou...
    r"^[\W_]*sous\W?titr(?:age|es?)(?:\W+(?:par|de|la|société|réalisés?|fait|fr))*\W+(?:radio\W?canada|st\W*501|soustitreur\W*com)[\W_]*$",
    # ❤️ par SousTitreur.com (the emoji is removed by the end-stripping)
    r"^[\W_]*(?:par\W+)?soustitreur\W*com[\W_]*$",
    # Sottotitoli (e revisione) a cura di QTSS
    r"^[\W_]*sottotitoli(?:\W+e\W+revisione)?\W+a\W+cura\W+di\W+qtss[\W_]*$",
    # Napisy by Jacek Makarewicz
    r"^[\W_]*napisy\W+(?:by|przez|wykonał|zrobił|stworzył)\W+jacek\W+makarewicz[\W_]*$",
    # Danske tekster af Nicolai Winther; Tekstet av / Norsk teksting av Nicolai Winther
    r"^[\W_]*(?:danske\W+tekster|norsk\W+teksting|tekster|tekstet|teksting|tekstning)\W+(?:af|av|ved)\W+nicolai\W+winther[\W_]*$",
    # Titulky vytvořil JohnyX
    r"^[\W_]*titulky\W+(?:vytvořil|vytvořila|přeložil|připravil)\W+johny\W?x[\W_]*$",
    # Altyazı M.K.; Altyazı M.; Çeviri ve Altyazı M.K. ('Altyazı mı açayım?' is kept)
    r"^[\W_]*(?:çeviri\W+ve\W+)?altyaz[ıi]\W+m(?:\W*k)?[\W_]*$",
    # 'abone ol' repeated 3 or more times as the whole segment
    r"^[\W_]*(?:abone\W+ol\W*){3,}[\W_]*$",
    # ترجمة نانسي قنقر / ترجمة من صفحة نانسي قنقر
    r"^[\W_]*ترجمة\W+(?:من\W+صفحة\W+)?نانسي\W+قنقر[\W_]*$",
    # ترجمة من صفحة <name> (a translation credit naming a Facebook page)
    r"^[\W_]*ترجمة\W+من\W+صفحة(?:\W+\w+){1,3}[\W_]*$",
    # 자막 제공 및 광고를 포함하고 있습니다, including its looped form. '이 영상은 유료 광고를 포함하고 있습니다' is kept.
    r"^[\W_]*(?:자막\W*제공\W*및\W*)+광고를\W*포함하고\W*있습니다[\W_]*$",
    # 请不吝点赞 订阅 转发 打赏支持明镜与点点栏目 (simplified and traditional), and the bare channel name. '我在看明镜与点点' and '...
    r"^[\W_]*(?:[请請]不吝)?(?:[点點][赞贊讚]\W*)?(?:[订訂][阅閱]\W*)?(?:[转轉][发發]\W*)?(?:打[赏賞]\W*)?(?:支持)?明[镜鏡](?:与|與)[点點]{2}(?:[栏欄]目?)?[\W_]*$",
    # 謝謝觀看 記得訂閱 按讚 分享 打賞支持明鏡(與點點)
    r"^[\W_]*(?:[谢謝]{2}[观觀][看赏賞]\W*)?(?:[记記]得|[请請])?(?:[订訂][阅閱]\W*)?(?:按[赞讚贊]\W*)?(?:分享\W*)?(?:[转轉][发發]\W*)?打[赏賞]支持明[镜鏡](?:[与與](?:[点點]{1,2}(?:[栏欄]目?)?)?)?[\W_]*$",
    # 字幕志愿者 杨茜茜优优独播剧场; 优优独播剧场. '字幕志愿者很多' is kept.
    r"^[\W_]*(?:字幕志[愿願]者\W*\w{0,4}?\W*)?[优優]{2}[独獨]播[剧劇][场場][\W_]*$",
    # 字幕提供者 李宗盛; 字幕by索兰娅. Only these known names: '字幕制作很难' is kept.
    r"^[\W_]*字幕(?:提供者|by|志[愿願]者)\W*(?:李宗盛|索[兰蘭][娅婭]|[杨楊]茜茜)[\W_]*$",
    # MING PAO CANADA | MING PAO TORONTO ('MING PAO reported it first.' is kept)
    r"^[\W_]*ming\W+pao(?:\W+(?:canada|toronto|news))*(?:\W+ming\W+pao(?:\W+(?:canada|toronto))?)*[\W_]*$",
    # English credits with the names actually observed: Subtitles by Steamteamextra; Captions by NicoSu...
    r"^[\W_]*(?:subtitles?|subtitled|subtitling|captions?|captioned|captioning|closed\W+captions?(?:ing)?|transcription|transcribed|transcript|translation|translated)(?:\W+(?:and|&)\W+(?:subtitles?|translation|captions?|transcription))?(?:\W+(?:by|provided\W+by|made\W+by|created\W+by|done\W+by))?\W+(?:the\W+)?(?:steam\W*team\W*extra|nico\W?subs|cotter\W+captioning\W+services|get\W*transcribed\W+com|kris\W*brandhagen\W+com|imperial\W+news\W+network|muhsen|eso(?:\W+(?:translation|translated)\W+by)?|(?:https?\W+|www\W+)+otter\W+ai|casting\W?words|emily\W+beynon)[\W_]*$",
    # www.mooji.org as the whole segment ('Visit www.mooji.org for more.' is kept)
    r"^[\W_]*(?:www\W+)?mooji\W+org[\W_]*$",
)]
MADE_UP_MEDIA = [re.compile(p, re.I) for p in (
    # Thanks for watching! / Thank you (so much) for watching (my video) (until the end) (, please subs...
    r"^[\W_]*(?:(?:so|well|okay|ok|and)\W+)?(?:thanks|thank\W+you)(?:\W+(?:so|very)\W+much)?(?:\W+(?:all|everyone|guys))?\W+for\W+watching(?:\W+(?:my|this|the|our)\W+(?:video|channel|stream|episode))?(?:\W+(?:everyone|everybody|guys|all))?(?:\W+(?:until|till|to)\W+the\W+end)?(?:\W+(?:and\W+)?(?:please\W+|don\W?t\W+forget\W+to\W+|remember\W+to\W+)?(?:like\W+and\W+)?subscribe)?(?:\W+bye(?:\W+bye)?)?(?:\W+(?:and\W+)?(?:i\W*ll\W+)?see\W+you\W+(?:in\W+the\W+next\W+(?:one|video)|next\W+time))?[\W_]*$",
    # Like and subscribe; Subscribe to my channel (a bare 'Subscribe (to the channel)' is said at work too: MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:(?:please|don\W?t\W+forget\W+to|remember\W+to)\W+)?(?:like\W+(?:and|&)\W+subscribe(?:\W+to\W+(?:my|our|the)\W+channel)?|subscribe\W+to\W+my\W+channel)[\W_]*$",
    # This is the end of the video, remember to like and subscribe (the bare 'This is the end of the video' is said of a
    # clip shown in a meeting: MADE_UP_DOUBTFUL)
    r"^[\W_]*this\W+is\W+the\W+end\W+of\W+the\W+video\W+remember\W+to\W+like\W+and\W+subscribe[\W_]*$",
    # Sous-titres par <Name> (dozens of names in the HF dataset, mostly under ht/ln/mg language tags)
    r"^[\W_]*sous\W?titres?\W+par\W+(?-i:[A-ZÀ-Ý])[\w.'-]*(?:\W+(?:et\W+)?(?-i:[A-ZÀ-Ý])[\w.'-]*){0,3}[\W_]*$",
    # ترجمة من قبل <name> ('translation by <name>')
    r"^[\W_]*ترجمة\W+من\W+قبل(?:\W+\w+){1,3}[\W_]*$",
    # Altyazıya teşekkür ederim / teşekkürler ('thanks for the subtitles')
    r"^[\W_]*altyazıya\W+teşekkür(?:\W+ederim|ler)[\W_]*$",
    # Продолжение следует / Продолжение следует... (not asked: 'Продолжение следует?')
    r"^[\W_]*продолжение\W+следует(?:\W+продолжение\W+следует)*(?:(?!\?)[\W_])*$",
    # Спасибо за просмотр / Спасибо за субтитры ('Спасибо за внимание' is said in meetings: MADE_UP_DOUBTFUL)
    r"^[\W_]*спасибо\W+за\W+(?:просмотр(?:\W+(?:этого\W+)?видео)?|субтитры)(?:\W+(?:и\W+)?до\W+новых\W+встреч)?[\W_]*$",
    # Подписывайтесь на мой канал (и ставьте лайки); Подписывайтесь на канал и ставьте лайки (without 'мой' or the
    # likes it is said at work too, 'Подпишись на канал': MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:подписывайтесь|подпишись|подписывайся|не\W+забудьте\W+подписаться)(?:\W+на\W+мой\W+канал(?:\W+и\W+ставьте\W+лайки?)?|(?:\W+на\W+(?:наш\W+)?канал)?(?:\W+(?:и\W+)?(?:ставьте\W+лайки?|жмите\W+(?:на\W+)?колокольчик)){1,2})[\W_]*$",
    # Ставьте лайк(и)
    r"^[\W_]*ставь(?:те)?\W+лайки?[\W_]*$",
    # Смотрите продолжение в следующей / во второй / в 4 части (видео)
    r"^[\W_]*смотрите\W+продолжение\W+во?\W+(?:\w+\W+)?част[иь](?:\W+видео)?[\W_]*$",
    # Субтитры <verb> <1-3 capitalised words> with an unknown name (DimaTorzok and «Симон» are in the a...
    r"^[\W_]*субтитры\W+(?:сделал|сделала|делал|делала|создал|создала|создавал|создавала|добавил|добавила|подогнал|подготовил|подготовила|выполнил|перев[её]л)\W+(?-i:[A-ZА-ЯЁ])[\w.-]*(?:\W+(?-i:[A-ZА-ЯЁ])[\w.-]*){0,2}[\W_]*$",
    # Дякую за перегляд!
    r"^[\W_]*дякую\W+за\W+перегляд(?:\W+(?:і\W+)?до\W+зустрічі)?[\W_]*$",
    # Підписуйтесь на мій канал ('… на (наш) канал' is a work channel too: MADE_UP_DOUBTFUL)
    r"^[\W_]*підписуйтесь\W+на\W+мій\W+канал[\W_]*$",
    # Субтитрувальниця <Name> with a name other than Оля Шор
    r"^[\W_]*субтитрувальни(?:ця|к)\W+(?-i:[А-ЯІЇЄҐ])\w*(?:\W+(?-i:[А-ЯІЇЄҐ])\w*)?[\W_]*$",
    # Vielen Dank fürs / für's Zuschauen; Danke fürs Ansehen; Das war's für heute. Vielen Dank fürs Zus...
    r"^[\W_]*(?:das\W+war\W*s\W+(?:für\W+heute|es)\W+)?(?:vielen\W+)?danke?(?:\W+schön)?\W+f(?:ü|ue)r\W*s?\W+(?:das\W+)?(?:zuschauen|zusehen|ansehen)(?:\W+und\W+bis\W+zum\W+nächsten\W+mal)?(?:\W+tschüss)?[\W_]*$",
    # Abonniere meinen Kanal ('Abonniert den Kanal', 'Bitte abonnieren': MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:abonniere|abonniert)\W+meinen\W+kanal[\W_]*$",
    # SWR 2021; ZDF, 2021 (not asked: 'SWR 2021?')
    r"^[\W_]*(?:swr|wdr|ndr|zdf|br|mdr)\W*(?:19|20)\d\d(?:(?!\?)[\W_])*$",
    # Bedankt voor het kijken
    r"^[\W_]*bedankt\W+voor\W+het\W+kijken[\W_]*$",
    # TV Gelderland 2021 (the copyright-prefixed form is always dropped)
    r"^[\W_]*tv\W+gelderland(?:\W+(?:19|20)\d\d)?[\W_]*$",
    # Merci d'avoir regardé (cette vidéo)
    r"^[\W_]*merci\W+d\W*avoir\W+regardé(?:\W+(?:cette|la)\W+vidéo)?[\W_]*$",
    # Abonnez-vous à ma chaîne; N'oubliez pas de vous abonner à ma chaîne (bare, 'la' or 'notre': MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:abonnez\W*vous|n\W*oubliez\W+pas\W+de\W+vous\W+abonner)\W+à\W+ma\W+chaîne[\W_]*$",
    # ¡Gracias por ver (el vídeo)!
    r"^[\W_]*(?:muchas\W+)?gracias\W+por\W+ver(?:\W+el\W+v[ií]deo)?[\W_]*$",
    # ¡Suscríbete a mi canal!; ¡Suscríbete y dale like! (bare or 'al canal': MADE_UP_DOUBTFUL)
    r"^[\W_]*suscr[ií]bete\W+(?:a\W+mi\W+canal|y\W+dale\W+(?:like|me\W+gusta))[\W_]*$",
    # Grazie per la visione / per aver guardato
    r"^[\W_]*grazie\W+per\W+(?:la\W+visione|aver\W+guardato(?:\W+il\W+video)?)[\W_]*$",
    # Iscriviti al mio canale; Non dimenticare di iscriverti al mio canale (bare or 'al canale': MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:iscriviti|non\W+dimenticare\W+di\W+iscriverti)\W+al\W+mio\W+canale[\W_]*$",
    # Obrigado/Obrigada por assistir
    r"^[\W_]*obrigad[oa]\W+por\W+assistir(?:\W+ao\W+v[ií]deo)?[\W_]*$",
    # Inscreva-se no meu canal ('no canal': MADE_UP_DOUBTFUL)
    r"^[\W_]*inscreva\W*se\W+no\W+meu\W+canal[\W_]*$",
    # nu uitati sa da-ti like si subscribe
    r"^[\W_]*nu\W+uita[tț]i\W+s[aă]\W+(?:da\W*[tț]i|dați)\W+like\W+(?:și|si)\W+subscribe[\W_]*$",
    # Romanian, made up on noise in real recordings (1.16.0; ș and ț are written with a comma below or a cedilla, or
    # left out): Nu uitați să vă abonați la canalul meu; Abonați-vă la canalul meu (bare or 'la canal':
    # MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:nu\W+uita[tțţ]i\W+s[aă]\W+v[aă]\W+abona[tțţ]i|abona[tțţ]i\W*v[aă])\W+la\W+canalul\W+meu[\W_]*$",
    # (Să) vă mulțumim / mulțumesc pentru vizionare; Mulțumim / Mulțumit / Mulțumesc pentru vizionare; Așa o să vă
    # mulțumim pentru vizionare (the 'thanks for watching' of a video)
    r"^[\W_]*(?:a[sșş]a\W+o\W+s[aă]\W+)?(?:(?:s[aă]\W+)?v[aă]\W+mul[tțţ]um(?:im|esc)|mul[tțţ]um(?:im|it|esc))\W+(?:mult\W+|frumos\W+)?pentru\W+vizionare[\W_]*$",
    # Să ne vedem la următoarea (mea) rețetă (a cooking video's outro)
    r"^[\W_]*s[aă]\W+ne\W+vedem\W+la\W+urm[aă]toarea\W+(?:mea\W+)?re[tțţ]e[tțţ][aă][\W_]*$",
    # Nu uitați să dați (un) like, să lăsați un comentariu și să distribuiți (acest material) video
    r"^[\W_]*nu\W+uita[tțţ]i\W+s[aă]\W+(?:da\W*[tțţ]i|da[tțţ]i)\W+(?:un\W+)?like(?:\W+(?:[sșş]i\W+)?(?:s[aă]\W+)?(?:l[aă]sa[tțţ]i\W+un\W+comentariu|distribui[tțţ]i(?:\W+acest\W+(?:material\W+)?video)?|subscribe)){1,3}[\W_]*$",
    # Dziękuję/Dzięki za oglądanie ('za uwagę' is said in meetings: MADE_UP_DOUBTFUL)
    r"^[\W_]*dzi[ęe]k(?:uj[ęe]|i)\W+za\W+(?:oglądanie|obejrzenie)[\W_]*$",
    # Subskrybuj mój kanał (bare or 'nasz kanał': MADE_UP_DOUBTFUL)
    r"^[\W_]*(?:za)?subskrybuj\W+mój\W+kanał[\W_]*$",
    # İzlediğiniz için teşekkür ederim (Python re.I equates İ/i and I/ı, tested)
    r"^[\W_]*izlediğiniz\W+için\W+teşekkür(?:\W+eder(?:im|iz)|ler)[\W_]*$",
    # (Kanalıma) abone olmayı unutmayın
    r"^[\W_]*(?:kanalıma\W+|kanalımıza\W+)?abone\W+olmayı\W+unutmayın[\W_]*$",
    # Bir sonraki videoda görüşmek üzere
    r"^[\W_]*bir\W+sonraki\W+videoda\W+görüşmek\W+üzere[\W_]*$",
    # Ευχαριστώ που παρακολουθήσατε
    r"^[\W_]*ευχαριστώ\W+(?:πολύ\W+)?που\W+παρακολουθήσατε[\W_]*$",
    # ご視聴ありがとうございました/ます; 最後までご視聴いただきありがとうございました
    r"^[\W_]*(?:最後まで)?ご視聴(?:いただき|頂き)?(?:本当に)?ありがとうございま(?:した|す)[\W_]*$",
    # (高評価と)チャンネル登録(を)お願いします
    r"^[\W_]*(?:高評価と)?チャンネル登録(?:を)?(?:よろしく)?お願いします[\W_]*$",
    # (また)次(回)の動画でお会いしましょう
    r"^[\W_]*(?:また)?次(?:回)?の動画でお会いしましょう[\W_]*$",
    # 見てくれてありがとう
    r"^[\W_]*見てくれてありがとう(?:ございました)?[\W_]*$",
    # 시청해(  )주셔서 감사합니다
    r"^[\W_]*시청해\s?주셔서\s?감사합니다[\W_]*$",
    # 구독과 좋아요 부탁드려요; 구독해주세요; 구독과 좋아요는 사랑입니다
    r"^[\W_]*(?:구독과\s?좋아요\s?(?:부탁드려요|부탁드립니다|는\s?사랑입니다)|구독해\s?주세요)[\W_]*$",
    # MBC 뉴스 이덕영/김재경/이재경/김지경입니다; 이 시각 세계였습니다
    r"^[\W_]*(?:mbc\s?뉴스\s?\w{2,4}입니다|이\s?시각\s?세계였습니다)[\W_]*$",
    # 谢谢观看 (欢迎订阅我的频道 / 下集再见); 感谢收看
    r"^[\W_]*(?:谢谢|感谢|謝謝|感謝)(?:大家)?(?:观看|收看|觀看)(?:\W*(?:欢迎|歡迎)?(?:订阅|訂閱)(?:我的)?(?:频道|頻道))?(?:\W*下集再[见見])?[\W_]*$",
    # (请)订阅我的频道
    r"^[\W_]*(?:[请請])?(?:订阅|訂閱)(?:我的)?(?:频道|頻道)[\W_]*$",
    # شكرا(ً) على المشاهدة / للمشاهدة
    r"^[\W_]*شكرا\W*(?:على\W+المشاهدة|للمشاهدة|لكم\W+على\W+المشاهدة)[\W_]*$",
    # اشتركوا في القناة
    r"^[\W_]*(?:اشتركوا|اشترك)\W+في\W+القناة[\W_]*$",
    # תודה שצפיתם / תודה על הצפייה / הירשמו לערוץ
    r"^[\W_]*(?:תודה\W+(?:שצפיתם|על\W+הצפייה)|הירשמו\W+לערוץ)[\W_]*$",
    # (I'll / I can / we'll) see you in the next video / episode (made up 4 times on voice grains in the 1.11.4 harvest;
    # '… in the next one' is the next meeting too: MADE_UP_MEETING)
    r"^[\W_]*(?:(?:and|so|okay|ok|but|well)\W+)?(?:i\W*ll|i\W+will|we\W*ll|i\W+can|we\W+can)?\W*see\W+you\W+(?:all\W+|guys\W+)?in\W+the\W+next\W+(?:video|episode)[\W_]*$",
    # Подпишитесь / Подписаться на мой канал (HF sachaarbonel, tinglongwu; without 'мой': MADE_UP_MEETING)
    r"^[\W_]*(?:подпишитесь|подписаться)\W+на\W+мой\W+канал[\W_]*$",
    # Ставьте лайки и подписывайтесь (на канал) (Lapsus, HF sachaarbonel; the other order is above)
    r"^[\W_]*ставьте\W+лайки?\W+(?:и\W+)?подписывайтесь(?:\W+на\W+(?:мой\W+|наш\W+)?канал)?[\W_]*$",
    # Подпишись на канал, ставь лайк (и жми колокольчик) (HF sachaarbonel)
    r"^[\W_]*подпишись\W+на\W+канал\W+ставь\W+лайк(?:\W+и\W+жми\W+колокольчик)?[\W_]*$",
    # (Всем привет и) добро пожаловать на мой канал; Hello everyone, welcome to my channel; Hallo zusammen und willkommen
    # auf meinem Kanal (HF sachaarbonel, AGH, Sharrnah)
    r"^[\W_]*(?:всем\W+привет\W+и\W+)?добро\W+пожаловать\W+на\W+(?:мой|наш)\W+канал[\W_]*$",
    r"^[\W_]*(?:hello|hi)\W+(?:everyone|everybody|guys)\W+(?:and\W+)?welcome\W+(?:back\W+)?to\W+(?:my|our)\W+channel[\W_]*$",
    r"^[\W_]*welcome\W+(?:back\W+)?to\W+my\W+channel[\W_]*$",
    r"^[\W_]*hallo\W+zusammen\W+und\W+willkommen\W+auf\W+meinem\W+kanal[\W_]*$",
    # Смотрите другие видео; Спасибо, что смотрели; Благодарим за субтитры (HF sachaarbonel, tinglongwu)
    r"^[\W_]*смотрите\W+другие\W+видео[\W_]*$",
    r"^[\W_]*спасибо\W+что\W+(?:смотрели|посмотрели\W+(?:это\W+|наше\W+|мо[её]\W+)?видео)[\W_]*$",
    r"^[\W_]*благодарим\W+за\W+субтитры[\W_]*$",
    # Субтитры подготовлены / сделаны / созданы <1-3 capitalised words>, a credit (Lapsus; bare, or with a lower-case
    # tail such as 'для второго ролика', it is a status said at work: MADE_UP_MEETING)
    r"^[\W_]*субтитры\W+(?:подготовлены|сделаны|созданы)\s+(?-i:[A-ZА-ЯЁ])[\w.-]*(?:\s+(?-i:[A-ZА-ЯЁ])[\w.-]*){0,2}[\W_]*$",
    # Ich hoffe, euch hat das Video gefallen; (Wenn ja, dann) lasst mir einen Daumen da (und abonniert meinen Kanal) (Sharrnah)
    r"^[\W_]*ich\W+hoffe\W+euch\W+hat\W+das\W+video\W+gefallen[\W_]*$",
    r"^[\W_]*(?:wenn\W+ja\W+)?(?:dann\W+)?lasst\W+mir\W+(?:einen\W+)?daumen\W+da(?:\W+und\W+abonniert\W+meinen\W+kanal)?[\W_]*$",
    # Fortsetzung folgt (tinglongwu); Продовження буде (the Ukrainian 'Продолжение следует'); not asked ('…?')
    r"^[\W_]*fortsetzung\W+folgt(?:(?!\?)[\W_])*$",
    r"^[\W_]*(?:wir\W+sehen\W+uns\W+im|bis\W+zum)\W+nächsten\W+video[\W_]*$",
    r"^[\W_]*продовження\W+буде(?:(?!\?)[\W_])*$",
    # Sound captions written without brackets: (Piano) music continues / playing; Bell rings; Birds chirping (discussion
    # 1873); not asked ('Music playing?', 'Phone rings?')
    r"^[\W_]*(?:(?:soft|piano|upbeat|gentle|dramatic)\W+)?music\W+(?:continues|playing|plays|fades)(?:(?!\?)[\W_])*$",
    r"^[\W_]*(?:bell|phone|doorbell)\W+rings(?:(?!\?)[\W_])*$",
    r"^[\W_]*birds?\W+(?:chirp|chirps|chirping|singing)(?:(?!\?)[\W_])*$",
)]
MADE_UP_DOUBTFUL = [re.compile(p, re.I) for p in (
    # I'm not sure what I'm doing here
    r"^[\W_]*i\W*m\W+not\W+sure\W+what\W+i\W*m\W+doing\W+here[\W_]*$",
    # This is the end of the video (also said of a clip shown in a meeting; with the plug after it: MADE_UP_MEDIA)
    r"^[\W_]*this\W+is\W+the\W+end\W+of\W+the\W+video(?:(?!\?)[\W_])*$",
    # Спасибо за внимание
    r"^[\W_]*спасибо\W+за\W+внимание[\W_]*$",
    # Dziękuję/Dzięki za uwagę
    r"^[\W_]*dzi[ęe]k(?:uj[ęe]|i)\W+za\W+uwagę[\W_]*$",
    # Subtitles/Captions/Transcribed by <1-3 capitalised words> (unknown names, Transcribed by Otter.ai; also 'Captions by
    # Friday', 'Transcription by Whisper' in a meeting, so not dropped by its text)
    r"^[\W_]*(?:subtitles?|captions?|closed\W+captions?(?:ing)?|transcribed|transcription)\W+(?:by|provided\W+by|made\W+by)\W+(?:(?-i:[A-Z])[\w.-]*)(?:\W+(?-i:[A-Z])[\w.-]*){0,2}[\W_]*$",
    # Please subscribe; Subscribe (to our/the channel) (a button, a Slack or Teams channel; the plugs are MADE_UP_MEDIA)
    r"^[\W_]*(?:(?:please|don\W?t\W+forget\W+to|remember\W+to)\W+)?(?:like\W+(?:and|&)\W+)?subscribe(?:\W+to\W+(?:my|our|the)\W+channel)?[\W_]*$",
    # Подписывайтесь / Подпишись на (наш) канал; ПОДПИШИСЬ!; Не забудьте подписаться
    r"^[\W_]*(?:подписывайтесь|подпишись|подписывайся|не\W+забудьте\W+подписаться)(?:\W+на\W+(?:мой\W+|наш\W+)?канал)?(?:\W+и\W+ставьте\W+лайки?)?[\W_]*$",
    # Abonniert den / unseren Kanal; Bitte abonnieren
    r"^[\W_]*(?:(?:abonniere|abonniert)\W+(?:meinen|unseren|den)\W+kanal|bitte\W+abonnieren)[\W_]*$",
    # The bare, 'our' and 'the' channel plug in Ukrainian, French, Spanish, Italian, Portuguese, Polish (a work channel
    # too; the 'my channel' forms are MADE_UP_MEDIA)
    r"^[\W_]*підписуйтесь\W+на\W+(?:наш\W+)?канал[\W_]*$",
    r"^[\W_]*(?:abonnez\W*vous|n\W*oubliez\W+pas\W+de\W+vous\W+abonner)(?:\W+à\W+(?:la|notre)\W+chaîne)?[\W_]*$",
    r"^[\W_]*suscr[ií]bete(?:\W+al\W+canal)?[\W_]*$",
    r"^[\W_]*(?:iscriviti|non\W+dimenticare\W+di\W+iscriverti)(?:\W+al\W+canale)?[\W_]*$",
    r"^[\W_]*inscreva\W*se\W+no\W+canal[\W_]*$",
    r"^[\W_]*(?:za)?subskrybuj(?:\W+nasz\W+kanał)?[\W_]*$",
    # Romanian: Nu uitați să vă abonați (la canal); Abonați-vă (la canal) ('la canalul meu': MADE_UP_MEDIA)
    r"^[\W_]*(?:nu\W+uita[tțţ]i\W+s[aă]\W+v[aă]\W+abona[tțţ]i|abona[tțţ]i\W*v[aă])(?:\W+la\W+canal)?[\W_]*$",
)]
# Phrases a meeting says as well, first listed in 1.11.4: dropped like MADE_UP_DOUBTFUL only with a sign that nobody said
# them, but never for coming again: several people on one track say "See you tomorrow." at the end of a call.
MADE_UP_MEETING = [re.compile(p, re.I) for p in (
    # Спасибо за внимание и до новых встреч; До новых встреч (Lapsus, HF sachaarbonel)
    r"^[\W_]*спасибо\W+за\W+внимание\W+и\W+до\W+новых\W+встреч[\W_]*$",
    r"^[\W_]*до\W+новых\W+встреч[\W_]*$",
    r"^[\W_]*(?:дякую\W+за\W+увагу|до\W+зустрічі)[\W_]*$",
    # (Okay,) (I'll) see you next time / soon / later / next week / tomorrow (the 1.11.4 harvest: 'I'll see you next time.')
    r"^[\W_]*(?:(?:okay|ok|so|and|well|alright|all\W+right)\W+)?(?:i\W*ll|we\W*ll|i\W+will)?\W*see\W+you\W+(?:all\W+|guys\W+)?(?:next\W+time|soon|later|next\W+week|tomorrow)[\W_]*$",
    # Bis zum nächsten Mal (a goodbye several people say, like 'Until next time')
    r"^[\W_]*bis\W+zum\W+nächsten\W+mal[\W_]*$",
    # Das war's für heute (Sharrnah)
    r"^[\W_]*das\W+war\W*s\W+für\W+heute[\W_]*$",
    # (So) until next time (, bye for now) (AGH)
    r"^[\W_]*(?:so\W+)?until\W+next\W+time(?:\W+bye(?:\W+for\W+now)?)?[\W_]*$",
    # (I'll) see you in the next one (the next meeting as well as the next video)
    r"^[\W_]*(?:(?:and|so|okay|ok|but|well)\W+)?(?:i\W*ll|i\W+will|we\W*ll|i\W+can|we\W+can)?\W*see\W+you\W+(?:all\W+|guys\W+)?in\W+the\W+next\W+one[\W_]*$",
    # Подпишитесь / Подписаться на (наш) канал (a work channel too)
    r"^[\W_]*(?:подпишитесь|подписаться)\W+на\W+(?:наш\W+)?канал[\W_]*$",
    # Субтитры подготовлены / сделаны / созданы, with nothing after it (a status: 'the subtitles are done')
    r"^[\W_]*субтитры\W+(?:подготовлены|сделаны|созданы)[\W_]*$",
)]
# Short thanks, goodbyes and one-word captions: the commonest lines Whisper makes up on non-speech ('Thank you.' 24.76 %
# of large-v3's, Barański et al. 2025, Table III; turbo: 'Vielen Dank', 'Thank you', 'Musik'), and real replies as often.
MADE_UP_SHORT = [re.compile(p, re.I) for p in (
    r"^[\W_]*(?:thank\W+you|thanks)(?:\W+(?:so|very)\W+much)?(?:\W+(?:all|everyone|guys))?[\W_]*$",
    r"^[\W_]*(?:(?:большое|огромное)\W+)?спасибо(?:\W+(?:большое|огромное|всем))?[\W_]*$",
    r"^[\W_]*всем\W+спасибо[\W_]*$",
    r"^[\W_]*(?:(?:щиро|дуже)\W+)?дякую(?:\W+(?:вам|всім|дуже))?[\W_]*$",
    r"^[\W_]*(?:vielen\W+)?dank(?:e)?(?:\W+(?:schön|sehr))?[\W_]*$",
    r"^[\W_]*(?:muchas\W+)?gracias[\W_]*$",
    r"^[\W_]*(?:muito\W+)?obrigad[oa][\W_]*$",
    r"^[\W_]*merci(?:\W+beaucoup)?[\W_]*$",
    r"^[\W_]*grazie(?:\W+mille)?[\W_]*$",
    # Romanian: (Să) (vă) mulțumim / mulțumesc (frumos / mult); Mersi (mult / frumos)
    r"^[\W_]*(?:(?:s[aă]\W+)?v[aă]\W+)?mul[tțţ]um(?:im|esc)(?:\W+(?:frumos|mult|foarte\W+mult))?[\W_]*$",
    r"^[\W_]*mersi(?:\W+(?:mult|frumos))?[\W_]*$",
    r"^[\W_]*(?:bye|bye\W+bye|tschüss|(?:всем\W+)?пока|пока\W+пока|до\W+свидания|до\W+побачення|бувайте|la\W+revedere)[\W_]*$",
    r"^[\W_]*(?:музыка|musik|music)[\W_]*$",
)]
# A whole line of sound captions in brackets or asterisks: [Music], [APPLAUSE], (Musik), * Musik *, *Klopfen*, ♪♪, ♪ Musik ♪
# (discussion 1873; marmalade). Whisper does not write speech inside brackets; it does write sung words between ♪, so
# between ♪ only one word counts, or two when one is a music word ('♪ Sanfte Musik ♪'): '♪ Happy birthday ♪' and
# '♪ Happy birthday to you ♪' are a team singing on a call.
_W = r"[^\s\[\]()*♪]+"
_MUSIC = r"(?i:music|musik|музыка|musique|m[uú]sica)"
MADE_UP_CAPTION = re.compile(r"^\s*(?:(?:[\[(*]\s*[^\[\]()*♪]{1,40}?\s*[\])*]|♪\s*(?:" + _MUSIC + r"\s+" + _W + r"|" + _W + r"\s+"
                             + _MUSIC + r"|" + _W + r")?\s*♪)\s*)+$"
                             r"|^\s*[♪♫¶]+\s*$")
# A line timed this far past the end of its audio: Whisper timed words in the zero padding. Lines made up on noise end at
# the end of Whisper's 30 s window (5.8-29 s past the audio in the 1.11.4 harvest and noise runs); real words of a
# 1-1.4 s chunk can end at a round second after it (up to 1.62 s past the audio measured: 'барсук' on a 1.37 s chunk).
OVERHANG_S = 5.0
# A line this short or shorter (end - t, with an end given) has no duration: Whisper put two equal time stamps around
# it. In ten real recordings (1.16.0) all 10 such lines were made up (lone symbols, stray words); a spoken word takes
# longer.
NO_DURATION_S = 0.05
# A decode loop: the same 1 to LOOP_WORDS words LOOP_TIMES times or more in a row is cut to LOOP_KEEP copies and " …".
# In those recordings 7 lines had such a run: 4 made up, 1 a chant really sung in a video (it keeps its 3 copies), 2
# unsure. "No, no, no, no" (4 times) is real speech and stays.
LOOP_TIMES = 8
LOOP_KEEP = 3
LOOP_WORDS = 4
# What the speech detector heard under a line just decoded (1.17.0, _hear): _sp, Silero's highest speech probability per
# 32 ms frame from SPEECH_MARGIN_S before the line to SPEECH_MARGIN_S after it (Whisper's times can be off by a little);
# _db, the line's level against the median level of its chunk's speech frames (probability 0.5 or more). Under
# NO_SPEECH_P Silero hears no speech (its own end-of-speech threshold, faster-whisper's 0.5 - 0.15). In ten real
# recordings (1.16.0) a short thanks on a microphone track with no speech heard was made up 17 times of 17, and a line
# QUIET_DB or more under the speech with no speech heard 4 times of 5 (1 unsure). That audit measured the level against
# the whole track's speech; a chunk being decoded knows only its own. No speech heard alone is no sign: 7 real lines
# there were quiet speech or a quiet TV. A line whose window is cut off by its chunk's start or end gets no verdict:
# Silero starts each chunk afresh, and a window cut short can miss the speech under a line whose times are off. Run
# over those recordings in fixed 30 s tiles, the two rules marked 11 more lines, only 5 of them made up; in 30 s windows
# centred on each line they marked 6, all made up.
NO_SPEECH_P = 0.35
SPEECH_MARGIN_S = 0.5
QUIET_DB = -20.0
# A full-window line: FULL_WINDOW_WORDS words or fewer spanning FULL_WINDOW_S or more of Whisper's 30 s window. In those
# recordings all 12 were made up, and two of them stood over 30 s of the other side's clear speech: decode_chunk decodes
# such a chunk again in pieces (_decode_again).
FULL_WINDOW_S = 29.5
FULL_WINDOW_WORDS = 20
FULL_WINDOW = "a full-window line a retry in pieces gave again"
# The retry's lines stand only when Whisper was sure enough of them: their mean log-probability (lines not marked made
# up) is RETRY_LOGPROB or more, Whisper's own threshold for a failed decode (logprob_threshold in openai/whisper,
# log_prob_threshold in faster-whisper). In those recordings the two retries that gave back the other side's speech
# had means of -0.48 and -0.28; the one over speech in a language not on the list gave garbled lines at -2.14 (-1.81
# with the listed languages only). Under it the full-window line stays marked made up and a note says the speech was
# not recognised.
RETRY_LOGPROB = -1.0
FULL_WINDOW_UNSURE = "a full-window line over speech a retry in pieces did not recognise"
# A piece decoded on its own (the retry's, or decode_chunk's adaptive re-cut's) has no retry left: a full-window line
# from it is made up, and it does not count for the retry's mean. A piece is shorter than its chunk, so such a line is
# timed into Whisper's padding past the piece's audio. Re-checked on those recordings, a retry's piece of 3.1 s once
# (in 12 retries of that chunk) gave 19 words timed over 30 s, at -0.39 among garbled lines.
FULL_WINDOW_PIECE = "a full-window line from a piece, timed past the piece's audio"
# Signs that Whisper may have made a line up (1.20.0, mark_doubt): shown, never a reason to leave a line out. A line
# whose signs weigh DOUBT_STRENGTH or more is doubtful: the window greys it, the text files mark it "[doubtful: …]"
# after the speaker (fmt). Signs and weights come from an audit of ten real recordings, judged from the text alone
# (without listening) and made before 1.16.0's filters; bad = made up, misheard or in the wrong language, out of the
# lines judged bad or real: no-speech 30 of 37 (the 7 real: quiet speech, a quiet TV scene), fast 8 of 8, quiet 5 of 6,
# repeated 79 of 158 (the real ones a video's catchphrases), copy 19 of 50, loop 10 of 29 ("No, no, no, no" is real),
# no-speech-audible 40 of 99, quick 16 of 57, lang-island 44 of 52. Lines weighing 3 or more were bad 49 times and
# real 27 times (39 unsure); lines weighing 2, bad 83 times and real 99: so a weight of 2 is not enough to grey a line.
# The audit heard each track as a whole; mt.py hears a chunk at a time (_hear), and 1.16.0 to 1.19.0 already leave out
# many of the lines those numbers count, so on new transcripts the shares are not known.
DOUBT_WEIGHTS = {"no-speech": 3, "loop": 2, "fast": 2, "copy": 2, "repeated": 2, "quiet": 1, "no-speech-audible": 1,
                 "quick": 1, "copy-short": 1, "repeated-short": 1, "lang-island": 1, "past-audio": 1}
DOUBT_STRENGTH = 3
# What the speech detector heard under a line just decoded (screen_made_up puts them, from _sp and _db): kept as they
# are, since a checkpoint's lines no longer have what they came from.
AUDIO_SIGNS = ("no-speech", "no-speech-audible", "quiet")
AUDIBLE_DB = -10.0          # no speech heard under a line this close to the chunk's speech level: something is audible
QUIET_SIGN_DB = -25.0       # quiet: the line 25 dB or more under its chunk's speech level
FAST_LPS = 30.0             # fast: more than 30 letters a second (Han, kana and Hangul count 2.5), quick: more than 20
QUICK_LPS = 20.0
SPEED_MIN_S = 0.3           # a shorter line has no speed: its times are rounded to 0.1 s
COPY_S = 10.0               # copy: the same text as the line before it on the track, at most 10 s later
REPEAT_S = 600.0            # repeated: the same text REPEAT_TIMES times or more on the track within 10 minutes
REPEAT_TIMES = 3


def _has_word(text):
    """Whether the text holds a letter or a digit (Python's \\w without '_', after NFKC): a line of punctuation, symbols
    or a lone combining mark ('!', "'", '%', '?????', '\u0301') is nothing anybody said."""
    return re.search(r"[^\W_]", unicodedata.normalize("NFKC", text)) is not None


def _no_duration(line):
    """Whether the line has an end and lasts NO_DURATION_S or less (`end` missing or 0 is not known, as elsewhere)."""
    end = line.get("end")
    return bool(end) and end - line["t"] <= NO_DURATION_S


def _word_key(word):
    """A word as loops compare it (_cut_loops, _looped): its letters and digits, case folded (NFKC, str.casefold,
    Python's \\w without '_'); '' for a word with none."""
    return "".join(re.findall(r"[^\W_]", unicodedata.normalize("NFKC", word).casefold()))


def _cut_loops(text):
    """The text with every decode loop (LOOP_TIMES or more copies in a row of the same 1 to LOOP_WORDS words) cut to
    LOOP_KEEP copies and a word "…"; the text itself when there is none. Words are split at white space (str.split) and
    compared by their letters and digits, case folded (NFKC, str.casefold, Python's \\w): "God, God. god" are three
    copies of one word; a word with no letter or digit never starts a copy. A cut line's words are joined by one space.
    Cutting again changes nothing ("…" has no letter, so the copies before it stay at LOOP_KEEP)."""
    words = text.split()
    keys = [_word_key(w) for w in words]
    out, i, cut = [], 0, False
    while i < len(words):
        for n in range(1, LOOP_WORDS + 1):
            gram = keys[i:i + n]
            if len(gram) < n or not all(gram):
                continue
            k = 1
            while keys[i + k * n:i + (k + 1) * n] == gram:
                k += 1
            if k >= LOOP_TIMES:
                out += words[i:i + n * LOOP_KEEP] + ["…"]
                i += n * k
                cut = True
                break
        else:
            out.append(words[i])
            i += 1
    return " ".join(out) if cut else text


def _full_window(line):
    """Whether the line is a full-window line (FULL_WINDOW_S or more long, FULL_WINDOW_WORDS words or fewer)."""
    end = line.get("end")
    return bool(end) and end - line["t"] >= FULL_WINDOW_S and len(line.get("text", "").split()) <= FULL_WINDOW_WORDS


def _mark_full_window(lines, why):
    """The lines, each full-window line among them not marked made up yet now marked `why`."""
    for line in lines:
        if "text" in line and _full_window(line) and not line.get("made_up"):
            line["made_up"] = why
    return lines


def _made_up_kind(sentence):
    """'always', 'media', 'doubtful', 'meeting', 'short' or None for one sentence (NFKC, spaces collapsed)."""
    plain = re.sub(r"\s+", " ", unicodedata.normalize("NFKC", sentence)).strip()
    if not plain:
        return None
    if MADE_UP_CAPTION.match(plain) or any(p.match(plain) for p in MADE_UP_ALWAYS):
        return "always"
    # A question is never a video's phrase ('Thanks for watching?', 'Субтитры сделал Иван?': asked in a meeting)
    asked = "?" in re.search(r"[\W_]*$", plain).group()
    if not asked and any(p.match(plain) for p in MADE_UP_MEDIA):
        return "media"
    if any(p.match(plain) for p in MADE_UP_DOUBTFUL):
        return "doubtful"
    if any(p.match(plain) for p in MADE_UP_MEETING):
        return "meeting"
    if any(p.match(plain) for p in MADE_UP_SHORT):
        return "short"
    return None


def _sentences(text):
    """A line's sentences: cut after . ! ? … followed by a space (and after 。！？), not after an initial ("А. Синецкая")."""
    parts, start = [], 0
    for m in re.finditer(r"[.!?…]+\s+|[。！？]+", text):
        if text[m.start()] == "." and re.search(r"(?:^|\s)\w$", text[start:m.start()]):
            continue                                   # a single letter and a dot: an initial, not a sentence end
        parts.append(text[start:m.end()].strip())
        start = m.end()
    if text[start:].strip():
        parts.append(text[start:].strip())
    return [p for p in parts if p]


def _sentence_kinds(text):
    """The kinds of a line's sentences; the last two count as one credit when joined they are one ("Untertitelung. BR
    2018", which _sentences cuts in two)."""
    parts = _sentences(text)
    kinds = [_made_up_kind(s) for s in parts] or [None]
    if len(parts) >= 2 and _made_up_kind(" ".join(parts[-2:])) == "always":
        kinds[-2:] = ["always", "always"]
    return kinds


def _stretched(line):
    """Whether a line lasts at least 5 s and 2.5 times as long as its words take to say (about 12 letters a second;
    5 characters a second for Han, Kana and Hangul): a short phrase Whisper spread over near-silence. Not 3 s: on a
    1-1.4 s chunk Whisper ends real words at a round 2 or 3 s after their start ('\u0431\u0430\u0440\u0441\u0443\u043a' at 1.1-4.1 s, 1.11.4); the
    outros it made up on noise lasted about 30 s."""
    seconds = (line.get("end") or line["t"]) - line["t"]
    text = line.get("text", "")
    wide = len(re.findall(r"[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]", text))
    letters = len(re.findall(r"\w", text)) - wide
    return seconds >= 5.0 and seconds >= 2.5 * (letters / 12 + wide / 5)


def _overhangs(line, audio_end):
    """Whether Whisper timed the line OVERHANG_S or more past the end of its chunk's audio, into the padding: words where
    there was no sound (see OVERHANG_S)."""
    return audio_end is not None and (line.get("end") or line["t"]) - audio_end >= OVERHANG_S


def _failed(line):
    """Whether the line's decode still failed Whisper's own thresholds (average log-probability -1.0, compression ratio
    2.4) after the temperature fallback: the engine kept a result it had rejected. Only lines just decoded carry these
    values (_lp, _temp, _cr: segment_lines), never a line read from a checkpoint."""
    if (line.get("_temp") or 0.0) <= 0:
        return False
    return (line.get("_lp") is not None and line["_lp"] < -1.0) or (line.get("_cr") or 0.0) > 2.4


def made_up(line, alone=True, audio_end=None, context="media", mic=False):
    """Why a spoken line is one Whisper made up on noise, or None. alone: it is the only spoken line of its chunk;
    audio_end: where the audio of its chunk (or piece) ends, in seconds (None: not known, as for a checkpoint's lines);
    context: "recording" (a recording or a call: a video's outro or channel plug is dropped by its text) or "media" (an
    imported file, which may be such a video: only with a sign that nobody said it). A meeting's outro and a short thanks
    are never dropped by their text alone. In every context a line without a letter or digit (_has_word) and a line
    without duration (_no_duration) are made up. In a recording or a call, where the speech detector heard no speech
    under a line just decoded (_sp under NO_SPEECH_P, see _hear), a short thanks on the microphone track (mic: a
    recording's audio.wav or a call's microphone, never the computer's sound) is made up, and so is any line QUIET_DB
    or more under its chunk's speech (_db)."""
    outro = ("media", "doubtful", "meeting")
    text = line.get("text") or ""
    kinds = _sentence_kinds(text)
    whole = _made_up_kind(text)
    if whole == "always" or (all(k in ("always", "media") for k in kinds) and "always" in kinds):
        return "a subtitle credit"
    if not _has_word(text):
        return "no letter or digit"
    if _no_duration(line):
        return "no duration"
    media = whole == "media" or all(k == "media" for k in kinds)
    if context == "recording" and media:
        return "a video's outro or channel plug"
    over, stretched = _overhangs(line, audio_end), alone and _stretched(line)
    if media and (stretched or over):
        return "an outro over near-silence"
    if media and _failed(line):
        return "a video's phrase Whisper itself rejected"
    # A meeting's outro ("Спасибо за внимание") that was mumbled is still said: a failed decode is no sign for it
    if (whole in outro or all(k in outro for k in kinds)) and (stretched or over):
        return "an outro over near-silence"
    short = whole == "short" or (all(k in ("short", *outro) for k in kinds) and "short" in kinds)
    if short and alone and over:
        return "thanks over near-silence"
    heard = line.get("_sp")
    if context == "recording" and heard is not None and heard < NO_SPEECH_P:
        if short and mic:
            return "thanks where no speech is heard"
        if line.get("_db") is not None and line["_db"] <= QUIET_DB:
            return "words where no speech is heard, far under the speech"
    return None


def _trim_credits(text, over=False, recording=False):
    """A real line without the credit sentences Whisper put before or after it ("Доклад окончен. Субтитры сделал …").
    over: the line runs past the end of its audio, so an outro sentence at its end comes off too. recording: a
    recording or a call, where a video's phrase at its end comes off without that sign (as a whole line of one is
    dropped by its text there); a meeting's outro and a short thanks still need it."""
    parts = _sentences(text)
    while len(parts) > 1:
        last = _made_up_kind(parts[-1])
        if last == "always":
            parts.pop()
        elif len(parts) > 2 and _made_up_kind(" ".join(parts[-2:])) == "always":
            del parts[-2:]                             # a credit cut in two ("Untertitelung." + "BR 2018", itself a video's tag)
        elif (over and last in ("media", "doubtful", "meeting")) or (recording and last == "media"):
            parts.pop()
        else:
            break
    while len(parts) > 1 and _made_up_kind(parts[0]) == "always":
        parts.pop(0)
    return " ".join(parts) if parts else text


def screen_made_up(lines, audio_end=None, context="media", mic=False):
    """The lines of one chunk (or piece), with those Whisper made up on noise marked (`made_up`: why), credit
    sentences trimmed off the ends of real ones and decode loops cut (_cut_loops). The marked lines are kept in the
    checkpoint (they are counted at the end) but never shown, translated or written. audio_end: where the chunk's audio
    ends, in seconds (decode_chunk passes it; see made_up); mic: a microphone track (see made_up). A line kept gets the
    signs of doubt in what the speech detector heard under it (_audio_signs, in `doubt`; mark_doubt adds the others).
    The values only a fresh decode has (_lp, _temp, _cr, _sp, _db) are removed. Running it again on the same lines
    changes nothing."""
    spoken = [l for l in lines if "text" in l]
    for line in spoken:
        if line.get("made_up"):
            continue
        why = made_up(line, alone=len(spoken) == 1, audio_end=audio_end, context=context, mic=mic)
        if not why:
            trimmed = _cut_loops(_trim_credits(line["text"], _overhangs(line, audio_end), context == "recording"))
            if trimmed != line["text"]:                # what is left is screened too ('Спасибо.' timed 28 s past its audio)
                line["text"] = trimmed
                why = made_up(line, alone=len(spoken) == 1, audio_end=audio_end, context=context, mic=mic)
        if why:
            line["made_up"] = why
        elif "_sp" in line or "_db" in line:           # heard just now: the detector's signs replace any earlier ones
            signs = _audio_signs(line) + [s for s in line.get("doubt", ()) if s not in AUDIO_SIGNS]
            if signs:
                line["doubt"] = signs
            else:
                line.pop("doubt", None)
    for line in lines:
        for key in ("_lp", "_temp", "_cr", "_sp", "_db"):
            line.pop(key, None)
    return lines


def without_made_up(lines):
    return [l for l in lines if not l.get("made_up")]


def outro_key(line):
    """What makes two outros the same, for counting them (case, punctuation and spacing aside)."""
    return re.sub(r"\W+", " ", unicodedata.normalize("NFKC", line["text"]).casefold()).strip()


def is_outro(line):
    """An outro or a video's phrase, which a real meeting or video says once, not again and again (a short thanks is
    not one: three real "Thank you." on one track are normal)."""
    return "text" in line and _made_up_kind(line["text"]) in ("doubtful", "media")


REPEATED = "an outro said again and again"


def drop_repeated_outros(lines, times=3, left_out=()):
    """The track's lines without the outros that come `times` times or more (Whisper's "Продолжение следует" every 30 s
    on noise, openai/whisper discussion 1873; a real video says its outro once), and how many were left out.
    left_out: the made-up lines already taken out of `lines` (an outro spread over near-silence); they count toward the
    `times` but are not counted again among those left out."""
    counts = collections.Counter(outro_key(l) for l in [*lines, *left_out] if is_outro(l))
    repeated = {k for k, n in counts.items() if n >= times}
    kept = [l for l in lines if not (is_outro(l) and outro_key(l) in repeated)]
    return kept, len(lines) - len(kept)


def mark_repeated_outros(track, lines, times=3):
    """drop_repeated_outros while recording, for one live track and the lines of its latest chunk: the outros are counted
    by outro_key (the hidden ones too, as left_out is at the end); the copy that reaches `times` and every one after it
    are marked made up, and so are the earlier copies not yet marked. Returns whether a copy shown in an earlier chunk
    was marked: the window is then sent its lines again (LiveWorker.resend); copies earlier in these same lines were
    never shown, so marking them needs no resend. The earlier chunks' copies were written to the checkpoint unmarked:
    LiveTrack.decode writes those chunks again with the mark, so the final pass neither shows nor sends them."""
    state = vars(track)                                # made on first use (a track built without __init__, as in a test)
    counts = state.setdefault("outro_count", collections.Counter())
    shown = state.setdefault("shown_outros", collections.defaultdict(list))
    here = {id(line) for line in lines}                # this chunk's lines: not on screen yet
    withdrawn = False
    for line in lines:
        if not is_outro(line):
            continue
        k = outro_key(line)
        counts[k] += 1
        if counts[k] >= times:
            if not line.get("made_up"):
                line["made_up"] = REPEATED
            for earlier in shown.pop(k, []):
                earlier["made_up"] = REPEATED
                withdrawn = withdrawn or id(earlier) not in here
        elif not line.get("made_up"):
            shown[k].append(line)
    return withdrawn


def made_up_note(count, position=None):
    return (f"{count} line{'s' if count != 1 else ''} that Whisper makes up on noise (subtitle credits, outros said again and "
            f"again) {'was' if count == 1 else 'were'} left out" + (f" on track {position[0]}" if position else ""))


def _audio_signs(line):
    """The signs of doubt in what the speech detector heard under a line just decoded (_sp, _db: _hear): no-speech when
    it heard no speech (_sp under NO_SPEECH_P), no-speech-audible instead when the line is within AUDIBLE_DB of its
    chunk's speech level (something is audible there: a far voice, music, a TV), quiet when it is QUIET_SIGN_DB or more
    under it."""
    heard, level = line.get("_sp"), line.get("_db")
    signs = []
    if heard is not None and heard < NO_SPEECH_P:
        signs.append("no-speech-audible" if level is not None and level > AUDIBLE_DB else "no-speech")
    if level is not None and level <= QUIET_SIGN_DB:
        signs.append("quiet")
    return signs


def _letters(text):
    """The letters of a text, for its speed: Han, kana and Hangul count 2.5 (one is a syllable or more; such a text has
    a half to a third of the characters of its English translation). A letter is what str.isalpha takes."""
    n = 0.0
    for ch in text:
        if ch.isalpha():
            n += 2.5 if "\u3040" <= ch <= "\u30ff" or "\u3400" <= ch <= "\u9fff" or "\uac00" <= ch <= "\ud7af" else 1.0
    return n


def _looped(text):
    """Whether the text holds a loop: one word 4 times, or a phrase of 2 to LOOP_WORDS words 3 times, back to back, or a
    loop _cut_loops already cut (LOOP_KEEP copies of one word before its "…"). Words are compared as _cut_loops
    compares them (_word_key); a word without a letter or digit is passed over. "Да, да, да" is no loop; "No, no, no,
    no" is one, and often real: a sign, not proof."""
    keys = []
    for word in text.split():
        key = _word_key(word)
        if key or word == "…":
            keys.append(key or None)                  # None: the end of a cut loop
    for n, times in ((1, 4), *((n, 3) for n in range(2, LOOP_WORDS + 1))):
        for s in range(len(keys) - n + 1):
            unit = keys[s:s + n]
            if None in unit:
                continue
            k = 1
            while keys[s + k * n:s + (k + 1) * n] == unit:
                k += 1
            if k >= times or (n == 1 and k >= LOOP_KEEP and keys[s + k:s + k + 1] == [None]):
                return True
    return False


def mark_doubt(lines, audio_end=None, since=None):
    """Puts the signs of doubt on the spoken lines of one track (a call's side; a recording's whole track, whoever
    speaks) not marked made up, taken in time order: `doubt`, the signs, strongest first (DOUBT_WEIGHTS, then their
    order there; no key without one), and `doubtful`: true when they weigh DOUBT_STRENGTH or more (no key otherwise).
    The speech detector's signs (AUDIO_SIGNS, put by screen_made_up) stay as they are; the others are worked out again
    each time: loop (_looped), fast and quick (letters a second, _letters, over FAST_LPS or QUICK_LPS, for a line of
    SPEED_MIN_S or more), copy (the same text, outro_key, of 2 words or more as the line before it, at most COPY_S
    later; copy-short: fewer than 3 different words), repeated (the same text of 3 words or more REPEAT_TIMES times
    within REPEAT_S: every copy in such a run; repeated-short: fewer than 3 different words), lang-island (decoded again
    in the track's main language: redo_islands' `island`) and past-audio (it starts at or after audio_end; without
    audio_end such a sign stays as it is). since: the newest chunk's first time; only the lines from since - REPEAT_S on
    can change then (a line further back has no new neighbour), and only those from since - 2 * REPEAT_S on are read.
    Returns the lines whose marks changed, in time order."""
    spoken = sorted((l for l in lines if "text" in l and not l.get("made_up")), key=lambda l: l["t"])
    if since is not None:
        spoken = [l for l in spoken if l["t"] >= since - 2 * REPEAT_S]
    signs = {id(l): [s for s in l.get("doubt", ()) if s in AUDIO_SIGNS or (s == "past-audio" and audio_end is None)]
             for l in spoken}
    keys = {id(l): outro_key(l) for l in spoken}
    for line in spoken:
        own = signs[id(line)]
        if _looped(line["text"]):
            own.append("loop")
        seconds = (line.get("end") or line["t"]) - line["t"]
        speed = _letters(line["text"]) / seconds if seconds >= SPEED_MIN_S else 0.0
        if speed > FAST_LPS:
            own.append("fast")
        elif speed > QUICK_LPS:
            own.append("quick")
        if "island" in line:
            own.append("lang-island")
        if audio_end is not None and line["t"] >= audio_end:
            own.append("past-audio")
    for before, line in zip(spoken, spoken[1:]):
        words = keys[id(line)].split()
        if len(words) >= 2 and keys[id(line)] == keys[id(before)] and line["t"] - before["t"] <= COPY_S:
            signs[id(line)].append("copy" if len(set(words)) >= 3 else "copy-short")
    runs = collections.defaultdict(list)
    for line in spoken:
        words = keys[id(line)].split()
        if len(words) < 3:
            continue
        run = runs[keys[id(line)]] = [l for l in runs[keys[id(line)]] if line["t"] - l["t"] <= REPEAT_S] + [line]
        if len(run) >= REPEAT_TIMES:
            sign = "repeated" if len(set(words)) >= 3 else "repeated-short"
            for l in run:
                if sign not in signs[id(l)]:
                    signs[id(l)].append(sign)
    order = list(DOUBT_WEIGHTS)
    changed = []
    for line in spoken:
        if since is not None and line["t"] < since - REPEAT_S:
            continue
        got = sorted(set(signs[id(line)]), key=lambda s: (-DOUBT_WEIGHTS[s], order.index(s)))
        doubtful = sum(DOUBT_WEIGHTS[s] for s in got) >= DOUBT_STRENGTH
        if got != line.get("doubt", []) or doubtful != bool(line.get("doubtful")):
            changed.append(line)
        if got:
            line["doubt"] = got
        else:
            line.pop("doubt", None)
        if doubtful:
            line["doubtful"] = True
        else:
            line.pop("doubtful", None)
    return changed


def doubt_note(count, position=None):
    """The note on the lines mark_doubt marked doubtful."""
    it = "it" if count == 1 else "them"
    return (f"{count} line{'s' if count != 1 else ''}" + (f" on track {position[0]}" if position else "")
            + f" marked doubtful: Whisper may have made {it} up (the mark names the signs); kept, check {it} against the audio")


def segment_lines(segs, a, lang, conf, guess, speaker):
    """The lines of decoded segments that start at sample a. What the engine reported of each decode (log-probability,
    temperature, compression ratio) goes along as _lp, _temp, _cr for screen_made_up, which removes them."""
    new = []
    for s in segs:
        if s["text"].strip():
            line = {"t": round(a / RATE + s["start"], 1), "end": round(a / RATE + s["end"], 1), "lang": lang, "conf": conf,
                    "text": s["text"].strip()}
            if guess:
                line["guess"] = True
            if speaker:
                line["speaker"] = speaker
            for key, signal in (("logprob", "_lp"), ("temp", "_temp"), ("cr", "_cr")):
                if s.get(key) is not None:
                    line[signal] = s[key]
            new.append(line)
    return new


def _main_language(lines):
    """The language most of these lines are in (for @@STAT chunk), or None."""
    counts = collections.Counter(l.get("lang") for l in lines if l.get("lang"))
    return counts.most_common(1)[0][0] if counts else None


def _add_signals(stats, lines):
    """What the engine reported of each decode (_lp, _temp, _cr), gathered for @@STAT chunk before screen_made_up removes
    it from the lines; nothing of it stays on a line."""
    if stats is None:
        return
    for line in lines:
        for key in ("_lp", "_temp", "_cr"):
            if line.get(key) is not None:
                stats.setdefault(key, []).append(float(line[key]))


def _finish_signals(stats):
    if stats is None:
        return
    lp, temp, cr = stats.pop("_lp", None), stats.pop("_temp", None), stats.pop("_cr", None)
    if lp:
        stats["lp"] = sum(lp) / len(lp)
    if temp:
        stats["temp"] = max(temp)
    if cr:
        stats["cr"] = max(cr)


_VAD = {}                                              # faster-whisper's get_vad_model -> probability function or None


def _speech_probability():
    """Silero's speech probability per 512-sample frame, as a function of a 1-D float32 array whose length is a multiple
    of 512 (faster-whisper's own model: 1.2 takes the array as it is, 1.1 as one row of a batch), or None when it cannot
    be loaded: lines then get no speech detector's verdict (_hear) and are screened without it, with one warning."""
    try:
        from faster_whisper.vad import get_vad_model
    except Exception:
        return None
    if get_vad_model not in _VAD:
        import numpy as np

        _VAD[get_vad_model] = None
        try:
            model = get_vad_model()
            probe = np.zeros(512 * 4, dtype="float32")
            for shape in ((-1,), (1, -1)):
                try:
                    got = np.asarray(model(probe.reshape(shape))).reshape(-1)
                except (AssertionError, ValueError):
                    continue
                if len(got) == 4:
                    _VAD[get_vad_model] = lambda x, shape=shape: \
                        np.asarray(model(x.reshape(shape)), dtype="float32").reshape(-1)
                    break
            else:
                raise RuntimeError("its speech detector has an interface this program does not know")
        except Exception as e:
            print(f"warning: the speech detector's probabilities are not available ({type(e).__name__}: {e}); "
                  "lines are screened without them", file=sys.stderr)
    return _VAD[get_vad_model]


def speech_frames(chunk, probabilities=True):
    """Per 512-sample frame (32 ms) of a chunk: Silero's speech probability (None without the speech detector, or when
    not asked for) and the level in dBFS, as numpy arrays."""
    import numpy as np

    x = np.asarray(chunk, dtype="float32").reshape(-1)
    x = np.pad(x, (0, (-len(x)) % 512))
    frames = x.reshape(-1, 512)
    db = 20 * np.log10(np.sqrt((frames ** 2).mean(axis=1)) + 1e-9) if len(frames) else np.zeros(0)
    model = _speech_probability() if probabilities and len(frames) else None
    prob = None
    if model is not None:
        try:
            prob = model(x)[:len(frames)]
        except Exception as e:                         # a line without a verdict is screened as before
            print(f"warning: the speech detector failed on a chunk ({type(e).__name__}: {e})", file=sys.stderr)
    return prob, db


def _hear(lines, frames, start):
    """Puts the speech detector's verdict on the lines just decoded from a chunk starting at sample `start`, whose
    frames are `frames` (speech_frames; None: nothing is put): _sp, the highest speech probability from SPEECH_MARGIN_S
    before the line to SPEECH_MARGIN_S after its end (at least 0.3 s after its start), and _db, the line's level (the
    energy mean of its frames) against the median level of the chunk's frames of probability 0.5 or more. A line whose
    window starts before the chunk or ends after it gets neither: the window is cut short where Silero has just started.
    screen_made_up uses them (made_up) and removes them."""
    import numpy as np

    prob, db = frames if frames is not None else (None, None)
    if prob is None or not len(prob):
        return lines
    speech = np.sort(db[:len(prob)][prob >= 0.5])
    reference = float(speech[len(speech) // 2]) if len(speech) else None
    step = 512 / RATE
    length = len(prob) * step
    for line in lines:
        if "text" not in line:
            continue
        t0 = line["t"] - start / RATE
        t1 = max(line.get("end") or line["t"], line["t"] + 0.3) - start / RATE
        if t0 - SPEECH_MARGIN_S < 0 or t1 + SPEECH_MARGIN_S > length:
            continue                                   # cut off by the chunk's start or end: no verdict
        i, j = max(0, int((t0 - SPEECH_MARGIN_S) / step)), min(len(prob), int(np.ceil((t1 + SPEECH_MARGIN_S) / step)))
        if j > i:
            line["_sp"] = float(prob[i:j].max())
        i, j = max(0, int(t0 / step)), min(len(db), int(np.ceil(t1 / step)))
        if reference is not None and j > i:
            line["_db"] = float(10 * np.log10(np.mean(10 ** (db[i:j] / 10)) + 1e-18)) - reference
    return lines


def _quietest_cut(chunk, frames):
    """Where to cut a chunk in two, in samples: at the quietest 32 ms frame of its middle third."""
    import numpy as np

    db = frames[1] if frames is not None else speech_frames(chunk, probabilities=False)[1]
    lo, hi = len(db) // 3, max(len(db) // 3 + 1, 2 * len(db) // 3)
    cut = (lo + int(np.argmin(db[lo:hi]))) * 512 if len(db) else len(chunk) // 2
    return min(max(cut, 1), max(len(chunk) - 1, 1))


def _decode_again(engine, chunk, a, allowed, forced, speaker, first, context, mic, frames):
    """R3: a chunk whose screened lines (`first`) hold a full-window line (_full_window) not marked made up, decoded
    again in pieces: those the finest re-cut finds (pauses of 200 ms, at least 1 s, as decode_chunk's adaptive re-cut),
    or, when it finds fewer than two, the chunk's two halves cut at its quietest frame in the middle third. When the
    pieces give other words, they stand, each piece screened on its own: Whisper had put the short line in place of what
    was said. A full-window line from a piece is marked made up (FULL_WINDOW_PIECE): no retry is left for it. When what
    they give past the screening is the same words (outro_key) or nothing, `first` stands with its full-window lines
    marked made up. When their lines not marked made up have a mean log-probability under
    RETRY_LOGPROB (lines with none reported are not counted), `first` stands too, its full-window lines marked made up,
    each followed by a note that the speech under it was not recognised. Each piece is one more Whisper pass, only for
    such a chunk."""
    def words(lines):
        return outro_key({"text": " ".join(l["text"] for l in lines if "text" in l and not l.get("made_up"))})

    pieces = [tuple(p) for p in group_spans(speech_spans(chunk, 0, GRANULARITY["finest"][1]),
                                            min_s=GRANULARITY["finest"][0])]
    if len(pieces) < 2:
        cut = _quietest_cut(chunk, frames)
        pieces = [(0, cut), (cut, len(chunk))]
    new, logprobs = [], []
    for ps, pe in pieces:
        piece = engine.analyse(chunk[ps:pe], detect=forced is None)
        segs, lang, conf, guess = decode_unit(engine, piece, allowed, forced)
        lines = segment_lines(segs, a + ps, lang, conf, guess, speaker)
        known = [(l, l["_lp"]) for l in lines if l.get("_lp") is not None]   # screen_made_up removes _lp
        lines = _mark_full_window(screen_made_up(_hear(lines, frames, a), (a + pe) / RATE, context, mic),
                                  FULL_WINDOW_PIECE)          # before the mean: it does not count for the retry
        logprobs += [lp for l, lp in known if not l.get("made_up")]
        if not lines:                                  # a piece that gave nothing is said, as in the adaptive re-cut
            lines = [{"t": round((a + ps) / RATE, 1), "note": f"speech not recognised for {round((pe - ps) / RATE)} s"}]
        new.extend(lines)
    said = words(new)
    again = not said or said == words(first)
    unsure = not again and bool(logprobs) and sum(logprobs) / len(logprobs) < RETRY_LOGPROB
    if again or unsure:
        out = []
        for line in first:
            out.append(line)
            if "text" in line and _full_window(line) and not line.get("made_up"):
                line["made_up"] = FULL_WINDOW_UNSURE if unsure else FULL_WINDOW
                if unsure:                             # its span, up to the chunk's end (Whisper may time it past)
                    span = min(line["end"], (a + len(chunk)) / RATE) - line["t"]
                    out.append({"t": line["t"], "note": f"speech not recognised for {round(span)} s"})
        return out
    return new


def decode_chunk(engine, chunk, a, allowed, forced, speaker, adaptive=False, context="media", stats=None, mic=False):
    """The lines of one chunk starting at sample a: language decision, decoding, notes for a chunk without a result.
    adaptive: when the chunk's language probabilities look mixed (looks_mixed), it is re-cut at the finest settings
    (pauses of 200 ms, pieces of at least 1 s) and, when that gives two or more pieces, each piece gets its own language
    decision and decoding, so a switch inside the chunk gets its own tag (a full-window line from a piece is made up:
    FULL_WINDOW_PIECE); with one piece the chunk is decoded as it is.
    The re-cut is a VAD pass over at most 30 s (well under a second); each piece is one more Whisper pass.
    context: "recording" (a recording or a call) or "media" (an imported file), for screen_made_up; in a recording the
    speech detector's verdict goes on each line first (speech_frames, _hear: one Silero pass over the chunk, measured
    at about 0.06 s for 30 s on a server CPU). mic: the track is a microphone (see made_up). A chunk whose decode gave a
    full-window line is decoded again in pieces (_decode_again). stats, when a dict, gets the chunk's mean
    log-probability (lp), highest fallback temperature (temp) and compression ratio (cr) of its first decode for the
    telemetry; the lines are the same either way."""
    state = engine.analyse(chunk, detect=forced is None)
    frames = speech_frames(chunk) if context == "recording" else None
    if adaptive and not forced and looks_mixed(state.probs):
        spans = speech_spans(chunk, 0, GRANULARITY["finest"][1])
        pieces = [tuple(p) for p in group_spans(spans, min_s=GRANULARITY["finest"][0])]
        if len(pieces) >= 2:
            new = []
            for ps, pe in pieces:
                piece = engine.analyse(chunk[ps:pe], detect=True)
                segs, lang, conf, guess = decode_unit(engine, piece, allowed, forced)
                lines = segment_lines(segs, a + ps, lang, conf, guess, speaker)
                _add_signals(stats, lines)
                lines = _mark_full_window(screen_made_up(_hear(lines, frames, a), (a + pe) / RATE, context, mic),
                                          FULL_WINDOW_PIECE)
                if not lines:                          # a piece that gave nothing is said, like a chunk that gave nothing
                    lines = [{"t": round((a + ps) / RATE, 1), "note": f"speech not recognised for {round((pe - ps) / RATE)} s"}]
                new.extend(lines)
            _finish_signals(stats)
            return new
    segs, lang, conf, guess = decode_unit(engine, state, allowed, forced)
    new = segment_lines(segs, a, lang, conf, guess, speaker)
    _add_signals(stats, new)
    _finish_signals(stats)
    new = screen_made_up(_hear(new, frames, a), (a + len(chunk)) / RATE, context, mic)
    if any("text" in l and _full_window(l) and not l.get("made_up") for l in new):
        new = _decode_again(engine, chunk, a, allowed, forced, speaker, new, context, mic, frames)
    if not new:
        new.append({"t": round(a / RATE, 1), "note": f"speech not recognised for {round(len(chunk) / RATE)} s"})
    return new


# ---------- a line in a language heard nowhere else on its track ----------
# Whisper's language guess for a short stretch is often wrong: speech in the meeting's language written as another
# language (or translated into it), and what it makes up on noise in a language nobody spoke. One user's meetings,
# judged line by line from the text alone: of 70 lines in a language outside the main ones that neither neighbour had
# (main languages over the whole recording), 37 were in the wrong language, 5 made up, 2 misheard, 8 real and 18 unclear.
# Such a line is decoded again in the track's main language.
ISLAND_MAIN = 0.95    # a track's main languages: the most spoken ones, added until they cover this share of its speech
ISLAND_PAD_S = 0.25   # a line decoded again is cut out of its track with this much audio either side
ISLAND_MADE_UP = "a line in a language heard nowhere else on the track, made up in the main language too"


def main_languages(lines, share=ISLAND_MAIN):
    """The main languages of a track's spoken lines, most spoken first: added by speaking time (a line counts at least
    0.5 s) until they cover `share` of it."""
    secs = collections.Counter()
    for line in lines:
        secs[line["lang"]] += max((line.get("end") or line["t"]) - line["t"], 0.5)
    total, main = sum(secs.values()), []
    for lang, _ in secs.most_common():
        if sum(secs[m] for m in main) >= share * total:
            break
        main.append(lang)
    return main


def island_lines(lines, main):
    """The spoken lines (a track's, in time order) in a language outside `main` that differs from the language of the
    line before and of the line after: a language heard only there."""
    out = []
    for n, line in enumerate(lines):
        before = lines[n - 1]["lang"] if n else None
        after = lines[n + 1]["lang"] if n + 1 < len(lines) else None
        if line["lang"] not in main and line["lang"] != before and line["lang"] != after:
            out.append(line)
    return out


def redo_islands(engine, audio, lines, context="media", mic=False):
    """A track's lines with each island line (island_lines, among main_languages) decoded again in the main language
    Whisper finds likeliest on its audio (the line's time, ISLAND_PAD_S either side): that version stands, and the
    first decode is kept in the line as `island` ({lang, conf, text}; transcript.json keeps it, no other file shows it).
    The new words are screened like any line (screen_made_up); conf is the main language's own probability on that
    audio, so the line is often tagged as a guess. When the main language gives nothing, the line keeps its first
    decode, tagged as a guess; when all it gives is made up, the line is left out as made up. Nothing is decoded again
    without an island; a unit that fails keeps its first decode. Returns (lines, redone, kept, made_up)."""
    spoken = [l for l in lines if "text" in l and l.get("lang")]
    main = main_languages(spoken)
    redone, kept, gone = 0, 0, []
    for line in island_lines(spoken, main) if main else []:
        a = max(0, int(round((line["t"] - ISLAND_PAD_S) * RATE)))
        b = min(len(audio), int(round(((line.get("end") or line["t"]) + ISLAND_PAD_S) * RATE)), a + CHUNK_S * RATE)
        if b <= a:
            continue
        pause_for_recording()                          # as between chunks: another process's recording comes first
        try:
            state = engine.analyse(audio[a:b], detect=True)
            lang, conf = best_allowed(state.probs, main)
            new = screen_made_up(segment_lines(engine.decode(state, lang), a, lang, conf, False, None), b / RATE,
                                 context, mic)
        except Exception as e:                         # one failed decode keeps the line as it was
            print(f"warning: the line at {hms(line['t'])} was not decoded again: {type(e).__name__}: {e}", file=sys.stderr)
            continue
        words = [l["text"] for l in new if "text" in l and not l.get("made_up")]
        line["island"] = {"lang": line["lang"], "conf": line.get("conf"), "text": line["text"]}
        if words:
            line.update(lang=lang, conf=conf, text=" ".join(words))
            line.pop("guess", None)
            redone += 1
        elif new:                                      # all the main language gives is made up
            line["made_up"] = ISLAND_MADE_UP
            gone.append(line)
        else:
            line["guess"] = True
            kept += 1
    return [l for l in lines if not l.get("made_up")], redone, kept, gone


def island_note(redone, kept, position=None):
    """The note on the lines redo_islands decoded again (redone) or kept as first decoded (kept)."""
    where = f" on track {position[0]}" if position else ""
    parts = []
    if redone:
        parts.append(f"{redone} line{'s' if redone != 1 else ''} in a language heard nowhere else{where} "
                     f"{'was' if redone == 1 else 'were'} decoded again in the main language (the first decode is kept in "
                     f"transcript.json)")
    if kept:
        parts.append(f"{kept} such line{'s' if kept != 1 else ''}{'' if redone else where} gave nothing in the main "
                     f"language and {'keeps its' if kept == 1 else 'keep their'} first decode, tagged as a guess")
    return "; ".join(parts)


def header_notes(notes):
    """Notes given from outside (--note): at the top of the transcript, or, with a leading [hh:mm:ss], at that time."""
    out = []
    for n in notes or []:
        if not n or not n.strip():
            continue
        m = re.match(r"\[(\d+):(\d\d):(\d\d)\]\s+(.+)$", n.strip())
        if m:
            h, mi, sec, text = m.groups()
            out.append({"t": int(h) * 3600 + int(mi) * 60 + int(sec), "note": text})
        else:
            out.append({"t": 0, "note": n})
    return out


def _keep_outputs(d, doc):
    """A meeting transcribed again in its data folder keeps the record of where its files were written (doc["outputs"]),
    so the new files replace them under the same name and `rename` still finds them."""
    try:
        earlier = _load(d).get("outputs") if (d / "transcript.json").exists() else None
    except Exception:
        earlier = None
    if earlier:
        doc["outputs"] = earlier


def in_time_order(lines):
    """Lines by time; a stable sort, so what shares a second keeps its order (notes before the speech at that second)."""
    return sorted(lines, key=lambda l: l["t"])


def screening_context(src, d):
    """"recording" for a meeting this program recorded (record transcribing itself, or the app's queued job: the
    audio.wav in its own data folder), else "media": an imported file, which may be a published video, whose outros and
    channel plugs are then really said (screen_made_up)."""
    try:
        return "recording" if Path(src).name == "audio.wav" and Path(src).resolve().parent == Path(d).resolve() else "media"
    except (OSError, RuntimeError, TypeError):
        return "media"


def forced_warning(language):
    """The note for a job whose spoken languages are exactly one, which is then forced on every chunk (transcribe_lines),
    else None. Forced, Whisper writes everything in that language: speech in another one garbled or translated, and what
    it makes up on noise in that language too, tagged with confidence 1.0, so no ? shows it. What appears to be one noisy
    room recording transcribed twice had 68 % of its lines judged bad with its main language forced, 31 % with none
    set; an English call forced to English, 9 bad lines of 188."""
    allowed = parse_languages(language) if isinstance(language, str) or language is None else list(language)
    if len(allowed) != 1:
        return None
    name = WHISPER_NAMES.get(allowed[0], allowed[0]).split("|")[0].capitalize()
    return (f"One language is set ({name}): every stretch of speech is written in {name}, whatever is really spoken. "
            f"Speech in another language comes out garbled or translated, and what Whisper makes up on noise comes in "
            f"{name} too, with no ? to show it. Unless the recording is all in {name}, leave the languages empty or "
            f"choose every language spoken.")


def transcribe(src, d, language=None, track=None, granularity="auto", notes=None, speakers=None, diarizer="sherpa"):
    """The transcript of one file, saved in the data folder d; a run cut short is continued from its checkpoint there.
    speakers ("auto" or a number) labels who spoke."""
    if EVENTS:
        ev("FOLDER", d)
    warning = forced_warning(language)                 # one language: it is forced, whatever is spoken
    if warning:
        note(warning)
    context = screening_context(src, d)                # a recording's audio.wav is its microphone
    lines = in_time_order(header_notes(notes) + transcribe_lines(src, language, track, granularity, checkpoint=d, speakers=speakers,
                                                                 diarizer=diarizer, context=context,
                                                                 mic=context == "recording"))
    doc = {"source": str(src), "whisper": WHISPER, "lines": lines, "translations": {}}
    _keep_outputs(d, doc)
    _save(d, doc)
    Checkpoint(d).finish()
    return doc


# ---------- a call: the microphone and the other side, as two tracks ----------
def follow(paths, d, language=None, granularity="auto", me="You", them="Them", targets=(), offline=False):
    """Transcribes growing WAV files (a recording in progress, written by the app) while they grow: every closed stretch
    of speech is decoded and written to the live checkpoint in d, which `call`/`transcribe --into d` continue from.
    With targets every line is translated as well, live (LiveWorker). Ends on SIGTERM/SIGINT once the current chunk is done,
    and likewise on stop, cancel or the end of stdin with MT_CONTROL=stdin. It also lets go of its live marker and ends
    when the process that started it is gone (the app crashed, was forced to quit, or quit before the tail was decoded):
    nothing would stop it any more, and its marker would pause every later job (pause_for_recording) until it was killed.
    POSIX only (orphaned): its parent changed since it looked, or the process MT_PARENT_PID names (the app sets its own
    pid, so an app gone before this process looked counts too) no longer exists; looked at every second, while the tail
    is decoded too (the marker goes at once, the process once the chunk being decoded is done)."""
    import signal
    import numpy as np

    allowed = parse_languages(language)
    names = [me, them]
    tracks, handles, done = [], [], []
    for k, path in enumerate(paths, 1):
        tag = f".{k}" if len(paths) > 1 else ""
        speaker = speaker_name(names[k - 1], ("You", "Them")[k - 1]) if len(paths) > 1 else None
        tracks.append(LiveTrack(str(path), d, tag, path, allowed, granularity, speaker, engine_name(), mic=k == 1))
        handles.append(None)
    parent, app = os.getppid(), _env_pid("MT_PARENT_PID")       # the app that started it (see the docstring)
    worker = LiveWorker(tracks, targets=targets, offline=offline)
    worker.start()
    stop = []
    ended = threading.Event()

    def watch_parent():
        while not ended.wait(1.0):
            if os.getppid() != parent or (app is not None and _pid_gone(app)):
                worker.free_marker()                   # orphaned: a job need not wait for it, from now on
                stop.append(True)
                return
    if os.name == "posix":                             # (on Windows os.kill(pid, 0) sends a Ctrl+C, tests nothing)
        threading.Thread(target=watch_parent, name="parent-watch", daemon=True).start()

    def on_stop(*_):
        stop.append(True)
    for name in ("SIGTERM", "SIGINT", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), on_stop)
    # The control channel (MT_CONTROL=stdin): stop, cancel and the end of stdin end it as those signals do. Kept to the
    # end, as the signal handlers are: a front end closing stdin while the tail is decoded changes nothing.
    CONTROL.listen({"stop": on_stop, "cancel": on_stop, "eof": on_stop})
    offsets = [44] * len(paths)
    while not stop:
        for k, path in enumerate(paths):
            try:
                size = os.path.getsize(path)
            except OSError:
                continue
            if size > offsets[k]:
                with open(path, "rb") as f:
                    f.seek(offsets[k])
                    data = f.read((size - offsets[k]) // 2 * 2)
                offsets[k] += len(data)
                tracks[k].feed(np.frombuffer(data, dtype="<i2"))
        time.sleep(1.0)
    for k, path in enumerate(paths):                   # whatever came after the last read
        try:
            size = os.path.getsize(path)
            if size > offsets[k]:
                with open(path, "rb") as f:
                    f.seek(offsets[k])
                    tracks[k].feed(np.frombuffer(f.read((size - offsets[k]) // 2 * 2), dtype="<i2"))
        except OSError:
            pass
    try:
        worker.stop()
    finally:
        ended.set()
    if EVENTS:
        ev("DONE", 0)


def _env_pid(name):
    """A process id from the environment variable `name`, or None (unset, or not a number a pid can be: os.kill would
    raise OverflowError on one too large, and end follow()'s parent watcher)."""
    try:
        pid = int(os.environ.get(name, ""))
    except ValueError:
        return None
    return pid if 0 < pid < 2 ** 31 else None


def _pid_gone(pid):
    """Whether no process `pid` exists any more (POSIX: signal 0 tests it and sends nothing). One of another user, which
    may not be signalled, exists."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def _plain(text):
    return re.sub(r"[\W_]+", " ", text.lower()).strip()


def _overlaps(a, b, window=2.0):
    """Whether two lines were spoken at the same time: their intervals overlap (a line without an end is given 2 s)."""
    a0, a1 = a["t"], a.get("end", a["t"] + window)
    b0, b1 = b["t"], b.get("end", b["t"] + window)
    return min(a1, b1) - max(a0, b0) > 0 or abs(a0 - b0) <= window


def trim_echo(line, others, min_chars=12):
    """A microphone line heard the speakers: the words it shares with a line of the other side spoken at the same time
    are the echo. Returns the line without them, or None when nothing of its own (at least min_chars) is left."""
    words = line["text"].split()
    plain = [_plain(w) for w in words]
    keep = [True] * len(words)
    for other in others:
        if not _overlaps(line, other):
            continue
        theirs = [p for p in (_plain(w) for w in other["text"].split()) if p]
        if theirs and _plain(line["text"]) == _plain(other["text"]):
            return None                                 # the whole line is the other side
        matcher = SequenceMatcher(None, plain, theirs, autojunk=False)
        for block in matcher.get_matching_blocks():
            span = plain[block.a:block.a + block.size]
            if block.size >= 2 or len("".join(span)) >= min_chars:
                for k in range(block.a, block.a + block.size):
                    keep[k] = False
    if all(keep):
        return line
    rest = " ".join(w for w, k in zip(words, keep) if k)
    if len(_plain(rest)) < min_chars:
        return None
    return dict(line, text=rest)


def is_echo(line, others, window=2.0, ratio=0.7, min_chars=12):
    """True when the microphone line repeats a line of the other side that starts within `window` seconds of it: the
    speakers were heard again by the microphone, at the same moment. A real answer that repeats what was just said comes
    after the other side has finished, so it starts later; and short texts are never called echo (a real "yes" stays)."""
    mine = _plain(line["text"])
    if len(mine) < min_chars:
        return False
    for other in others:
        if abs(other["t"] - line["t"]) > window:
            continue
        theirs = _plain(other["text"])
        if len(theirs) < min_chars:
            continue
        # Only text the other side also said counts: a microphone line that continues with words of its own is kept.
        if mine in theirs or SequenceMatcher(None, mine, theirs).ratio() >= ratio:
            return True
    return False


def speaker_name(name, default):
    """A speaker name for the transcript: no angle brackets (they mark the name) and no line breaks."""
    clean = re.sub(r"\s+", " ", re.sub(r"[<>]", " ", name or "")).strip()
    return clean or default


def merge_call(mine, theirs, me="You", them="Them", echo=True, keep_labels=False):
    """The two tracks' lines in time order, each with its speaker. With echo, microphone lines that only repeat the other
    side (heard from the speakers) are dropped: use headphones to avoid it altogether. keep_labels: the other side's lines
    already say who spoke (<Them 1>, <Them 2>, and <You 1>, <You 2> for several people at the microphone: speaker separation
    on each track)."""
    theirs = [dict(l, speaker=(l.get("speaker") if keep_labels and l.get("speaker") else speaker_name(them, "Them"))) for l in theirs]
    mine = [dict(l, speaker=(l.get("speaker") if keep_labels and l.get("speaker") else speaker_name(me, "You"))) for l in mine]
    if echo:
        spoken = [l for l in theirs if "text" in l]
        trimmed = []
        for l in mine:
            kept = l if "text" not in l else trim_echo(l, spoken)
            if kept is not None:
                trimmed.append(kept)
        mine = trimmed
        mark_doubt(mine)                               # a line trimmed or left out changes the signs (copies, speed)
    return sorted(mine + theirs, key=lambda l: l["t"])      # a stable sort: at the same second the microphone comes first


def one_voice_plain(lines):
    """The lines of a microphone separated into speakers: when one voice (or none) was found there, its lines lose the
    number, so the person alone at the microphone stays <You>, as without separation."""
    voices = {l["speaker"] for l in lines if "text" in l and l.get("speaker")}
    if len(voices) > 1:
        return lines
    return [{k: v for k, v in l.items() if k != "speaker"} for l in lines]


def transcribe_call(mic, system, d, me="You", them="Them", language=None, granularity="auto", echo=True, notes=None,
                    speakers=None, diarizer="sherpa", problems=None):
    """Transcribes the microphone track and the system-audio track, labels who spoke and merges them by time. With
    speakers, the other side is separated into <Them 1>, <Them 2> ... and the microphone too, for several people at it
    (a room on your side of the call): <You 1>, <You 2> ...; one voice found there stays <You>. A number of speakers counts
    the other side; your side's number is always found by itself. A second
    track that cannot be transcribed (an empty or damaged file) does not cost the first: the transcript holds your side
    and a note, the problem is reported (and appended to `problems`, when given) so the command ends with exit 1."""
    if EVENTS:
        ev("FOLDER", d)
    warning = forced_warning(language)                 # one language: it is forced, whatever is spoken
    if warning:
        note(warning)
    if EVENTS:
        ev("STAGE", "Transcribing your microphone (track 1 of 2)")
    mine = transcribe_lines(mic, language, None, granularity, position=(1, 2), checkpoint=d, context="recording",
                            mic=True,
                            **({} if speakers is None else dict(speakers="auto", diarizer=diarizer, label=speaker_name(me, "You"))))
    if speakers is not None:
        mine = one_voice_plain(mine)
    if EVENTS:
        ev("STAGE", "Transcribing the other side (track 2 of 2)")
    extra = []
    try:
        theirs = transcribe_lines(system, language, None, granularity, position=(2, 2), checkpoint=d, context="recording",
                                  speakers=speakers, diarizer=diarizer, label=speaker_name(them, "Them"))
    except Exception as e:                                    # the other side is lost, your side is not
        theirs = []
        text = f"The computer's sound could not be transcribed ({type(e).__name__}: {e}); only your side is in the transcript"
        extra = [{"t": 0, "note": text}]
        note(text)
        ev("ERR", system, text) if EVENTS else print(f"error: {system}: {text}", file=sys.stderr)
        if problems is not None:
            problems.append(text)
    lines = in_time_order(header_notes(notes) + extra + merge_call(mine, theirs, me, them, echo, keep_labels=speakers is not None))
    doubtful = sum(1 for l in lines if l.get("doubtful"))
    if doubtful:                                       # both sides, after the echo was trimmed
        text = doubt_note(doubtful)
        lines.append({"t": max((l["t"] for l in lines if l.get("t") is not None), default=0), "note": text})
        note(text)
    if EVENTS:                      # the window saw each track as it was decoded; now the merged, echo-trimmed conversation
        ev("CLEAR")
        for line in lines:
            ev("LINE", json.dumps(line, ensure_ascii=False))
    doc = {"source": f"{mic} + {system}", "whisper": WHISPER, "lines": lines, "translations": {}}
    _keep_outputs(d, doc)
    _save(d, doc)
    for tag in (".1", ".2"):
        Checkpoint(d, tag).finish()
    return doc


# ---------- translate ----------
# NLLB language code -> names and codes it is known by (the codes are the ones Whisper puts on a line).
NLLB_LANGS = {
    "eng_Latn": "en|english", "rus_Cyrl": "ru|russian", "spa_Latn": "es|spanish", "deu_Latn": "de|german",
    "fra_Latn": "fr|french", "ita_Latn": "it|italian",
    "por_Latn": "pt|portuguese|brazilian portuguese|european portuguese", "ukr_Cyrl": "uk|ukrainian",
    "pol_Latn": "pl|polish", "tur_Latn": "tr|turkish", "arb_Arab": "ar|arabic", "hin_Deva": "hi|hindi",
    "zho_Hans": "zh|chinese|mandarin|simplified chinese", "zho_Hant": "traditional chinese",
    "yue_Hant": "yue|cantonese", "jpn_Jpan": "ja|japanese", "kor_Hang": "ko|korean", "nld_Latn": "nl|dutch",
    "ces_Latn": "cs|czech", "swe_Latn": "sv|swedish", "dan_Latn": "da|danish",
    "nob_Latn": "no|nb|norwegian|norwegian bokmal", "nno_Latn": "nn|norwegian nynorsk", "fin_Latn": "fi|finnish",
    "ell_Grek": "el|greek", "heb_Hebr": "he|hebrew", "hun_Latn": "hu|hungarian", "ron_Latn": "ro|romanian",
    "bul_Cyrl": "bg|bulgarian", "srp_Cyrl": "sr|serbian", "hrv_Latn": "hr|croatian", "slk_Latn": "sk|slovak",
    "slv_Latn": "sl|slovenian", "lit_Latn": "lt|lithuanian", "lvs_Latn": "lv|latvian", "est_Latn": "et|estonian",
    "bel_Cyrl": "be|belarusian", "kat_Geor": "ka|georgian", "hye_Armn": "hy|armenian", "azj_Latn": "az|azerbaijani",
    "kaz_Cyrl": "kk|kazakh", "uzn_Latn": "uz|uzbek", "pes_Arab": "fa|persian|farsi", "urd_Arab": "ur|urdu",
    "ben_Beng": "bn|bengali", "tam_Taml": "ta|tamil", "tel_Telu": "te|telugu", "tha_Thai": "th|thai",
    "vie_Latn": "vi|vietnamese", "ind_Latn": "id|indonesian", "zsm_Latn": "ms|malay",
    "tgl_Latn": "tl|tagalog|filipino", "swh_Latn": "sw|swahili", "afr_Latn": "af|afrikaans", "cat_Latn": "ca|catalan",
    "glg_Latn": "gl|galician", "eus_Latn": "eu|basque", "isl_Latn": "is|icelandic", "cym_Latn": "cy|welsh",
    "khk_Cyrl": "mn|mongolian", "mkd_Cyrl": "mk|macedonian", "bos_Latn": "bs|bosnian", "als_Latn": "sq|albanian",
    "tgk_Cyrl": "tg|tajik", "mar_Deva": "mr|marathi", "guj_Gujr": "gu|gujarati", "pan_Guru": "pa|punjabi",
    "kan_Knda": "kn|kannada", "mal_Mlym": "ml|malayalam", "npi_Deva": "ne|nepali", "sin_Sinh": "si|sinhala",
    "khm_Khmr": "km|khmer", "lao_Laoo": "lo|lao", "mya_Mymr": "my|burmese", "amh_Ethi": "am|amharic",
    "som_Latn": "so|somali", "yor_Latn": "yo|yoruba", "hau_Latn": "ha|hausa", "zul_Latn": "zu|zulu",
    "mlt_Latn": "mt|maltese", "ltz_Latn": "lb|luxembourgish", "jav_Latn": "jv|jw|javanese",
    # The other Whisper languages the model knows (Breton, Hawaiian and Latin are not in NLLB-200).
    "asm_Beng": "as|assamese", "bak_Cyrl": "ba|bashkir", "bod_Tibt": "bo|tibetan", "fao_Latn": "fo|faroese",
    "hat_Latn": "ht|haitian creole|haitian", "lin_Latn": "ln|lingala", "plt_Latn": "mg|malagasy", "mri_Latn": "mi|maori",
    "oci_Latn": "oc|occitan", "pbt_Arab": "ps|pashto", "san_Deva": "sa|sanskrit", "snd_Arab": "sd|sindhi",
    "sna_Latn": "sn|shona", "sun_Latn": "su|sundanese", "tuk_Latn": "tk|turkmen", "tat_Cyrl": "tt|tatar",
    "ydd_Hebr": "yi|yiddish",
}
_BY_NAME = {re.sub("[^a-z]", "", alias): code for code, names in NLLB_LANGS.items() for alias in names.split("|")}


def nllb_code(name):
    """'Russian', 'ru', 'Brazilian Portuguese' or a raw NLLB code ('ces_Latn') -> NLLB code; None if unknown."""
    name = (name or "").strip()
    if re.fullmatch(r"[a-z]{3}_[A-Z][a-z]{3}", name):
        return name
    key = re.sub("[^a-z]", "", name.lower())
    return _BY_NAME.get(key) or _NLLB_VARIANTS.get(key)


# The regional codes TranslateGemma's template uses as targets (pt-BR, zh-TW, fil), for NLLB, which takes the lines
# TranslateGemma leaves: a target given so must be one both models know.
_NLLB_VARIANTS = {"ptbr": "por_Latn", "ptpt": "por_Latn", "zhtw": "zho_Hant", "zhhant": "zho_Hant", "zhcn": "zho_Hans",
                  "zhhans": "zho_Hans", "fil": "tgl_Latn"}


def model_present(repo):
    """Whether a Hugging Face model is in the local cache, or `repo` is a local folder (MT_HY_MODEL, MT_GEMMA_MODEL), which
    is used as it is (nothing is downloaded)."""
    if repo == HY_DEFAULT and HY == HY_DEFAULT:
        return hy_present()                          # pinned files from two repositories, each looked up on its own
    if Path(repo).expanduser().is_dir():
        return True                                  # huggingface_hub takes no path as a repo id (HFValidationError)
    try:
        from huggingface_hub import snapshot_download
        path = snapshot_download(repo, local_files_only=True)
        return repo != NLLB or _nllb_weights_here(path)
    except Exception:
        return False


def _nllb_weights_here(path):
    """Whether NLLB's snapshot folder holds its weights: a download cut short (no network, HTTP 429) leaves the folder with
    the small files only, which snapshot_download(local_files_only=True) still returns."""
    return os.path.isfile(os.path.join(path, "model.bin"))


def fetch_model(repo, size, stage=True):
    """The model in the local cache, downloaded once when it is not; raises when it cannot be fetched. `stage` says so as
    a stage of the job; during a recording it is a plain line (a stage would end the window's Recording panel)."""
    if repo == NLLB:
        no_nllb_in_business_use()
    if repo == HY_DEFAULT and HY == HY_DEFAULT:
        fetch_hy(stage)                              # also when present: its files are checked before a long job
        return
    if model_present(repo):
        return
    from huggingface_hub import snapshot_download

    text = f"Fetching the translation model {repo} first (once, {size}), so that it is here when it is needed"
    ev("STAGE", text) if EVENTS and stage else print(text, file=sys.stderr)
    with_download_stage(text if stage else None, [repo], lambda: snapshot_download(repo))


def _download_stage(done, text, repos):
    while not done.wait(DOWNLOAD_STAGE_EVERY_S):
        got = hf_partial_bytes(repos)
        if got is not None:
            ev("STAGE", f"{text}: {got / 2**30:.1f} GB so far")


def with_download_stage(text, repos, fn):
    """fn() (a download); for a job (EVENTS, a stage `text`) its STAGE is sent again every DOWNLOAD_STAGE_EVERY_S with the
    bytes downloaded so far, as tqdm's bars did in the log before the app turned them off (HF_HUB_DISABLE_PROGRESS_BARS).
    A live recording's translator reports its download as @@STAT model instead (LiveTranslator._download_progress)."""
    if not (EVENTS and text):
        return fn()
    done = threading.Event()
    threading.Thread(target=_download_stage, args=(done, text, repos), daemon=True).start()
    try:
        return fn()
    finally:
        done.set()


def translation_models(targets, offline):
    """(repo, size) of the local models a translation into `targets` needs: TranslateGemma or Hy-MT3 when it is chosen
    and a target is one of its languages; NLLB in every case (beside either, for the lines in a language it lacks),
    except in business use, where NLLB is never fetched."""
    if not offline or not targets:
        return []
    models = [(llm_repo(), llm_size())] if llm_on() and any(llm_code(t) for t in targets) else []
    return models + ([] if business_use() else [(NLLB, "about 1.4 GB")])


def get_nllb(keep_engine=False):
    """The local translation model (downloaded once, about 1.4 GB, then used without internet) and its tokenizer. The
    speech model is let go first to make room, unless keep_engine: a live translation runs beside the recording's
    transcription and needs both (about 3 GB together). In business use it raises (no_nllb_in_business_use)."""
    no_nllb_in_business_use()
    if not keep_engine:
        release_engine()                               # the speech model is not needed any more: make room
    return _load_nllb()


@functools.lru_cache(maxsize=1)
def _load_nllb():
    no_nllb_in_business_use()                          # raised, so not cached: a later personal-use call loads it
    ctranslate2 = import_ctranslate2()
    from huggingface_hub import snapshot_download
    from tokenizers import Tokenizer

    try:
        path = snapshot_download(NLLB, local_files_only=True)
        if not _nllb_weights_here(path):
            raise FileNotFoundError(os.path.join(path, "model.bin"))      # a download cut short: the rest is fetched
    except Exception:
        text = f"Downloading the translation model {NLLB} (first time only, about 1.4 GB)"
        ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
        path = snapshot_download(NLLB)
    if not cuda_wanted(ctranslate2):
        translator = ctranslate2.Translator(path, device="cpu", intra_threads=cpu_threads())
    elif not gpu_checked():
        translator = ctranslate2.Translator(path, device="cuda", intra_threads=cpu_threads())    # as before 1.11.0
    else:
        # CUDA with the model's own compute type, as before; a load or a first translation that fails (no cuBLAS ...)
        # leaves the work to the CPU, int8, with a note (gpu_checked).
        try:
            translator = ctranslate2.Translator(path, device="cuda", intra_threads=cpu_threads())
            translator.translate_batch([["eng_Latn", "▁a", "</s>"]], target_prefix=[["fra_Latn"]], beam_size=1,
                                       max_decoding_length=2)
        except Exception as e:
            gpu_failed("the translation model", e)
            translator = ctranslate2.Translator(path, device="cpu", compute_type="int8", intra_threads=cpu_threads())
    return translator, Tokenizer.from_file(os.path.join(path, "tokenizer.json"))


# ---------- TranslateGemma: the second offline translator (Apple silicon, through mlx-lm) ----------
# Google's TranslateGemma 12B (January 2026, Gemma 3 based), 4-bit for MLX: 6.8 GB at peak and 17.6-19.1 tokens/s on
# an Apple M5 with 24 GB, measured with five meeting sentences (ru/de/en, 1.5-2.4 s each, all five right; NLLB got four).
# Its licence (Gemma Terms of Use) has no non-commercial clause; it brings in Google's Prohibited Use Policy. MT_GEMMA_MODEL names another MLX copy (the 4B or the 27B).
# The languages it was evaluated on: the 55 of WMT24++ (google/wmt24pp, English to each), 51 distinct languages with
# English. Its template knows 541 codes, but a line goes to it only when both its language and the target are among
# these 51; any other line goes to NLLB. Codes as Whisper writes them (Filipino is Whisper's "tl").
GEMMA_LANGS = frozenset(
    "en ar bg bn ca cs da de el es et fa fi tl fr gu he hi hr hu id is it ja kn ko lt lv ml mr nl no pa pl pt ro ru "
    "sk sl sr sv sw ta te th tr uk ur vi zh zu".split())
GEMMA_VARIANTS = {"brazilianportuguese": "pt-BR", "europeanportuguese": "pt-PT", "traditionalchinese": "zh-TW",
                  "zhhant": "zh-TW", "zhtw": "zh-TW", "zhohant": "zh-TW", "ptbr": "pt-BR", "ptpt": "pt-PT",
                  "zhhans": "zh", "zhcn": "zh", "zhohans": "zh", "filipino": "tl", "fil": "tl"}


def gemma_code(name):
    """'Russian', 'ru', 'Brazilian Portuguese', 'Traditional Chinese', 'zul_Latn' -> the code TranslateGemma's template
    takes ('ru', 'pt-BR', 'zh-TW', 'zu'); None for a language it was not evaluated on."""
    key = re.sub("[^a-z]", "", (name or "").strip().lower())
    if key in GEMMA_VARIANTS:
        return GEMMA_VARIANTS[key]
    code = whisper_code(name)
    if not code:                                     # a language Whisper does not have (Zulu): through the NLLB table
        aliases = (NLLB_LANGS.get(nllb_code(name)) or "").split("|")
        code = next((a for a in aliases if re.fullmatch(r"[a-z]{2,3}", a)), None)
    return code if code in GEMMA_LANGS else None


def apple_silicon():
    """A Mac with Apple silicon (where TranslateGemma and Hy-MT3 can run)."""
    import platform

    return sys.platform == "darwin" and platform.machine() == "arm64"


def mlx_lm_available():
    """Apple silicon with the mlx-lm package installed: TranslateGemma and Hy-MT3 need it (the app's Apple-GPU setup step
    installs it). Looked up without importing it: mlx-lm makes its generation stream when it is imported (see
    _thread_stream)."""
    import importlib.util

    if not apple_silicon():
        return False
    try:
        return importlib.util.find_spec("mlx_lm") is not None
    except Exception:
        return False


_STREAM_THREAD = []          # the thread mlx-lm's generation stream belongs to (see _thread_stream)


def _thread_stream():
    """mlx-lm 0.29.1 makes its generation stream when it is imported (mlx_lm/generate.py:217) and uses it for every
    generation; MLX 0.32 and later let a stream be used only on the thread that made it ("There is no Stream(gpu, 0) in
    current thread"), and the live translation runs on another thread than the final pass. Before a generation on a
    thread other than the stream's, a stream of that thread is put in its place (mlx-lm 0.31.3 made the same change
    upstream with a thread-local stream). Measured with MLX 0.32.4 on a CPU; with older MLX it changes nothing."""
    import threading

    me = threading.get_ident()
    if _STREAM_THREAD and _STREAM_THREAD[0] == me:
        return
    import importlib

    import mlx.core as mx

    # The module itself: `import mlx_lm.generate` would give the function of that name, which mlx_lm/__init__.py
    # imports over it, and a stream set there is read by nothing.
    generation = importlib.import_module("mlx_lm.generate")
    if hasattr(generation, "generation_stream"):
        generation.generation_stream = mx.new_stream(mx.default_device())
    _STREAM_THREAD[:] = [me]


def get_gemma(keep_engine=False):
    """TranslateGemma and its tokenizer (downloaded once, about 7 GB). The speech model is let go first, unless
    keep_engine (a live translation: both stay loaded, about 8.5 GB together)."""
    if not keep_engine:
        release_engine()
    take_llm_slot()                                  # one translation model of this size per Mac (LlmSlot)
    return _load_gemma()


@functools.lru_cache(maxsize=1)
def _load_gemma():
    handed = _LIVE_MODEL.pop(("gemma", GEMMA), None)    # loaded by this process's live worker: not loaded twice
    if handed:
        return handed
    from huggingface_hub import snapshot_download
    from mlx_lm import load

    try:
        snapshot_download(GEMMA, local_files_only=True)
    except Exception:
        text = f"Downloading the translation model {GEMMA} (first time only, about 7 GB)"
        ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
        snapshot_download(GEMMA)
    model, tok = load(GEMMA)
    # The model ends its answer with <end_of_turn>; the MLX copy's config.json names no stop token, so mlx-lm would stop
    # only at <eos> and run on to the token limit (measured: with this added, every test line ended with "stop").
    tok.add_eos_token("<end_of_turn>")
    return model, tok


def release_gemma():
    import gc
    clear = getattr(_load_gemma, "cache_clear", None)
    if clear:
        clear()
    gc.collect()
    _mlx_clear_cache()
    _SLOT.free()


# ---------- Hy-MT3: the third offline translator (Apple silicon, through mlx-lm) ----------
# Tencent's Hy-MT3-7B (24 Nov 2026, https://huggingface.co/tencent/Hy-MT3-7B), 102 languages, Apache-2.0 ("does not impose
# any additional restrictions beyond those specified in the license", its LICENSE.txt). The weights are NetProjects' 4-bit
# MLX copy (affine, group size 64, converted from Tencent's revision f83bea8; weights and tokenizer unchanged up to 38d6c3c):
# its tensors match what mlx-lm 0.29.1 builds for hunyuan_v1_dense, name for name and shape for shape. Its own
# tokenizer_config.json names TokenizersBackend, a class of transformers 5 (the app pins 4.57.6), so the tokenizer files
# are Tencent's own, which load and give the same ids. The quality figures so far are Tencent's (no independent evaluation
# yet); its memory is not measured here (about 4.5 GB is an estimate from the same-size Hy-MT2-7B, 4.53 GB at peak).
HY_FILES = (   # (repo, commit, file, bytes, sha256): everything the default needs, each fetched and checked on its own
    (HY_DEFAULT, "dca6fb32e6d61d2657ed714b572307216df2cb5c", "config.json", 1721,
     "be19177093a8e49915052d463e28d78cc14b4124731a17b3549bc608bfdeb9d0"),
    (HY_DEFAULT, "dca6fb32e6d61d2657ed714b572307216df2cb5c", "model.safetensors", 4221806239,
     "81176df138f651ced6f827956d8c767dcbf8a99399f3a2040ad3dbfb2ef7ccc1"),
    (HY_DEFAULT, "dca6fb32e6d61d2657ed714b572307216df2cb5c", "LICENSE.txt", 9673,
     "974b62424d5627567283a4808181293e3ea53894cea7e75341d8e9f5f1b874cc"),
    (HY_DEFAULT, "dca6fb32e6d61d2657ed714b572307216df2cb5c", "NOTICE", 447,
     "84f60c1684c896850a314f36f877b0e1ec306916d8c51a11c0a35f5d8fa89e38"),
    ("tencent/Hy-MT3-7B", "38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2", "tokenizer.json", 16388221,
     "4185389a69284fdd3ebf737c6120bbeee36cbed9763151fa5bac5986a39e05d4"),
    ("tencent/Hy-MT3-7B", "38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2", "tokenizer_config.json", 37763,
     "1fffdb809549222938f4a732645dd984c7c0b2973d592c2d01e05425274317da"),
    ("tencent/Hy-MT3-7B", "38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2", "special_tokens_map.json", 431,
     "c6571f2ee67c36fa93d7f688ee6fd43f5b84784e895f3e6a4eb8c2657379758e"),
    ("tencent/Hy-MT3-7B", "38d6c3c31d6b4dbdfc208e0621b822ae7bf6aeb2", "chat_template.jinja", 662,
     "788ac16c5d7bfefc28655928ad524c8f378a44cb24d24fb125d6a5859b167677"),
)
HY_CHECKED = "hy-mt3-checked.json"    # in MODELS_DIR: {blob path: [size, mtime_ns, sha256]} of the big file once checked
# The languages of the card's tables that Whisper tags lines with (89 of its 100) and Traditional Chinese, by the English
# name the prompt takes, spelled as on the card. Whisper's Kazakh and Mongolian are written in Cyrillic, the card's plain
# kk and mn are the Arabic and the traditional scripts; Whisper's no and jw are the card's nb and jv. Not on the card, so
# NLLB's: Breton, Bosnian, Faroese, Hausa, Hawaiian, Latin, Lingala, Maori, Occitan, Shona, Yoruba.
HY_NAMES = {
    "af": "Afrikaans", "am": "Amharic", "ar": "Arabic", "as": "Assamese", "az": "Azerbaijani", "ba": "Bashkir",
    "be": "Belarusian", "bg": "Bulgarian", "bn": "Bengali", "bo": "Tibetan", "ca": "Catalan", "cs": "Czech", "cy": "Welsh",
    "da": "Danish", "de": "German", "el": "Greek", "en": "English", "es": "Spanish", "et": "Estonian", "eu": "Basque",
    "fa": "Persian", "fi": "Finnish", "fr": "French", "gl": "Galician", "gu": "Gujarati", "he": "Hebrew", "hi": "Hindi",
    "hr": "Croatian", "ht": "Haitian Creole", "hu": "Hungarian", "hy": "Armenian", "id": "Indonesian", "is": "Icelandic",
    "it": "Italian", "ja": "Japanese", "jw": "Javanese", "ka": "Georgian", "kk": "Cyrillic Kazakh", "km": "Khmer",
    "kn": "Kannada", "ko": "Korean", "lb": "Luxembourgish", "lo": "Lao", "lt": "Lithuanian", "lv": "Latvian",
    "mg": "Malagasy", "mk": "Macedonian", "ml": "Malayalam", "mn": "Cyrillic Mongolian", "mr": "Marathi", "ms": "Malay",
    "mt": "Maltese", "my": "Burmese", "ne": "Nepali", "nl": "Dutch", "nn": "Norwegian Nynorsk", "no": "Norwegian",
    "pa": "Punjabi", "pl": "Polish", "ps": "Pashto", "pt": "Portuguese", "ro": "Romanian", "ru": "Russian",
    "sa": "Sanskrit", "sd": "Sindhi", "si": "Sinhala", "sk": "Slovak", "sl": "Slovenian", "so": "Somali", "sq": "Albanian",
    "sr": "Serbian", "su": "Sundanese", "sv": "Swedish", "sw": "Swahili", "ta": "Tamil", "te": "Telugu", "tg": "Tajik",
    "th": "Thai", "tk": "Turkmen", "tl": "Filipino", "tr": "Turkish", "tt": "Tatar", "uk": "Ukrainian", "ur": "Urdu",
    "uz": "Uzbek", "vi": "Vietnamese", "yi": "Yiddish", "yue": "Cantonese", "zh": "Chinese", "zh-TW": "Traditional Chinese",
}
# Hy-MT3 has one Portuguese (as NLLB has); whisper_code("zho_Hant") is zh (Whisper has one Chinese), hence zhohant here.
HY_VARIANTS = {"traditionalchinese": "zh-TW", "zhhant": "zh-TW", "zhtw": "zh-TW", "zhohant": "zh-TW", "zhhans": "zh",
               "zhcn": "zh", "zhohans": "zh", "brazilianportuguese": "pt", "europeanportuguese": "pt", "ptbr": "pt",
               "ptpt": "pt", "filipino": "tl", "fil": "tl"}
# The targets of at most 3 tokens per English token (measured on one sentence in 12 languages: German 1.6, Russian 1.8,
# Ukrainian 2.5, Arabic 2.6, Chinese 0.9, Japanese 1.8, Korean 2.1; the others of the same scripts by inference); every
# other target gets 9 (measured: Burmese 8.1, Hindi 4.5, Thai 3.5).
HY_DENSE_OK = frozenset("en de fr es it pt nl ca gl eu af lb mt cy sq ro hu cs sk sl hr sr bs pl lt lv et fi sv da no nn is "
                        "tr az uz tk id ms tl jw su vi sw so mg ht ru uk be bg mk kk mn tg tt ba el ar fa ur ps sd yi he "
                        "zh zh-TW yue ja ko".split())
HY_NO_SPACES = frozenset("zh zh-TW yue ja th lo km my".split())     # written without spaces between sentences (NO_SPACES)
HY_PIECE = 1500       # characters per request: about 350 English tokens, which with 9 times that as output fit its 8K context


def hy_code(name):
    """'Russian', 'ru', 'Kazakh', 'Brazilian Portuguese', 'Traditional Chinese', 'zho_Hant' -> the code of HY_NAMES ('ru',
    'kk', 'pt', 'zh-TW'); None for a language Hy-MT3 does not support (Yoruba, Bosnian) or one Whisper does not know."""
    key = re.sub("[^a-z]", "", (name or "").strip().lower())
    if key in HY_VARIANTS:
        return HY_VARIANTS[key]
    code = whisper_code(name)
    return code if code in HY_NAMES else None


def hy_pair(lang, target, source=None):
    """(source code, target code) when Hy-MT3 takes a line in `lang` (or `source` for an untagged one) into `target`,
    else None."""
    src, tgt = hy_code(lang or source), hy_code(target)
    return (src, tgt) if src and tgt else None


def hy_prompt(text, tgt):
    """The model card's plain "Default Translation" prompt in English, with the target's English name; it names no source
    language, and the model has no system prompt."""
    return (f"Translate the following text into {HY_NAMES[tgt]}. Note that you should only output the translated result "
            f"without any additional explanation:\n\n{text}")


def hy_budget(n_src, tgt):
    """max_tokens for a piece of n_src tokens into tgt: room for the target's script (measured: Burmese 8.1x English, Hindi
    4.5x, Thai 3.5x, Arabic 2.6x, Ukrainian 2.5x), capped at the card's 4096."""
    return min(4096, 64 + (3 if tgt in HY_DENSE_OK else 9) * n_src)


def hy_present():
    """Whether every one of HY_FILES is in the Hugging Face cache at its commit (nothing is downloaded). Looked up file by
    file: snapshot_download(local_files_only=True) gives the snapshot folder without looking at the files in it."""
    try:
        from huggingface_hub import try_to_load_from_cache
        return all(isinstance(try_to_load_from_cache(repo, name, revision=commit), str) for repo, commit, name, _, _ in HY_FILES)
    except Exception:
        return False


def fetch_hy(stage=True, refetch=True):
    """{file: path} of HY_FILES in the Hugging Face cache, each one downloaded when it is missing and checked against its
    size and SHA-256 (huggingface_hub checks neither). `stage` as in fetch_model; `refetch` as in _check_hy_file."""
    from huggingface_hub import hf_hub_download, try_to_load_from_cache

    cached = {name: try_to_load_from_cache(repo, name, revision=commit) for repo, commit, name, _, _ in HY_FILES}
    text = None
    if not all(isinstance(path, str) for path in cached.values()):
        text = "Downloading the translation model Hy-MT3 7B (first time only, about 4.2 GB)"
        ev("STAGE", text) if EVENTS and stage else print(text, file=sys.stderr)
    paths = {}
    for repo, commit, name, size, sha256 in HY_FILES:
        if isinstance(cached[name], str):
            path = cached[name]
        else:
            path = with_download_stage(text if stage else None, [repo],
                                       lambda: hf_hub_download(repo, name, revision=commit))
        paths[name] = _check_hy_file(repo, commit, name, size, sha256, path, stage, refetch)
    return paths


_HY_REFETCHED = set()     # (repo, name) of the files downloaded again in this run: a second mismatch is not fetched a third time


def _check_hy_file(repo, commit, name, size, sha256, path, stage=True, refetch=True):
    """`path` when its size and SHA-256 are the pinned ones; otherwise it is downloaded once more (once per run) and
    checked again, and an error tells what to delete when it still does not match. Without `refetch` (the live worker's
    thread, where a 4.2 GB download would hold up the live transcript) a mismatch is an error at once: the live
    translation is off and the final pass, off that thread, downloads the file again."""
    from huggingface_hub import hf_hub_download

    got = _hy_digest(path, size, sha256, stage)
    if got != sha256 and not refetch:
        raise RuntimeError(f"The Hy-MT3 file {name} from {repo} does not match its checksum; it is downloaded again when "
                           "the recording is translated at the end")
    if got != sha256 and (repo, name) not in _HY_REFETCHED:
        _HY_REFETCHED.add((repo, name))
        print(f"The Hy-MT3 file {name} from {repo} does not match its checksum; downloading it again", file=sys.stderr)
        path = hf_hub_download(repo, name, revision=commit, force_download=True)
        got = _hy_digest(path, size, sha256, stage)
    if got != sha256:
        raise RuntimeError(f"The Hy-MT3 file {name} from {repo} does not match its checksum (expected {sha256}, got {got}). "
                           f"Delete the folder ~/.cache/huggingface/hub/models--{repo.replace('/', '--')} and translate "
                           "again, or choose another offline model.")
    return path


def _hy_digest(path, size, sha256, stage=True):
    """The SHA-256 of a file (or the size it has, when that is not `size`). The 4.2 GB file is hashed once: after it
    matched, its path, size and modification time are recorded in MODELS_DIR, and a file that still has them is not read
    again; the small files (17 MB) are hashed at every load."""
    real = os.path.realpath(path)
    st = os.stat(real)
    if st.st_size != size:
        return f"a file of {st.st_size} bytes instead of {size}"
    big = size > 2**26
    record = MODELS_DIR / HY_CHECKED
    checked = {}
    if big:
        try:
            checked = json.loads(record.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            checked = {}
        if checked.get(real) == [st.st_size, st.st_mtime_ns, sha256]:
            return sha256
        text = "Checking the downloaded translation model (once)"
        ev("STAGE", text) if EVENTS and stage else print(text, file=sys.stderr)
    h = hashlib.sha256()
    with open(real, "rb") as f:
        for block in iter(lambda: f.read(2**24), b""):
            h.update(block)
    got = h.hexdigest()
    if big and got == sha256:
        try:
            MODELS_DIR.mkdir(parents=True, exist_ok=True)
            checked[real] = [st.st_size, st.st_mtime_ns, sha256]
            record.write_text(json.dumps(checked), encoding="utf-8")
        except OSError:
            pass                                     # not recorded: it is hashed again next time, nothing worse
    return got


def get_hy(keep_engine=False):
    """Hy-MT3 and its tokenizer (downloaded once, about 4.2 GB). The speech model is let go first, unless keep_engine (a
    live translation: both stay loaded, about 6 GB together, an estimate)."""
    if not keep_engine:
        release_engine()
    take_llm_slot()                                  # one translation model of this size per Mac (LlmSlot)
    return _load_hy()


_LIVE_MODEL = {}             # (translator, repo) -> (model, tokenizer) a live worker loaded: this process's final pass reuses it
_HY_FILES_CHECKED = {}       # {file: path} of HY_FILES once checked in this process (the live prepare thread checks them)


@functools.lru_cache(maxsize=1)
def _load_hy():
    handed = _LIVE_MODEL.pop(("hy", HY), None)       # loaded by this process's live worker: not loaded twice
    if handed:
        return handed
    if HY == HY_DEFAULT:
        from mlx_lm.utils import load_model, load_tokenizer

        # Downloaded (a stage of the job) only when a file is missing; a recording's live worker has fetched them already,
        # so there it is only the check, which says nothing unless the big file was never checked.
        files = dict(_HY_FILES_CHECKED) if {"model.safetensors", "tokenizer.json"} <= set(_HY_FILES_CHECKED) else \
            fetch_hy(stage=not hy_present())
        model, config = load_model(Path(files["model.safetensors"]).parent)
        tok = load_tokenizer(Path(files["tokenizer.json"]).parent, eos_token_ids=config.get("eos_token_id"))
    else:
        from mlx_lm import load

        folder = Path(HY).expanduser()
        if not folder.is_dir() and not model_present(HY):
            text = f"Downloading the translation model {HY} (first time only)"
            ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
        try:
            model, tok = load(str(folder) if folder.is_dir() else HY)
        except ValueError as e:
            if "TokenizersBackend" not in str(e):
                raise
            raise RuntimeError(f"{HY}: its tokenizer_config.json needs transformers 5 ('TokenizersBackend'); put Tencent's "
                               "tokenizer_config.json (https://huggingface.co/tencent/Hy-MT3-7B/blob/main/tokenizer_config.json) "
                               "in its place, or unset MT_HY_MODEL") from e
    _hy_end_tokens(tok)
    return model, tok


def _hy_end_tokens(tok):
    """The answer ends with <|eos|>. Tencent's own config.json names only that one (a copy converted from it too), the
    generation config also <|extra_5|>: both stop the generation, the second when the vocabulary has it."""
    tok.add_eos_token("<|eos|>")
    extra = tok.convert_tokens_to_ids("<|extra_5|>")
    if isinstance(extra, int) and extra != getattr(tok, "unk_token_id", None):
        tok.add_eos_token("<|extra_5|>")


def release_hy():
    import gc
    clear = getattr(_load_hy, "cache_clear", None)
    if clear:
        clear()
    gc.collect()
    _mlx_clear_cache()
    _SLOT.free()


def _warm(paths, stopped=lambda: False):
    """Reads the weights once in 16 MB blocks and drops them (the GIL is released while reading), so that the worker's
    slices find them in the page cache; returns their size in bytes."""
    total = 0
    block = bytearray(16 << 20)
    for path in paths:
        try:
            with open(os.path.realpath(path), "rb", buffering=0) as f:
                while not stopped():
                    n = f.readinto(block)
                    if not n:
                        break
                    total += n
        except OSError:
            pass
    return total


def llm_live_parts(stopped=lambda: False):
    """The live prepare thread's part of loading TranslateGemma or Hy-MT3, with no MLX: the pinned Hy-MT3 files checked
    (once per process; a mismatch is an error here, never a download: see _check_hy_file), the model's folder, its
    tokenizer with its end tokens, and the page cache warmed with its weights. -> (path, tok, bytes)."""
    if TRANSLATOR == "hy" and HY == HY_DEFAULT:
        files = fetch_hy(stage=False, refetch=False)
        _HY_FILES_CHECKED.update(files)
        folder, tok_dir, weights = Path(files["model.safetensors"]).parent, Path(files["tokenizer.json"]).parent, [files["model.safetensors"]]
    else:
        repo = llm_repo()
        folder = Path(repo).expanduser()
        if not folder.is_dir():
            from huggingface_hub import snapshot_download
            folder = Path(snapshot_download(repo, local_files_only=True))
        tok_dir, weights = folder, sorted(str(p) for p in folder.glob("*.safetensors"))
    try:
        config = json.loads((folder / "config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        config = {}
    from mlx_lm.utils import load_tokenizer       # imported on the worker's thread already (LiveTranslator.start)

    try:
        tok = load_tokenizer(tok_dir, eos_token_ids=config.get("eos_token_id"))
    except ValueError as e:
        if "TokenizersBackend" not in str(e):
            raise
        raise RuntimeError(f"{HY}: its tokenizer_config.json needs transformers 5 ('TokenizersBackend'); put Tencent's "
                           "tokenizer_config.json (https://huggingface.co/tencent/Hy-MT3-7B/blob/main/tokenizer_config.json) "
                           "in its place, or unset MT_HY_MODEL") from e
    if TRANSLATOR == "hy":
        _hy_end_tokens(tok)
    else:
        tok.add_eos_token("<end_of_turn>")           # as _load_gemma
    return SimpleNamespace(path=folder, tok=tok, bytes=_warm(weights, stopped) or None)


def llm_live_model(path):
    """On the live worker's thread: the model with lazy weights (mlx-lm builds it, nothing is evaluated yet)."""
    from mlx_lm.utils import load_model

    model, _ = load_model(Path(path), lazy=True)
    return model


def eval_in_slices(model, slice_bytes=None):
    """A generator: the model's weights evaluated in slices of at most slice_bytes (LOAD_SLICE_BYTES), one mx.eval each,
    yielding (bytes done, bytes in all) after each. The same weights as load_model(lazy=False), which evaluates them all
    in one go, so the live worker can decode a chunk between two slices."""
    import mlx.core as mx
    from mlx.utils import tree_flatten

    limit = slice_bytes or LOAD_SLICE_BYTES
    arrays = [a for _, a in tree_flatten(model.parameters())]
    total = sum(int(a.nbytes) for a in arrays)
    group, size, done = [], 0, 0
    for a in arrays:
        if group and size + int(a.nbytes) > limit:
            mx.eval(*group)
            done += size
            yield done, total
            group, size = [], 0
        group.append(a)
        size += int(a.nbytes)
    if group:
        mx.eval(*group)
        done += size
        yield done, total


def _collect(gen):
    """The return value of a step generator, run to its end at once."""
    while True:
        try:
            next(gen)
        except StopIteration as done:
            return done.value


def hy_translate(items, tgt, keep_engine=False, stats=None):
    """(texts, cut): the texts of `items` ((source code, text) pairs, codes from hy_code) in `tgt`, one request per text
    (a long text in pieces of whole sentences), and how many of them had a piece that ran to its token limit (kept: it is
    the best there is). Greedy, with the card's repetition penalty (1.05 over the last 20 tokens) and not its sampling: the
    same line always gives the same text, live, at the end and in a rerun (in a 10-line test meant to provoke loops no
    setting looped, and sampling changed half the lines from run to run). mlx-lm's penalty window holds the last prompt
    token and the reply, not the source text, so a name or a number copied from it is not penalised."""
    from mlx_lm import stream_generate  # noqa: F401  (missing mlx-lm fails here, before the model is loaded)

    model, tok = get_hy(keep_engine)
    _thread_stream()
    decoding = _hy_decoding()
    out, cut = [], 0
    for src, text in items:
        text_out, short = _collect(hy_steps(src, text, tgt, model, tok, stats, decoding))
        cut += short
        out.append(text_out)
    return out, cut


def _hy_decoding():
    from mlx_lm.sample_utils import make_logits_processors

    return dict(logits_processors=make_logits_processors(repetition_penalty=1.05, repetition_context_size=20))


def hy_steps(src, text, tgt, model, tok, stats=None, decoding=None):
    """hy_translate of one text as a generator that yields after each token, for the live worker, which decodes speech
    between two tokens; it returns (text, cut). The same requests with the same arguments in the same order as the
    one-shot path, which is this generator run to its end. stats, when a dict, gets in_tok, out_tok and finish."""
    from mlx_lm import stream_generate

    if untranslatable(text):                         # never sent (the final pass keeps such a line before it gets here)
        _count(stats, "bare")
        return text, False
    decoding = decoding if decoding is not None else _hy_decoding()
    done, short, replied = [], False, False
    for p in _pieces(text, HY_PIECE):
        ids = tok.apply_chat_template([{"role": "user", "content": hy_prompt(p, tgt)}], add_generation_prompt=True)
        budget = hy_budget(len(tok.encode(p, add_special_tokens=False)), tgt)
        if stats is not None:
            stats["in_tok"] = stats.get("in_tok", 0) + len(ids)
        reply, finish = "", None
        for r in stream_generate(model, tok, prompt=ids, max_tokens=budget, **decoding):
            reply += r.text
            finish = r.finish_reason
            if stats is not None:
                stats["out_tok"] = stats.get("out_tok", 0) + 1
            yield
        short = short or finish == "length"
        if stats is not None:
            stats["finish"] = "length" if short else "stop"
        reply = reply.split("<|eos|>")[0].strip()
        kept = not_a_reply(reply, p)
        replied = replied or bool(reply and not kept)
        done.append(kept or p)
    if replied:                                      # counted by text (a line), not by piece
        _count(stats, "replies")
    return ("" if tgt in HY_NO_SPACES else " ").join(done), short


# What a translation model writes instead of a translation when the source is noise ("fi fi fi", a mixed-script
# string, a lone letter or symbol): a request for the text, an apology, a refusal. In one user's meetings TranslateGemma
# and Hy-MT3 wrote "It seems you're encountering a technical issue…" and "Please provide the Romanian text…", in English
# or in the target language (German "Bitte geben Sie …"), and Claude once refused a line. The phrasings of the other
# languages here are the usual ones of such models, not seen in those meetings (1.21.0). Only the start of a reply counts
# (after any punctuation), and not_a_reply also asks for a reply much longer than its source.
CHAT_REPLY_STARTS = {
    "en": (r"it (?:seems|looks|appears) (?:like |that )?(?:you|there|the (?:text|input|message))",
           r"please (?:provide|share|send|enter|paste|type|give)\b", r"could you (?:please )?(?:provide|share)\b",
           r"i(?:['’]m| am) sorry\b", r"sorry,? (?:but )?i\b", r"unfortunately,? (?:i|the (?:text|input))\b", r"as an ai\b",
           r"i (?:cannot|can['’]t|can not|am unable to|['’]m unable to) (?:translate|help|provide)\b",
           r"(?:the|this) (?:text|input) (?:you provided|appears|seems)\b"),
    "de": (r"bitte (?:geben|stellen|senden|schicken|teilen|nennen|übermitteln) sie\b", r"könnten sie (?:bitte |mir )*(?:den|einen|mehr)\b",
           r"es tut mir leid\b", r"entschuldigung,? (?:aber|ich)\b", r"leider (?:kann ich|ist (?:der|dieser) text|verstehe ich)\b",
           r"es (?:scheint|sieht so aus),? (?:als|dass|wie)\b", r"ich kann (?:\w+ ){0,3}nicht (?:übersetzen|helfen)\b",
           r"als (?:ki|künstliche intelligenz|sprachmodell)\b", r"der (?:von ihnen )?(?:bereitgestellte|angegebene|eingegebene) text\b"),
    "ru": (r"пожалуйста,? (?:предоставьте|укажите|пришлите|отправьте|введите|дайте|уточните)\b", r"не могли бы вы\b",
           r"извините,? (?:но|я)\b", r"(?:мне )?жаль,? но\b", r"к сожалению,? (?:я|текст|предоставленный|вы)\b",
           r"похоже,? (?:что )?(?:вы|текст|сообщение|ввод)\b", r"я не (?:могу|в состоянии) (?:перевести|помочь)\b",
           r"как (?:ии|искусственный интеллект|языковая модель)\b", r"(?:предоставленный|данный|ваш) текст (?:не|кажется|похож)\b"),
    "uk": (r"будь ласка,? (?:надайте|вкажіть|надішліть|введіть|уточніть)\b", r"чи не могли б ви\b", r"вибачте,? (?:але|я)\b",
           r"на жаль,? (?:я|текст|ви)\b", r"схоже,? (?:що )?(?:ви|текст)\b", r"я не можу (?:перекласти|допомогти)\b"),
    "fr": (r"veuillez (?:me )?(?:fournir|indiquer|préciser|envoyer|saisir|communiquer)\b",
           r"pourriez-vous (?:me )?(?:fournir|donner|préciser|indiquer)\b", r"(?:je suis )?désolée?,? (?:mais|je)\b",
           r"il semble que (?:vous|le texte|votre)\b", r"je ne (?:peux|suis) pas (?:traduire|vous aider|en mesure)\b",
           r"en tant qu(?:e |['’])(?:ia|intelligence artificielle|modèle)\b", r"le texte (?:que vous avez fourni|fourni|semble)\b"),
    "es": (r"por favor,? (?:proporciona|proporcione|indica|indique|envía|envíe|comparte|comparta|introduce|introduzca)\b",
           r"podrías? (?:proporcionar(?:me)?|darme|indicar(?:me)?)\b", r"lo siento,? (?:pero|no)\b",
           r"parece que (?:usted|tú|el texto|no hay)\b", r"no puedo (?:traducir|ayudar)\b",
           r"como (?:una )?(?:ia|inteligencia artificial|modelo de lenguaje)\b", r"el texto (?:proporcionado|que (?:has|ha) proporcionado)\b"),
    "it": (r"per favore,? (?:fornisci|fornisca|indica|indichi|invia|inserisci)\b", r"potresti (?:fornire|fornirmi|darmi|indicare)\b",
           r"mi dispiace,? (?:ma|non)\b", r"sembra che (?:tu|lei|il testo)\b", r"non posso (?:tradurre|aiutare)\b",
           r"come (?:un['’] ?)?(?:ia|intelligenza artificiale)\b"),
    "pt": (r"por favor,? (?:forneça|forneca|envie|indique|informe|compartilhe|partilhe)\b", r"poderia (?:me )?(?:fornecer|indicar|enviar)\b",
           r"desculpe,? (?:mas|não)\b", r"lamento,? mas\b", r"parece que (?:você|o texto)\b", r"não (?:posso|consigo) traduzir\b",
           r"como (?:uma )?(?:ia|inteligência artificial)\b"),
    "ro": (r"vă rog(?: să)? (?:furniza[țţt]i|oferi[țţt]i|trimite[țţt]i|introduce[țţt]i|preciza[țţt]i)\b", r"(?:îmi|ne) pare rău\b",
           r"se pare că (?:a[țţt]i|textul|nu)\b", r"nu pot (?:traduce|ajuta)\b"),
}
CHAT_REPLY = re.compile(r"^\W*(?:" + "|".join(p for starts in CHAT_REPLY_STARTS.values() for p in starts) + ")", re.I)
# A line with fewer than TR_MIN_LETTERS letters (_letters: Han, kana and Hangul count 2.5, so a one-character Chinese word
# is sent) is never sent to a translator and stays as it is (1.21.0): of the 9 chat replies and refusals in those
# meetings, 8 answered such a source line ("'", "%", "T", a lone combining mark). A real one-letter line ("Я", "O!")
# stays untranslated too; a line of digits reads the same in the translation.
TR_MIN_LETTERS = 2


def untranslatable(text):
    """Whether a line is kept as it is and never sent to a translator: fewer than TR_MIN_LETTERS letters (_letters)."""
    return _letters(text) < TR_MIN_LETTERS


def _count(stats, key):
    """One more `key` in a translator's stats dict, when the caller gave one."""
    if stats is not None:
        stats[key] = stats.get(key, 0) + 1


def reply_note(count, model, target):
    """The note on the lines a translator answered with a chat reply (not_a_reply): they are kept in the original."""
    one = count == 1
    return (f"{count} line{'' if one else 's'} came back from {model} as a reply instead of a translation into {target} "
            f"(\"Please provide the text…\"): {'it was' if one else 'they were'} kept in the original")


def not_a_reply(reply, source):
    """The model's reply for one piece, or "" when it is a chat answer instead of a translation (CHAT_REPLY, and at least
    twice as long as the source and 20 letters more: a real "I'm sorry, but I can't come" stays). The caller then keeps
    the source, as for an empty reply. Letters as _letters counts them (1.21.0): a Han, kana or Hangul character counts
    2.5, so the English translation of a long Chinese line that starts "I'm sorry" is not taken for a reply."""
    n = _letters
    if CHAT_REPLY.match(reply) and not CHAT_REPLY.match(source) and n(reply) >= 2 * n(source) + 20:
        return ""
    return reply


def _pieces(text, limit):
    """A text in pieces of at most `limit` characters, of whole sentences where it can (a longer sentence at words): one
    request each to TranslateGemma or Hy-MT3."""
    if len(text) <= limit:
        return [text]
    units = []
    for sentence in sentences(text):
        sentence = sentence.strip()
        while len(sentence) > limit:                 # one sentence too long for a request: cut at the last space before the limit
            cut = sentence.rfind(" ", 0, limit)
            cut = cut if cut > 0 else limit
            units.append(sentence[:cut].strip())
            sentence = sentence[cut:].strip()
        if sentence:
            units.append(sentence)
    pieces, piece = [], ""
    for unit in units:
        if piece and len(piece) + 1 + len(unit) > limit:
            pieces.append(piece)
            piece = ""
        piece = f"{piece} {unit}" if piece else unit
    if piece:
        pieces.append(piece)
    return pieces


GEMMA_PIECE = 1500    # characters per request: the model takes 2K tokens of input; a longer text goes sentence by sentence


def gemma_translate(items, tgt, keep_engine=False, stats=None):
    """The texts of `items` ((source code, text) pairs, codes from gemma_code) in `tgt`, one request per text (a long
    text in pieces of whole sentences)."""
    from mlx_lm import stream_generate  # noqa: F401  (missing mlx-lm fails here, before the model is loaded)

    model, tok = get_gemma(keep_engine)
    _thread_stream()
    return [_collect(gemma_steps(src, text, tgt, model, tok, stats)) for src, text in items]


def gemma_steps(src, text, tgt, model, tok, stats=None):
    """gemma_translate of one text as a generator that yields after each token (see hy_steps); it returns the text.
    stream_generate's pieces joined are what mlx-lm 0.29.1's generate() returns (its body is that concatenation)."""
    from mlx_lm import stream_generate

    if untranslatable(text):                         # never sent (the final pass keeps such a line before it gets here)
        _count(stats, "bare")
        return text
    done, replied = [], False
    for p in _pieces(text, GEMMA_PIECE):
        msgs = [{"role": "user", "content": [{"type": "text", "source_lang_code": src, "target_lang_code": tgt, "text": p}]}]
        ids = tok.apply_chat_template(msgs, add_generation_prompt=True)
        if stats is not None:
            stats["in_tok"] = stats.get("in_tok", 0) + len(ids)
        reply, finish = "", None
        for r in stream_generate(model, tok, prompt=ids, max_tokens=min(2048, 2 * len(ids) + 64)):
            reply += r.text
            finish = getattr(r, "finish_reason", None)
            if stats is not None:
                stats["out_tok"] = stats.get("out_tok", 0) + 1
            yield
        if stats is not None:
            stats["finish"] = "length" if finish == "length" else "stop"
        reply = reply.split("<end_of_turn>")[0].strip()
        kept = not_a_reply(reply, p)
        replied = replied or bool(reply and not kept)
        done.append(kept or p)
    if replied:                                      # counted by text (a line), not by piece
        _count(stats, "replies")
    return ("" if tgt.split("-")[0] in ("zh", "ja", "th") else " ").join(done)


def gemma_pair(lang, target, source=None):
    """(source code, target code) when TranslateGemma takes a line in `lang` (or `source` for an untagged one) into
    `target`, else None."""
    src, tgt = gemma_code(lang or source), gemma_code(target)
    return (src, tgt) if src and tgt else None


def same_language(src, tgt):
    """A line already in the target: pt and pt-BR count as the same (as NLLB's codes do); zh and zh-TW do not (Whisper's
    one Chinese is turned into Traditional Chinese, as NLLB does)."""
    if src == tgt:
        return True
    return src.split("-")[0] == tgt.split("-")[0] and src.split("-")[0] != "zh"


# TranslateGemma and Hy-MT3 go the same ways (a line each, the rest to NLLB, a log, the live pass); these say which of the
# two the run has chosen. They read TRANSLATOR when called (--translator sets it in main(), the tests with monkeypatch).
LLMS = ("gemma", "hy")       # the offline translators that run on the Apple GPU through mlx-lm


def llm_on():
    return TRANSLATOR in LLMS


def llm_repo():
    return HY if TRANSLATOR == "hy" else GEMMA


def llm_label():
    return "Hy-MT3" if TRANSLATOR == "hy" else "TranslateGemma"


def llm_outside():
    """The words for a line the model does not take ("1 in a language … go to NLLB")."""
    return "Hy-MT3 does not support" if TRANSLATOR == "hy" else "TranslateGemma was not evaluated on"


def llm_size():
    return "about 4.2 GB" if TRANSLATOR == "hy" else "about 7 GB"


def llm_code(name):
    return hy_code(name) if TRANSLATOR == "hy" else gemma_code(name)


def llm_pair(lang, target, source=None):
    return hy_pair(lang, target, source) if TRANSLATOR == "hy" else gemma_pair(lang, target, source)


def llm_model_name():
    """The model's name in a log's file name: a local folder (MT_HY_MODEL) by its own name and 8 characters of its full
    path's hash, as the full path could make the file name longer than a file system allows, and two folders of the same
    name (a 4-bit and an 8-bit copy) must not reuse each other's lines."""
    folder = Path(HY).expanduser()
    if TRANSLATOR == "hy" and folder.is_dir():
        return f"{folder.name}-{hashlib.sha1(str(folder.resolve()).encode('utf-8')).hexdigest()[:8]}"
    return llm_repo()


def get_llm(keep_engine=False):
    return get_hy(keep_engine) if TRANSLATOR == "hy" else get_gemma(keep_engine)


def release_llm():
    release_hy() if TRANSLATOR == "hy" else release_gemma()


def llm_translate(items, tgt, keep_engine=False, stats=None):
    """(texts, cut) as hy_translate, with the chosen model (TranslateGemma's replies are never counted as cut)."""
    if TRANSLATOR == "hy":
        return hy_translate(items, tgt, keep_engine, stats)
    return gemma_translate(items, tgt, keep_engine, stats), 0


def claude_label():
    """The Claude model and effort of this run as a log or telemetry says it: "claude-opus-5-6", "claude-opus-5-6 max"."""
    return CLAUDE + (f" {CLAUDE_EFFORT}" if CLAUDE_EFFORT else "")


def claude_by():
    """What a Claude translation of this run is labelled with (tr_by, and the cache key unless it is "claude"): "claude"
    for the default model at its own default effort, as every Claude translation was before 1.22.0, else claude_label().
    So a live line, or a cached translation, is reused only when the same model at the same effort made it."""
    return "claude" if (CLAUDE, CLAUDE_EFFORT) == (CLAUDE_DEFAULT, "") else claude_label()


def line_translator(lang, target, offline, source=None):
    """Which model translates a line into `target`: Claude (claude_by: the model and the effort), NLLB, TranslateGemma
    or Hy-MT3 (which give a line outside their languages to NLLB). A live translation is reused at the end only when the
    same model made it. In business use a line that would go to NLLB has none (None): no translation NLLB made is reused
    then either."""
    if not offline:
        return claude_by()
    if llm_on() and llm_pair(lang, target, source):
        return llm_repo()
    return None if business_use() else NLLB


def languages_named(lines, source=None):
    """The languages of `lines` as words for a note ("Yoruba, Bosnian"): Whisper's English name, else the tag as it is;
    a line without a tag (and no --from) is "untagged: give the language with --from". Each once, in order."""
    names = []
    for l in lines:
        tag = l.get("lang") or source
        alias = (WHISPER_NAMES.get(whisper_code(tag) if tag else None) or "").split("|")[0]
        name = alias.title() if alias else tag or "untagged: give the language with --from"
        if name not in names:
            names.append(name)
    return ", ".join(names)


def business_target_problem(targets):
    """Business use: the refusal (without "error: ") of offline targets the chosen model cannot produce, which NLLB-200
    would have taken (_need_key stops first, as in personal use, on a name no offline translator knows); None when it
    produces every one."""
    lacking = [t for t in targets if not llm_code(t)]
    if not lacking:
        return None
    other, other_code = ("gemma", gemma_code) if TRANSLATOR == "hy" else ("hy", hy_code)
    also = f" or with --translator {other}" if all(other_code(t) for t in lacking) else ""   # mlx-lm is here (_need_key)
    return (f"{llm_outside()} {', '.join(lacking)}, and {NLLB_NOT_USED}. Translate into "
            f"{'it' if len(lacking) == 1 else 'them'} with Claude (leave out --offline){also}.")


SENTENCE_END =re.compile(r"(?<=[.!?\u2026])\s+|(?<=[\u3002\uff01\uff1f])")      # . ! ? ... and CJK 。！？
NO_SPACES = {"zho_Hans", "zho_Hant", "yue_Hant", "jpn_Jpan", "tha_Thai", "khm_Khmr", "lao_Laoo", "mya_Mymr"}


# Words after which a full stop does not end a sentence (en, de, ru); a single letter (an initial) and a number also do not.
ABBREVIATIONS = {"dr", "mr", "mrs", "ms", "prof", "st", "no", "vs", "etc", "jr", "sr", "inc", "ltd", "co", "fig", "approx", "dept",
                 "e.g", "i.e", "a.m", "p.m", "u.s", "d.c", "z.b", "bzw", "usw", "ca", "evtl", "ggf", "nr", "str", "tel", "u.a", "d.h",
                 "т.е", "т.д", "т.п", "т.к", "г", "ул", "д", "тел", "др", "см", "напр", "им", "стр"}


def sentences(text):
    """NLLB drops or cuts sentences when a line holds several, so lines are translated one sentence at a time. A full
    stop after an abbreviation, an initial or a number, or one followed by a lowercase word, does not end a sentence."""
    pieces, start = [], 0
    for m in SENTENCE_END.finditer(text):
        before = text[start:m.start()]
        after = text[m.end():]
        last = before.rstrip().split()[-1].rstrip(".!?\u2026").lower() if before.strip() else ""
        if before.rstrip().endswith(".") and (
                last in ABBREVIATIONS or len(last) == 1 or last.replace(",", "").isdigit() or (after[:1].islower())):
            continue
        if before.strip():
            pieces.append(before)
        start = m.end()
    tail = text[start:]
    if tail.strip():
        pieces.append(tail)
    return [p for p in pieces if p.strip()] or [text]


def tidy(text, tgt):
    """NLLB sometimes puts punctuation in tokens of its own ("Hello , my friends ."); close those gaps. French keeps its
    space before ? ! : ; and the languages written without spaces are left alone."""
    return text if tgt in NO_SPACES or tgt == "fra_Latn" else re.sub(r"\s+([,.;:!?\u2026])", r"\1", text)


def _translation_log(checkpoint, tgt, lines):
    """Where the pieces of a translation are kept as they are made (a rerun after a crash reuses them), or None."""
    if not checkpoint:
        return None
    # The key holds each line's language ("Gift" in English is not "Gift" in German) and its sentences as this version cuts
    # them: a log from a version that cut sentences differently is not reused (its records are numbered by sentence).
    digest = hashlib.sha1(json.dumps([[l.get("lang"), sentences(l["text"]) if "text" in l else None] for l in lines],
                                     ensure_ascii=False).encode("utf-8")).hexdigest()[:16]
    folder = Path(checkpoint) / "translations"
    folder.mkdir(parents=True, exist_ok=True)
    return folder / translation_log_name(tgt, NLLB, digest)


def translation_log_name(tgt, model, digest):
    """The file name of a translation's log in the data folder's translations\\ (NLLB's, TranslateGemma's, Hy-MT3's)."""
    return f"{tgt}-{model.replace('/', '_')}-{digest}.jsonl"


def translate_offline(doc, target, source=None, checkpoint=None, live=None, done_label="translated live"):
    """Translate every line with the local model. A line is read as the language it is tagged with (source for
    untagged lines); lines already in the target language, or of an unknown language, stay as they are. With a checkpoint
    folder every finished batch is written down, so a run cut short goes on where it stopped. `live` holds the lines
    translated already ({line index: text}, live, or by TranslateGemma or Hy-MT3: `done_label` says which in the note):
    they are taken as they are, and the model is loaded only when a line is left for it."""
    hand_over_idle_llm()                               # NLLB does not need a TranslateGemma or Hy-MT3 kept from a file before
    tgt = nllb_code(target)
    lines = doc["lines"]
    live = live or {}
    log = _translation_log(checkpoint, tgt, lines)
    earlier = {}
    if log and log.exists():
        for raw in log.read_text(encoding="utf-8").splitlines():
            try:
                rec = json.loads(raw)
                earlier[(rec["i"], rec["n"])] = rec["text"]
            except Exception:
                pass
    out = [l.get("text") for l in lines]         # a note line has no text and stays None
    parts = {}                                   # line index -> translated sentences
    groups, unknown, untagged = {}, 0, 0         # source language -> [(line index, sentence number, sentence)]
    bare = 0
    for i, l in enumerate(lines):
        if "text" not in l:
            continue
        if i in live:
            out[i] = live[i]
            continue
        if untranslatable(l["text"]):                # never sent: kept as it is
            bare += 1
            continue
        src = nllb_code(l.get("lang") or source)
        if not src:
            unknown += 1
            untagged += not l.get("lang")         # a line without a language tag: --from would have named it
        elif src != tgt:
            pieces = sentences(l["text"])
            parts[i] = [earlier.get((i, n)) for n in range(len(pieces))]
            groups.setdefault(src, []).extend((i, n, piece) for n, piece in enumerate(pieces) if (i, n) not in earlier)
    if earlier:
        note(f"Going on from an earlier run: {len(earlier)} translated sentences reused")
    if groups:
        pause_for_recording()                        # another process records: wait until it has ended, then load
    translator, tok = get_nllb() if groups else (None, None)       # nothing left for the model: it is not loaded
    # A sentence longer than the model likes is cut at clause punctuation (then by length) and translated in pieces.
    expanded = {}
    piece_total = {}                                 # (line, sentence) -> how many pieces it was cut into
    for src, items in groups.items():
        for i, n, piece in items:
            cut = split_long(piece, tok)
            piece_total[(i, n)] = len(cut)
            for k, part in enumerate(cut):
                expanded.setdefault(src, []).append((i, n, k, part))
    groups = expanded
    pieces_out = {}                                  # (line, sentence) -> {k: text}
    short = set()                                    # lines whose translation came back much shorter than their text
    batches = sum((len(items) + 15) // 16 for items in groups.values())
    done = 0
    handle = open(log, "a", encoding="utf-8") if log else None
    for src, items in groups.items():
        for start in range(0, len(items), 16):
            batch = items[start:start + 16]
            pause_for_recording()                    # between two batches: NLLB's threads would take the CPU from it
            done += 1
            if EVENTS:
                ev("PROG", done, batches)
            encoded = [tok.encode(piece, add_special_tokens=False).tokens[:400] for _, _, _, piece in batch]
            tokens = [[src] + e + ["</s>"] for e in encoded]
            longest = max(len(e) for e in encoded)
            results = translator.translate_batch(tokens, target_prefix=[[tgt]] * len(batch), beam_size=4,
                                                 max_decoding_length=min(512, 2 * longest + 16))
            for (i, n, k, piece), e, r in zip(batch, encoded, results):
                hyp = r.hypotheses[0][1:]                                  # [1:] drops the target-language token
                ids = [tok.token_to_id(t) for t in hyp]
                text = tidy(tok.decode([x for x in ids if x is not None], skip_special_tokens=True).strip(), tgt) or piece
                if len(e) >= 8 and len(hyp) < 0.4 * len(e):
                    short.add(i)
                pieces_out.setdefault((i, n), {})[k] = text
            # join the pieces of a sentence once all of them are translated (only the sentences this batch touched)
            for (i, n) in dict.fromkeys((i, n) for i, n, _, _ in batch):
                parts_k = pieces_out[(i, n)]
                if parts[i][n] is None and len(parts_k) == piece_total[(i, n)]:
                    joined = ("" if tgt in NO_SPACES else " ").join(parts_k[k] for k in sorted(parts_k))
                    parts[i][n] = joined
                    del pieces_out[(i, n)]
                    if handle:
                        handle.write(json.dumps({"i": i, "n": n, "text": joined}, ensure_ascii=False) + "\n")
            if handle:
                handle.flush()
    if handle:
        handle.close()
    for i, pieces in parts.items():
        out[i] = ("" if tgt in NO_SPACES else " ").join(p if p is not None else "" for p in pieces)
    translated = len(parts)
    same = sum(1 for i, l in enumerate(lines) if "text" in l and i not in live and not untranslatable(l["text"])
               and nllb_code(l.get("lang") or source) == tgt)
    note(f"Translated {translated} line(s) into {target}" + (f"; {len(live)} {done_label}" if live else "")
         + (f"; {same} already in {target}" if same else "")
         + (f"; {bare} with fewer than {TR_MIN_LETTERS} letters kept as they are" if bare else "")
         + (f"; {unknown} of unknown language kept as they are" + (" (give the language with --from)" if untagged and not source else
                                                                   " (a language the offline model does not have)" if not untagged else "") if unknown else "")
         + (f"; {len(short)} came back much shorter than the original and may be incomplete" if short else ""))
    return out


def split_long(piece, tok, limit=200):
    """A sentence over `limit` tokens is cut at clause punctuation near the middle, then by length, so nothing is
    dropped by the model's input limit (it was trained on at most 512 tokens and tends to shorten long inputs)."""
    if len(tok.encode(piece, add_special_tokens=False).tokens) <= limit:
        return [piece]
    cuts = [m.end() for m in re.finditer(r"[,;:\u2014\u2013)]\s+|\s[-\u2013]\s", piece)]
    middle = len(piece) / 2
    if cuts:
        at = min(cuts, key=lambda c: abs(c - middle))
        if 0 < at < len(piece):
            return split_long(piece[:at].rstrip(), tok, limit) + split_long(piece[at:].lstrip(), tok, limit)
    words = piece.split()
    if len(words) < 2:
        return [piece]
    half = len(words) // 2
    return split_long(" ".join(words[:half]), tok, limit) + split_long(" ".join(words[half:]), tok, limit)


def claude_message(client, content):
    """One request to Claude (CLAUDE) with `content` as the user's message, at CLAUDE_EFFORT when one is chosen (none is
    sent otherwise: the model's own default). At xhigh and max the reply gets room for CLAUDE_LONG_TOKENS, since the
    thinking counts toward max_tokens, and is streamed, then read whole (get_final_message). A network failure is a
    RuntimeError that says what to check, and so is an anthropic package too old to send an effort (before 0.78)."""
    import anthropic

    kwargs = dict(model=CLAUDE, max_tokens=CLAUDE_TOKENS, messages=[{"role": "user", "content": content}])
    if CLAUDE_EFFORT:
        kwargs["output_config"] = {"effort": CLAUDE_EFFORT}
    try:
        if CLAUDE_EFFORT in CLAUDE_LONG_EFFORTS:
            with client.messages.stream(**{**kwargs, "max_tokens": CLAUDE_LONG_TOKENS}) as stream:
                return stream.get_final_message()
        return client.messages.create(**kwargs)
    except TypeError as e:                           # "unexpected keyword argument 'output_config'": an SDK before 0.78
        if "output_config" not in str(e):
            raise
        raise RuntimeError(f"the installed anthropic package is too old to send an effort (--claude-effort {CLAUDE_EFFORT}): "
                           "it needs 0.78 or newer. Run pip install -U \"anthropic>=0.78\" with the Python that runs mt.py, "
                           "or leave the effort at the model's default") from e
    except anthropic.APIConnectionError as e:
        # The SDK's own text is just "Connection error."; the real reason (DNS, certificate, proxy, timeout) is the cause.
        why = e.__cause__ or e
        raise RuntimeError(f"cannot reach the Claude API: {type(why).__name__}: {why}. The transcript is saved; "
                           f"check the network, VPN or proxy and run the translation again, or use --offline") from e


def claude_translate(client, target, texts, stats=None):
    """One request to Claude (claude_message: the chosen model and effort) for a list of texts: ({n: translation},
    complete); a text that did not come back is missing from the dict (the caller keeps the original and says so). A
    text with too few letters (untranslatable) is not sent and comes back as it is; a chat reply instead of a translation
    (not_a_reply) gives the original back. stats, when a dict, counts both ("bare", "replies")."""
    got = {}
    sent = []                                        # the texts sent, as (index in texts, text)
    for n, t in enumerate(texts):
        if untranslatable(t):
            got[str(n)] = t
            _count(stats, "bare")
        else:
            sent.append((n, t))
    if not sent:
        return got, True
    body = "\n".join(f"{k}|{t}" for k, (_, t) in enumerate(sent))
    msg = claude_message(client, f"Translate each numbered line into {target}. Output exactly one line per input, "
                                 f"in the form N|translation, nothing else. If a line is already in {target}, "
                                 f"copy it unchanged.\n\n{body}")
    # The reply is a list of blocks, and the first is not always the text: a model that thinks (Sonnet 5.5, the default,
    # decides for itself when to; Sonnet 5.6 and Opus 5.6 always do) puts a thinking block first, which has no `text`.
    # The lines are in the text blocks.
    reply = "".join(b.text for b in msg.content if b.type == "text")
    back = dict(re.findall(r"^(\d+)\|(.*)$", reply, re.M))
    cut_off = msg.stop_reason in ("max_tokens", "refusal")
    if cut_off and back:                             # stopped early (the token limit, a refusal): the last line may be cut
        back.pop(max(back, key=int))
    for k, (n, t) in enumerate(sent):
        if str(k) not in back:
            continue
        text = back[str(k)]
        if text and not not_a_reply(text, t):        # a chat reply: the original stays
            _count(stats, "replies")
            text = t
        got[str(n)] = text
    return got, not cut_off and all(str(n) in got for n in range(len(texts)))


def tr_made_by(line, target):
    """The model that made a live line's `tr[target]`: `tr_by` (Claude, NLLB, TranslateGemma or Hy-MT3), or before
    1.10.0's TranslateGemma `tr_offline` alone."""
    return (line.get("tr_by") or {}).get(target) or (NLLB if line.get("tr_offline") else "claude")


def made_by_nllb(by):
    """Whether `by`, the model a translation names (tr_made_by), is NLLB-200: the MT_NLLB_MODEL of this run, or any model
    with "nllb" in its repo id or folder name. tr_by keeps the MT_NLLB_MODEL of the run that translated, so a translation
    by another copy (JustFrederik/nllb-200-distilled-600M-ct2-int8, a local folder of NLLB-200) is NLLB-200's too in a
    later business-use run with the default. A non-NLLB model named so would lose its translation there: it is made again,
    or the line stays in the original."""
    return bool(by) and (by == NLLB or "nllb" in by.lower())


def without_nllb_translations(lines):
    """Business use: the lines without the translations NLLB-200 made (made_by_nllb, whichever copy of NLLB-200), which a
    live run of personal use kept in its checkpoint; a run that goes on from it neither shows them (@@LINE) nor keeps them
    (transcript.json). The other translations stay. Personal use: the lines as they are."""
    if not business_use():
        return lines
    out = []
    for line in lines:
        tr = line.get("tr") or {}
        nllb = {t for t in tr if made_by_nllb(tr_made_by(line, t))}
        if not nllb:
            out.append(line)
            continue
        kept = {t: v for t, v in tr.items() if t not in nllb}
        clean = {k: v for k, v in line.items() if k not in ("tr", "tr_by", "tr_of", "tr_offline")}
        if kept:                                       # each kept one's model named, as tr_offline (all NLLB's) goes
            clean.update(tr=kept, tr_by={t: tr_made_by(line, t) for t in kept})
            if "tr_of" in line:
                clean["tr_of"] = line["tr_of"]
        out.append(clean)
    return out


def translated_live(lines, target, offline, source=None):
    """{line index: text} of the lines a live run translated into `target` with the model the final pass would use for
    them (tr_made_by) and whose text is still the one translated (`tr_of`): a line the final pass changed (echo trimmed,
    decoded again) is translated anew. The exact model, not its family: a line another copy of NLLB-200 made is made
    again by this run's. In business use no line NLLB-200 made is reused, whichever copy made it: line_translator gives
    no model (None) for a line that would go to NLLB, and Claude's label (claude_by) or the 7B model's repo for the
    others."""
    return {i: l["tr"][target] for i, l in enumerate(lines)
            if "text" in l and target in (l.get("tr") or {}) and l.get("tr_of") == l["text"]
            and tr_made_by(l, target) == line_translator(l.get("lang"), target, offline, source)}


def _llm_log(checkpoint, tgt, lines):
    """Where TranslateGemma's or Hy-MT3's lines are kept as they are made (a rerun after a crash reuses them), or None."""
    if not checkpoint:
        return None
    digest = hashlib.sha1(json.dumps([[l.get("lang"), l.get("text")] for l in lines], ensure_ascii=False).encode("utf-8")).hexdigest()[:16]
    folder = Path(checkpoint) / "translations"
    folder.mkdir(parents=True, exist_ok=True)
    return folder / translation_log_name(tgt, llm_model_name(), digest)


def translate_llm_doc(doc, target, source=None, checkpoint=None, live=None):
    """Every line with TranslateGemma or Hy-MT3 (the chosen one), one line per request; a line already in the target
    stays as it is; a line of a language outside the model's (or untagged without --from) goes to NLLB, which the note
    counts. With a checkpoint folder each translated line is written down, so a run cut short goes on where it stopped.
    `live` holds the lines the model translated live ({line index: text}). In business use NLLB takes nothing: those
    lines are kept in the original, and the note says which languages and why."""
    lines, live = doc["lines"], dict(live or {})
    tgt = llm_code(target)
    if not tgt and business_use():                    # refused before any work (_need_key); a path that missed it fails
        raise BusinessUseError(business_target_problem([target]))
    if not tgt:                                       # a target outside the model's languages: all of it is NLLB's
        note(f"{target} is not among {llm_label()}'s languages: NLLB translates it")
        return translate_offline(doc, target, source, checkpoint, live=live) if live else translate_offline(doc, target, source, checkpoint)
    log = _llm_log(checkpoint, tgt, lines) if tgt else None
    earlier = {}
    if log and log.exists():
        for raw in log.read_text(encoding="utf-8").splitlines():
            try:
                rec = json.loads(raw)
                earlier[rec["i"]] = rec["text"]
            except Exception:
                pass                                  # a record cut short by the crash
    done, todo, same, reused = dict(live), [], 0, 0
    bare = replies = 0
    for i, l in enumerate(lines):
        if "text" not in l or i in done:
            continue
        if untranslatable(l["text"]):
            done[i] = l["text"]                       # never sent: kept as it is
            bare += 1
            continue
        pair = llm_pair(l.get("lang"), target, source)
        if not pair:
            continue                                  # NLLB's, below
        if same_language(*pair):
            done[i] = l["text"]
            same += 1
        elif i in earlier:
            done[i] = earlier[i]
            reused += 1
        else:
            todo.append((i, pair[0]))
    if reused:
        note(f"Going on from an earlier run: {reused} lines translated by {llm_label()} reused")
    if todo:
        release_engine()                              # once: the speech model is not needed any more
    handle = open(log, "a", encoding="utf-8") if log and todo else None
    cut = 0                                           # lines with a piece that ran to the token limit (Hy-MT3)
    sampler = SysSampler()
    loaded = _SLOT.held                               # the model is loaded already (an earlier file or target of this job)
    try:
        for k, (i, src) in enumerate(todo, 1):
            pause_for_recording(sampler)              # another process records: wait until it has ended (the model is let
            if EVENTS:                                # go meanwhile if that recording waits for it)
                ev("PROG", k, len(todo))
            if (k > 1 or loaded) and live_waiting():  # a live recording waits for the one translation model: hand it over
                let_llm_go()                          # also a model the live worker of this process handed on
                text = "Paused: the recording in progress translates live (one translation model at a time)"
                ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
                while live_waiting():                 # until the recording has the slot (it stops wanting it then)
                    time.sleep(0.5)
                _SLOT.take()                          # back when the recording ends; the lines so far are in the log
                text = f"Translating to {target}"
                ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
            stats, t0 = {}, time.monotonic()
            texts, n = llm_translate([(src, lines[i]["text"])], tgt, keep_engine=True, stats=stats)
            took = time.monotonic() - t0
            done[i], cut = texts[0], cut + n
            replies += bool(stats.get("replies"))
            if handle:
                handle.write(json.dumps({"i": i, "text": done[i]}, ensure_ascii=False) + "\n")
                handle.flush()
            if EVENTS:
                stat("tr", src="final", track=0, t=lines[i].get("t"), target=target, model=TRANSLATOR, lines=1,
                     ms=int(took * 1000), in_tok=stats.get("in_tok"), out_tok=stats.get("out_tok"),
                     tps=stats["out_tok"] / took if stats.get("out_tok") and took > 0 else None, finish=stats.get("finish"),
                     queue=len(todo) - k)
                if sampler.due():
                    sampler.send(**{"yield": False})  # true only while paused (pause_for_recording)
    finally:
        if handle:
            handle.close()
    spoken = sum(1 for l in lines if "text" in l)
    rest = spoken - len(done)
    business = business_use()
    names = languages_named([l for i, l in enumerate(lines) if "text" in l and i not in done], source) if rest and business else ""
    if rest and not (todo or reused or live or same or bare):  # not "Translated 0 line(s) … with Hy-MT3"
        note(f"None of the {rest} line(s) is in one of {llm_label()}'s languages ({names}): they are kept in the original, "
             "as NLLB-200 is not used in business use" if business else
             f"None of the {rest} line(s) is in one of {llm_label()}'s languages: NLLB translates them into {target}")
    else:
        note(f"Translated {len(todo) + reused} line(s) into {target} with {llm_label()}"
             + (f"; {len(live)} translated live" if live else "") + (f"; {same} already in {target}" if same else "")
             + (f"; {bare} with fewer than {TR_MIN_LETTERS} letters kept as they are" if bare else "")
             + ((f"; {rest} line(s) in a language {llm_outside()} ({names}) are kept in the original: NLLB-200 is not "
                 "used in business use" if business else f"; {rest} in a language {llm_outside()} go to NLLB") if rest else "")
             + (f"; {cut} line(s) ran to the token limit and may be cut short or repeat" if cut else ""))
    if replies:
        note(reply_note(replies, llm_label(), target))
    if not rest or business:                          # business use: the lines NLLB would take stay in the original
        return [done.get(i, l.get("text")) for i, l in enumerate(lines)]
    let_llm_go()                                      # room for NLLB; also a model the live worker handed on and nobody used
    try:
        return translate_offline(doc, target, source, checkpoint, live=done,
                                 done_label=f"done before (by {llm_label()}, live, or already in {target})")
    except Exception as e:                            # NLLB not here (no network): the model's lines are not lost
        note(f"NLLB could not translate the {rest} line(s) {llm_label()} does not cover ({type(e).__name__}: {e}); they are "
             f"kept in the original, and the translation is made again next time")
        doc.setdefault("_incomplete", set()).add(target)
        return [done.get(i, l.get("text")) for i, l in enumerate(lines)]


def translate(doc, target, offline=False, source=None, checkpoint=None):
    """The target's text for every line (None for a note), cached in the doc by language code and model. A line
    translated live (`tr` on the line, made the same way) is not translated again. In business use a translation by
    TranslateGemma or Hy-MT3 has a key of its own: one made in personal use may hold NLLB's lines, and one made in business
    use keeps some lines in the original. Claude's key is the target alone for the default model at its default effort
    (as before 1.22.0), else the target and claude_by(): another model or effort translates anew."""
    if offline and llm_on():
        key = f"{llm_code(target) or nllb_code(target) or target} [{llm_repo()}]" + (" business" if business_use() else "")
    elif offline:
        key = f"{nllb_code(target) or target} [{NLLB}]"
    else:
        key = target if claude_by() == "claude" else f"{target} [{claude_by()}]"
    cached = doc["translations"].get(key)
    if cached:
        return cached
    done = translated_live(doc["lines"], target, offline, source)
    if offline and llm_on():
        out = translate_llm_doc(doc, target, source, checkpoint, live=done)
        if target not in (doc.pop("_incomplete", None) or ()):     # a part left in the original is not kept as done
            doc["translations"][key] = out
        return out
    if offline:
        out = translate_offline(doc, target, source, checkpoint, live=done) if done else translate_offline(doc, target, source, checkpoint)
        doc["translations"][key] = out
        return out
    import anthropic

    client, complete, stats = anthropic.Anthropic(), True, {}
    out = [None] * len(doc["lines"])
    for i, text in done.items():
        out[i] = text
    spoken = [(i, l) for i, l in enumerate(doc["lines"]) if "text" in l and i not in done]    # note lines are not translated
    for start in range(0, len(spoken), BATCH):
        batch = spoken[start:start + BATCH]
        if EVENTS:
            ev("PROG", start // BATCH + 1, (len(spoken) + BATCH - 1) // BATCH)
        got, whole = claude_translate(client, target, [l["text"] for _, l in batch], stats)
        if not whole:
            complete = False
            missing = sum(1 for n in range(len(batch)) if str(n) not in got)
            note(f"{missing} line(s) came back untranslated from Claude and were kept in the original; this translation was not "
                 "cached, run it again to retry")
        for n, (i, l) in enumerate(batch):
            out[i] = got.get(str(n), l["text"])
    if done:
        note(f"{len(done)} line(s) were translated into {target} live and are reused")
    if stats.get("bare"):
        note(f"{stats['bare']} line(s) with fewer than {TR_MIN_LETTERS} letters were kept as they are, not sent to Claude")
    if stats.get("replies"):
        note(reply_note(stats["replies"], "Claude", target))
    if complete:
        doc["translations"][key] = out
    return out


def nllb_translate(items, tgt, translator, tok):
    """The texts of `items` ((source code, text) pairs) in `tgt`, with the local model: sentence by sentence, long
    sentences in pieces (as translate_offline cuts them), in batches of 16."""
    return _collect(nllb_steps(items, tgt, translator, tok))


def nllb_steps(items, tgt, translator, tok):
    """nllb_translate as a generator that yields after each batch of 16 (the live worker's unit on a CPU engine)."""
    jobs, shape = [], {}                             # (item, sentence, piece, source, text); (item, sentence) -> pieces
    for k, (src, text) in enumerate(items):
        if untranslatable(text):                     # never sent: it comes back as it is
            continue
        for n, sentence in enumerate(sentences(text)):
            cut = split_long(sentence, tok)
            shape[(k, n)] = len(cut)
            jobs.extend((k, n, p, src, piece) for p, piece in enumerate(cut))
    results = {}
    for start in range(0, len(jobs), 16):
        batch = jobs[start:start + 16]
        encoded = [tok.encode(piece, add_special_tokens=False).tokens[:400] for *_, piece in batch]
        tokens = [[src] + e + ["</s>"] for (_, _, _, src, _), e in zip(batch, encoded)]
        longest = max(len(e) for e in encoded)
        for (k, n, p, _, piece), r in zip(batch, translator.translate_batch(tokens, target_prefix=[[tgt]] * len(batch), beam_size=4,
                                                                           max_decoding_length=min(512, 2 * longest + 16))):
            hyp = r.hypotheses[0][1:]                                      # [1:] drops the target-language token
            ids = [tok.token_to_id(t) for t in hyp]
            results[(k, n, p)] = tidy(tok.decode([x for x in ids if x is not None], skip_special_tokens=True).strip(), tgt) or piece
        yield
    joiner = "" if tgt in NO_SPACES else " "
    out = []
    for k, (src, text) in enumerate(items):
        if untranslatable(text):
            out.append(text)
            continue
        count = sum(1 for (kk, _) in shape if kk == k)
        out.append(joiner.join(joiner.join(results[(k, n, p)] for p in range(shape[(k, n)])) for n in range(count)))
    return out


def _nllb_texts(lines, target, source=None):
    """translate_texts with NLLB: a line already in the target stays as it is, one of a language NLLB lacks gets None."""
    return _collect(_nllb_text_steps(lines, target, source))


def _nllb_text_steps(lines, target, source=None, model=None):
    """_nllb_texts as a generator that yields after each batch; `model` is NLLB's (translator, tokenizer) when it is
    loaded already (the live worker's), else it is loaded here."""
    tgt = nllb_code(target)
    sources = [nllb_code(l.get("lang") or source) for l in lines]
    bare = [untranslatable(l["text"]) for l in lines]   # never sent: kept as they are
    todo = [(i, src) for i, src in enumerate(sources) if src and src != tgt and not bare[i]]
    out = [l["text"] if src == tgt or b else None for l, src, b in zip(lines, sources, bare)]
    if todo:
        translator, tok = model or get_nllb(keep_engine=True)
        texts = yield from nllb_steps([(src, lines[i]["text"]) for i, src in todo], tgt, translator, tok)
        for (i, _), text in zip(todo, texts):
            out[i] = text
    return out


_NLLB_FAILED = []            # live: NLLB could not be loaded beside TranslateGemma or Hy-MT3 once; not tried again each chunk


def translate_texts(lines, target, offline=False, source=None):
    """The `target` text of each line (a dict with text and lang) right away, for the live transcript, or None for a
    line that got none: offline with the local model (a line already in the target stays as it is; one of a language
    the model does not have gets None, so the final pass counts it in its note), else one request to Claude (a line
    missing from the reply, or cut off at its end, gets None, so the final pass sends it again). With --translator
    gemma or hy, the lines that model covers go to it and the others to NLLB (in business use to nothing: None)."""
    if offline and llm_on():
        out = [None] * len(lines)
        todo, rest = [], []
        for i, l in enumerate(lines):
            pair = llm_pair(l.get("lang"), target, source)
            if untranslatable(l["text"]):
                out[i] = l["text"]                   # never sent: kept as it is
            elif not pair:
                rest.append(i)
            elif same_language(*pair):
                out[i] = l["text"]
            else:
                todo.append((i, pair))
        stats = {}
        texts, cut = llm_translate([(src, lines[i]["text"]) for i, (src, _) in todo], llm_code(target),
                                   keep_engine=True, stats=stats) if todo else ([], 0)
        for (i, _), text in zip(todo, texts):
            out[i] = text
        if cut:
            print(f"{cut} line(s) ran to the token limit and may be cut short or repeat", file=sys.stderr)
        if stats.get("replies"):
            print(reply_note(stats["replies"], llm_label(), target), file=sys.stderr)
        if rest and not _NLLB_FAILED and not business_use():   # the lines outside the model's languages: NLLB, beside it
            try:
                for i, text in zip(rest, _nllb_texts([lines[i] for i in rest], target, source)):
                    out[i] = text
            except Exception as e:                   # NLLB not here (no network): those lines wait for the final pass
                _NLLB_FAILED.append(e)
                print(f"NLLB could not be loaded ({type(e).__name__}: {e}); the lines {llm_label()} does not cover are "
                      "translated at the end", file=sys.stderr)
        return out
    if offline:
        return _nllb_texts(lines, target, source)
    import anthropic

    stats = {}
    got, _ = claude_translate(anthropic.Anthropic(), target, [l["text"] for l in lines], stats)
    if stats.get("replies"):
        print(reply_note(stats["replies"], "Claude", target), file=sys.stderr)
    return [got.get(str(n)) for n in range(len(lines))]


def translate_live(lines, targets, offline=False, source=None):
    """Adds `tr` ({target: text}), `tr_of` (the text that was translated), `tr_by` (the model: Claude's claude_by(), NLLB,
    TranslateGemma or Hy-MT3) and `tr_offline` to the spoken lines of one decoded chunk, one target after another; a
    line that got no translation into a target has none for it."""
    spoken = [l for l in lines if "text" in l]
    if not spoken:
        return
    for target in targets:
        for l, text in zip(spoken, translate_texts(spoken, target, offline, source)):
            if text is None:
                continue
            l.setdefault("tr", {})[target] = text
            l["tr_of"] = l["text"]
            l.setdefault("tr_by", {})[target] = line_translator(l.get("lang"), target, offline, source)
            l["tr_offline"] = bool(offline)


# ---------- output ----------
ZWSP = "\u200b"      # a zero-width space marks a line whose own text starts with "<" (see fmt)
# A doubtful line's mark (mark_doubt), after the speaker: "[doubtful: no-speech, loop] ". A text that itself starts with
# "[doubtful" gets the zero-width space, so it is never read as one.
DOUBT_MARK = "[doubtful"
LINE = re.compile(r"^\[(\d+):(\d\d):(\d\d)\] \[([^\]?\s]+)(\?)?\] (?:<([^<>]+)> )?"
                  r"(\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] )?(.*)$")
NOTE_LINE = re.compile(r"^# (?:\[(\d+):(\d\d):(\d\d)\] )?(.*)$")      # a note: not speech, never translated


def fmt(line, text=None, names=None):
    if "note" in line:                            # a note about the recording or the transcription, kept in every file
        body = line["note"]
        if names:                                 # an overlap note names its speakers too: "… Speaker 1 / Speaker 10" (whole names only)
            alt = "|".join(re.escape(k) for k in sorted(names, key=len, reverse=True))
            body = re.sub(rf"(?<= )(?:{alt})(?= / )|(?<=/ )(?:{alt})$", lambda m: names[m.group(0)], body)
        return "# " + (f"[{hms(line['t'])}] " if line.get("t") is not None else "") + body
    if line["t"] is None:                         # a plain line of a loaded text without time and language
        return text or line["text"]
    t = int(line["t"])
    tag = line["lang"] + ("?" if line["conf"] < LOW_CONF or line.get("guess") else "")
    speaker = (names or {}).get(line.get("speaker"), line.get("speaker"))   # "Speaker 1" renamed to a real name
    who = f"<{speaker}> " if speaker else ""                                  # who spoke
    doubt = line.get("doubt") or []
    mark = (DOUBT_MARK + (": " + ", ".join(doubt) if doubt else "") + "] ") if line.get("doubtful") else ""
    body = text or line["text"]
    if (not who and body.startswith("<")) or body.startswith(DOUBT_MARK):
        body = ZWSP + body          # Whisper's own "<laughs>" must not be read as a speaker name, nor a text as the mark
    return f"[{t // 3600:02}:{t % 3600 // 60:02}:{t % 60:02}] [{tag}] {who}{mark}{body}"


def parse_transcript(text):
    """Load a transcript text: our own '[hh:mm:ss] [xx] text' lines (a call's also '<Name> ' before the text, a doubtful
    line '[doubtful: signs] ' after it, read back as `doubtful` and `doubt`); any other non-empty line is kept as plain
    text."""
    lines = []
    for raw in text.splitlines():
        raw = raw.strip()
        if not raw:
            continue
        n = NOTE_LINE.match(raw)
        if n:
            h, mi, sec, text = n.groups()
            lines.append({"t": int(h) * 3600 + int(mi) * 60 + int(sec) if h else None, "note": text})
            continue
        m = LINE.match(raw)
        if m:
            h, mi, sec, lang, guess, speaker, marked, doubt, body = m.groups()
            body = body.removeprefix(ZWSP)
            line = {"t": int(h) * 3600 + int(mi) * 60 + int(sec), "lang": lang, "conf": 0.0 if guess else 1.0, "text": body}
            if speaker:
                line["speaker"] = speaker
            if marked:
                if doubt:
                    line["doubt"] = doubt.split(", ")
                line["doubtful"] = True
            lines.append(line)
        else:
            lines.append({"t": None, "lang": None, "conf": 1.0, "text": raw})
    return {"lines": lines, "translations": {}}


# Folding (1.23.0): copies that mark_doubt marked `repeated` (or `repeated-short`) are shown once in the text files. Of
# the 141 lines the repeat rules flagged in a ghost audit of 58 meetings, none was judged real from the text, but the 7
# repeated or copied lines checked by ear were all real speech: so the later copies are folded into the first, never
# deleted (transcript.json keeps every one), and the window folds them too with a "×N" that shows them.
REPEAT_SIGNS = ("repeated", "repeated-short")


def fold_repeats(lines):
    """The copies to fold: {index of a run's first copy: [indices of its later copies]}. A run is the lines of one voice
    (`speaker`) with the same text (outro_key) and a REPEAT_SIGNS sign, each at most REPEAT_S after the copy before it;
    a run of one line folds nothing. The app's RepeatFold does the same."""
    runs, last = [], {}
    marked = (i for i, l in enumerate(lines) if "text" in l and l.get("t") is not None and set(REPEAT_SIGNS) & set(l.get("doubt", ())))
    for i in sorted(marked, key=lambda i: lines[i]["t"]):
        key = (lines[i].get("speaker") or "", outro_key(lines[i]))
        run = last.get(key)
        if run and lines[i]["t"] - lines[run[-1]]["t"] <= REPEAT_S:
            run.append(i)
        else:
            last[key] = [i]
            runs.append(last[key])
    return {run[0]: run[1:] for run in runs if len(run) > 1}


def fold_note(copies, until):
    """The note after a folded line's first copy."""
    return (f"The line above comes {copies} times, the last at {hms(until)}: its {copies - 1} later "
            f"cop{'y is' if copies == 2 else 'ies are'} folded into it (transcript.json keeps every copy)")


def render(doc, texts=None, fold=False):
    """The transcript text (or a translation's, with `texts`). fold: repeated copies once, with a note (fold_repeats);
    the text files and `show` fold, transcript.json and the phones' shared vectors do not."""
    names = doc.get("speakers") or {}
    lines = doc["lines"]
    folds = fold_repeats(lines) if fold else {}
    later = {j for js in folds.values() for j in js}
    out = []
    for i, (l, t) in enumerate(zip(lines, texts or [None] * len(lines))):
        if i in later:
            continue
        out.append(fmt(l, t, names))
        if i in folds:
            out.append(fmt({"t": l["t"], "note": fold_note(len(folds[i]) + 1, lines[folds[i][-1]]["t"])}))
    return "\n".join(out) + "\n"


def rename_speakers(d, mapping):
    """Gives the speakers of a stored meeting real names ({"Speaker 1": "Anna"}): kept in transcript.json for every later
    file, and put into the text files already in the folder (<Speaker 1> becomes <Anna> there)."""
    doc = _load(d)
    names = dict(doc.get("speakers") or {})
    shown = {v: k for k, v in names.items()}                 # a name already given can be renamed again
    changes = []                                             # (old name in the files, new name)
    for label, name in mapping.items():
        name = speaker_name(name, "")
        if not name:
            raise ValueError(f"no name for {label}")
        key = shown.get(label, label)
        changes.append((names.get(key, key), name))
        names[key] = name
    doc["speakers"] = names
    _save(d, doc)
    changed = []
    # One pass over every file with all the renames at once: swapping two names ("Anna=Boris" "Boris=Anna") must not rename
    # the already renamed text a second time.
    names_alt = "|".join(re.escape(old) for old, _ in sorted(changes, key=lambda c: -len(c[0])))
    # A name as the speaker tag "<Name> ", or in an overlap note "… Name / Name" (first or second place).
    pattern = re.compile(rf"(?<=<)(?:{names_alt})(?=> )|(?<= )(?:{names_alt})(?= / )|(?<=/ )(?:{names_alt})(?=$)", re.M)
    table = dict(changes)
    elsewhere = [Path(f) for out in (doc.get("outputs") or {}).values() for f in out.get("files", [])]    # the output folder's
    files = sorted(d.glob("*.txt")) + [p for p in elsewhere if p.suffix == ".txt" and p.parent != d and p.exists()]
    for path in files:
        text = path.read_text(encoding="utf-8")
        new = pattern.sub(lambda m: table[m.group(0)], text) if changes else text
        if new != text:
            write_output(path, new)
            changed.append(path)
            announce(path)
    return changed


def announce(path):
    """A file is written: the app learns of it at once (a later failure never hides it), the terminal gets its path."""
    ev("OUT", path) if EVENTS else print(path, flush=True)


def translation_file_name(stem, lang):
    """<stem>.<Language>.txt: the language as it was asked for, made a safe file name."""
    name = re.sub(r"[^\w-]+", "_", lang).strip("_") or "translation"
    return f"{stem}.{name}.txt"


def write_outputs(doc, out_dir, stem, targets, transcript=True, protect=None, offline=False, source=None, data=None, audio=(),
                  owner=None):
    """<stem>.transcript.txt and one <stem>.<Language>.txt per target; returns the paths written. Each file is announced
    as soon as it exists. With a data folder the doc (and so every finished translation) is saved there after each target,
    and an offline translation cut short is continued from its pieces. `audio` lists (file, suffix) pairs of the recording
    to keep beside the text files (`<stem>.wav`; a call's `<stem>.mic.wav` and `<stem>.system.wav`) when the output
    folder is the shared one (MT_OUT): there a meeting's folder holds everything about it. In that folder the stem is
    claimed (claim_stem; `owner` names the input, by default the doc's source or the data folder) so two meetings of one
    hour keep their files apart, and the files written are remembered in the doc (`outputs`), for a rerun and for `rename`."""
    try:
        out_dir.mkdir(parents=True, exist_ok=True)
    except PermissionError:
        if sys.platform == "win32":
            windows_refused("make the folder", out_dir)
        raise
    beside_input = protect is not None and Path(protect).resolve().parent == out_dir.resolve()
    if OUT is not None and _within(out_dir, OUT) and not beside_input:
        stem = claim_stem(out_dir, stem, doc, owner or source_id(doc, data))
    paths = []

    def remember():
        if data is not None:
            earlier = (doc.get("outputs") or {}).get(str(out_dir)) or {}
            before = (earlier.get("files") or []) if earlier.get("stem") == stem else []
            files = list(dict.fromkeys(before + [str(p) for p in paths]))   # a later translation adds to the list
            doc.setdefault("outputs", {})[str(out_dir)] = {"stem": stem, "files": files}
            _save(data, doc)

    if transcript:
        paths.append(out_dir / f"{stem}.transcript.txt")
        write_output(paths[-1], render(doc, fold=True))         # written first: kept even if a translation fails
        announce(paths[-1])
    if OUT is not None:
        for src, suffix in audio:
            kept = keep_audio(src, out_dir / f"{stem}{suffix}", data)
            if kept:
                announce(kept)
                paths.append(kept)
    if paths:
        remember()
    shown = {}            # per line: every translation sent with it so far (the window replaces a line's translations)
    for k, lang in enumerate(targets, 1):
        path = out_dir / translation_file_name(stem, lang)
        if EVENTS:
            ev("STAGE", f"Translating to {lang}" + (f" ({k} of {len(targets)})" if len(targets) > 1 else ""))
        if protect and path.resolve() == protect.resolve():
            print(f"skipped {path}: it is the input file", file=sys.stderr)
            continue
        texts = translate(doc, lang, offline, source, checkpoint=data)
        write_output(path, render(doc, texts, fold=True))
        announce(path)
        paths.append(path)
        remember()
        if EVENTS:                                   # the window shows the translation beside each line, as it does live
            for i, (line, text) in enumerate(zip(doc["lines"], texts)):
                if "text" in line and text is not None:
                    if i not in shown:               # the live ones of this text, not those of an older text; in
                        kept = (line.get("tr") or {}) if line.get("tr_of") == line["text"] else {}   # business use
                        shown[i] = {t: v for t, v in kept.items()                    # not what NLLB made before
                                    if not (business_use() and made_by_nllb(tr_made_by(line, t)))}
                    shown[i][lang] = text            # with the targets of this job before it
                    ev("LINE", json.dumps(dict(line, tr=shown[i], tr_of=line["text"]), ensure_ascii=False))
    return paths


def show(d, target, offline=False):
    doc = _load(d)
    texts = translate(doc, target, offline) if target else None
    if target:
        _save(d, doc)
    print(render(doc, texts, fold=True), end="")


def _need_key(targets, offline=False):
    """Fail at once, before a long transcription, when the translation cannot work. In business use an offline
    translation that would need NLLB-200 is refused here (exit code 2): NLLB as the translator, TranslateGemma or Hy-MT3
    where they cannot run, and a target the chosen model cannot produce."""
    global TRANSLATOR
    if offline and targets and business_use():
        if not llm_on():
            refuse_business(NLLB_REFUSED)
        if not mlx_lm_available():
            what = ("the mlx-lm package is missing: pip install -r requirements-mlx.txt, or in the app Set Up Speech Engine "
                    "Again… if its Apple-GPU step failed") if apple_silicon() else "it runs on Apple silicon only"
            refuse_business(f"{llm_label()} is not available here ({what}), and {NLLB_NOT_USED}. Translate with Claude "
                            "(leave out --offline).")
    if offline and targets and llm_on() and not mlx_lm_available():
        # A recording must not be refused over the translation: NLLB translates instead, and the note says why.
        note(f"{llm_label()} is not available here (it needs Apple silicon and the mlx-lm package: pip install -r "
             "requirements-mlx.txt, or in the app Set Up Speech Engine Again… if its Apple-GPU step failed); NLLB translates instead")
        TRANSLATOR = "nllb"
    if offline and business_use():
        # Business use: the model's own table (llm_code, which reads mt.py's language-name tables, NLLB's names among them)
        # decides every target; NLLB's files and tokenizer are never read. A name only the model knows (TranslateGemma's
        # Flemish) is taken. A name no offline translator knows (a typo, Latin) stops as in personal use; one only NLLB-200
        # would have taken is the business refusal (exit 2).
        unknown = [t for t in targets if not llm_code(t) and not nllb_code(t)]
        if unknown:
            sys.exit(f"Offline translation does not know {', '.join(map(repr, unknown))}. Use a name or code such as "
                     f"English, ru or Brazilian Portuguese. Nothing was started.")
        problem = business_target_problem(targets) if targets else None
        if problem:                                  # a whole target NLLB would have taken: refused, not left untranslated
            refuse_business(problem)
    elif offline:
        unknown = [t for t in targets if not nllb_code(t)]
        raw = [nllb_code(t) for t in targets if nllb_code(t) and nllb_code(t) not in NLLB_LANGS]
        if raw:
            try:                                     # a code such as xxx_Latn passes the pattern; the model's own vocabulary decides
                from huggingface_hub import snapshot_download
                from tokenizers import Tokenizer
                vocab = Tokenizer.from_file(os.path.join(snapshot_download(NLLB, local_files_only=True), "tokenizer.json")).get_vocab()
                unknown += [code for code in raw if code not in vocab]
            except Exception:
                pass                                 # the model is not downloaded yet: nothing to check against
        if unknown:
            sys.exit(f"Offline translation does not know {', '.join(map(repr, unknown))}. Use a name or code such as "
                     f"English, ru, Brazilian Portuguese, or an NLLB code like ces_Latn. Nothing was started.")
    elif targets and not os.environ.get("ANTHROPIC_API_KEY"):
        sys.exit("Translation needs ANTHROPIC_API_KEY (" + windows_text('$env:ANTHROPIC_API_KEY="sk-ant-..." in PowerShell',
                                                                    "export ANTHROPIC_API_KEY=sk-ant-...") + "), or use --offline. "
                 "Nothing was started.")


def _data_path(into, name, stamp=None, n=1):
    """The data folder _data_dir makes or reuses, without making it: `<yyyymmdd-hhmmss>-<name>`, or with n > 1 the n-th
    one of that second (`…-<name>-2`; `…-recording-2` without a name). On Windows name and number together stay within
    WIN_NAME_MAX, the name cut as far as needed. A numbered folder can still be up to 4 characters longer than the first
    one, which the job's windows_path_problem checked before it began, so _new_dir checks it again (`check`)."""
    if into:
        return Path(into) if Path(into).is_dir() else DATA / into
    name = windows_folder_name(name)                 # an input file's own long name must not make the path too long there
    if n > 1:
        # A nameless folder is read as "recording" (translate's stem, the app's list and --stem): numbered it stays that,
        # as `recording-2` in the output folder's hour (claim_stem), where a bare `-2` would make the name "2".
        name = name or "recording"
        suffix = f"-{n}"
        if sys.platform == "win32":
            while utf16_len(name + suffix) > WIN_NAME_MAX:
                name = name[:-1]
        name += suffix
    return DATA / ((stamp or datetime.now().strftime("%Y%m%d-%H%M%S")) + (f"-{name}" if name else ""))


def _new_dir(name, check=None):
    """A new data folder. Another job that began in the same second under the same name (a batch of short clips with one
    file name in two folders; two processes, such as a recording and a queued transcription; on Windows also two long
    names that are the same in their first WIN_NAME_MAX characters) takes `-2`, `-3` … of that second instead of failing
    with FileExistsError. mkdir without exist_ok decides, so two jobs never share one folder; the app makes the folder of
    a call it records itself, by the same names and numbers and the same rule (app/Sources/Core/DataFolder.swift, since
    1.11.2), so a call and an mt.py job do not share one either. `check`, when given,
    is the job's Windows path check (it raises): a numbered folder is up to 4 characters longer than the first one, which
    the job checked before it began, so it is checked again, and on a refusal removed again, before anything uses it."""
    DATA.mkdir(parents=True, exist_ok=True)          # a DATA that is a file or a dangling link fails here, under its name
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    for n in range(1, 1000):
        d = _data_path(None, name, stamp, n)
        try:
            d.mkdir()                                # without parents: a FileExistsError is this folder, never DATA
        except FileExistsError:
            continue
        if check and n > 1:                          # the first one is the folder the job checked
            try:
                check(d)
            except BaseException:
                d.rmdir()
                raise
        return d
    raise FileExistsError(f"{_data_path(None, name, stamp)}: 999 data folders of that name in one second")


def _data_dir(into, name, check=None):
    """The data folder of a job: --into names an existing folder or a data id (a run cut short is continued there);
    otherwise a new folder (_new_dir, `check` as there)."""
    if not into:
        return _new_dir(name, check)
    d = _data_path(into, name)
    d.mkdir(parents=True, exist_ok=True)
    return d


def windows_long_paths():
    """Whether Windows lets programs use paths over 259 characters (LongPathsEnabled = 1; Python is long-path aware)."""
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\FileSystem") as key:
            return winreg.QueryValueEx(key, "LongPathsEnabled")[0] == 1
    except Exception:
        return False


def windows_path_problem(folder, targets, offline, stem=None):
    """Windows without long paths: what makes a file this job writes under its data folder `folder` too long (as words:
    the path and its length), or None. The longest are an offline translation's log in translations\\ and, when the text
    files stay in the data folder (a recording without --out or MT_OUT; `stem`), <stem>.<Language>.txt. WIN_NAME_MAX
    keeps them within 259 characters for a short data folder and a short --to; this check covers any other (a checkout
    deep in OneDrive, a long MT_HOME, MT_NLLB_MODEL or --to). Elsewhere, and with long paths on, None."""
    if sys.platform != "win32" or windows_long_paths():
        return None
    folder = Path(os.path.abspath(folder))
    files = []
    if offline and targets:                          # zho_Hant: every NLLB code has 8 characters
        files += [folder / "translations" / translation_log_name("zho_Hant", model, "0" * 16)
                  for model in ((NLLB, llm_model_name()) if llm_on() else (NLLB,))]
    if stem:
        files += [folder / f"{stem}.transcript.txt"] + [folder / translation_file_name(stem, t) for t in targets]
    longest = max(files, key=lambda p: utf16_len(str(p)), default=None)
    if longest is None or utf16_len(str(longest)) <= 259:
        return None
    return (f"{longest} would be {utf16_len(str(longest))} characters long, and without long paths Windows allows 259: "
            "use a shorter --name, --stem or --to, a data folder with a shorter path (MT_HOME), or switch long paths on "
            "(LongPathsEnabled)")


def hour_stamp(data=None):
    """The subfolder name of a meeting in the output folder: the hour it began, as `yy-mm-dd hh` (`26-11-22 14`), read from
    its data folder's time stamp (`20261122-140512-weekly`), so a transcription queued later lands with its recording; a
    job without one (a file transcribed now) takes the current hour."""
    when = None
    m = re.match(r"(\d{8}-\d{4})\d{2}", Path(data).name) if data is not None else None
    if m:
        try:
            when = datetime.strptime(m.group(1), "%Y%m%d-%H%M")
        except ValueError:
            pass
    return (when or datetime.now()).strftime("%y-%m-%d %H")


def result_folder(explicit, default, data=None):
    """Where the text files of a job go: --out when given; else, with MT_OUT set (the app's output folder), that folder's
    subfolder for the hour the meeting began (hour_stamp); else `default` (next to the input, or the data folder)."""
    if explicit:
        return Path(explicit)
    if OUT is None:
        return Path(default)
    return OUT / hour_stamp(data)


OWNERS = ".meeting-transcriber.json"     # in an hour folder: which input each stem's files were made from


def source_id(doc, fallback=None):
    """What a meeting's files are made from, the same on every run: the input file(s) as absolute paths (a call's two
    tracks joined by " + "), else `fallback` (the data folder, the transcript file)."""
    source = doc.get("source")
    if source:
        return " + ".join(str(Path(p).resolve()) for p in str(source).split(" + "))
    return str(Path(fallback).resolve()) if fallback else None


def _owners(out_dir):
    try:
        return json.loads((out_dir / OWNERS).read_text(encoding="utf-8"))
    except Exception:
        return {}


def claim_stem(out_dir, stem, doc, owner=None):
    """The stem of this meeting's files in out_dir, when meetings share a folder (two recordings in one hour): the stem its
    earlier files there carry (a later translation: doc["outputs"]); else `stem`, when no file of that name is there or
    those files were made from the same input (`owner`, a rerun: they are replaced, as next to an input file); else
    `stem-2`, `stem-3` … so another meeting's files are not overwritten. The choice is written down in the folder (OWNERS)."""
    earlier = (doc.get("outputs") or {}).get(str(out_dir))
    if earlier and earlier.get("stem"):
        return earlier["stem"]
    owners = _owners(out_dir)
    candidate, k = stem, 1
    while any(out_dir.glob(glob_escape(candidate) + ".*")) and not (owner and owners.get(candidate) == owner):
        k += 1
        candidate = f"{stem}-{k}"
    if candidate != stem:
        note(f"Another meeting's files in {out_dir} are called {stem}.*; this one's are called {candidate}.*")
    if owner and owners.get(candidate) != owner:
        owners[candidate] = owner
        try:
            tmp = out_dir / (OWNERS + ".tmp")
            tmp.write_text(json.dumps(owners, ensure_ascii=False, indent=1), encoding="utf-8")
            replace_file(tmp, out_dir / OWNERS)
        except OSError:
            pass                                     # without it a rerun numbers its files: nothing is overwritten either way
    return candidate


def _within(path, folder):
    try:
        Path(path).resolve().relative_to(Path(folder).resolve())
        return True
    except ValueError:
        return False


def glob_escape(text):
    return re.sub(r"([\[\]*?])", r"[\1]", text)


def keep_audio(src, dest, data):
    """The recording's audio beside its transcript in the output folder: `src` (a file of the data folder `data`, not a
    file the user gave) becomes `dest`, cloned on APFS (`cp -c`: no second copy of the bytes), else copied. Returns dest,
    or None when nothing was done (not a recording of ours, or already there)."""
    src, dest = Path(src), Path(dest)
    try:
        if data is None or src.resolve().parent != Path(data).resolve() or not src.is_file():
            return None
        if dest.exists() and dest.stat().st_size == src.stat().st_size:
            return None
        if sys.platform == "darwin":
            done = subprocess.run(["cp", "-c", str(src), str(dest)], capture_output=True, **child_options())
            if done.returncode == 0:
                return dest
        import shutil
        shutil.copy2(src, dest)
        return dest
    except Exception as e:                           # the text files matter more: a failed copy is a line, not a failure
        print(f"The recording could not be copied to {dest} ({type(e).__name__}: {e}); it stays in {src.parent}", file=sys.stderr)
        return None


def unique_stems(files):
    """One result-file stem per input, for a batch written into one folder: a file keeps its own name unless an earlier
    file of the batch has it; then its parent folder's name goes in front (`b-audio`), and if that is taken too (by an
    input really called so, or by an earlier prefixed one) a counter follows (`b-audio-2`). Every stem of the batch,
    original or made, is reserved before any is handed out, so no two results share a name."""
    paths = [Path(f) for f in files]
    originals = collections.Counter(p.stem for p in paths)
    taken = set(originals)                                   # every input's own name is spoken for
    out, used = [], set()
    for p in paths:
        stem = p.stem
        if stem in used or originals[stem] > 1 and stem in used:
            stem = f"{p.parent.name}-{p.stem}" if p.parent.name else f"{p.stem}-2"
            n = 2
            while stem in taken or stem in used:
                stem, n = (f"{p.parent.name}-{p.stem}-{n}" if p.parent.name else f"{p.stem}-{n}"), n + 1
            taken.add(stem)
        used.add(stem)
        out.append(stem)
    return out


def _each(files, work):
    """Run work(path) for every file; report a failure and go on with the next. Exit code 1 if any failed."""
    failed = 0
    for n, f in enumerate(files, 1):
        if EVENTS:
            ev("FILE", n, len(files), f)
        try:
            work(Path(f))                            # every file written is announced as it is written
        except Exception as e:                       # one bad file must not stop the rest of a batch
            failed += 1
            ev("ERR", f, e) if EVENTS else print(f"error: {f}: {e}", file=sys.stderr)
    if EVENTS:
        ev("DONE", failed)
    if failed:
        sys.exit(1)


GRANULARITY_HELP = ("how finely speech is cut for language detection (each chunk gets one language and costs a full Whisper pass): "
                    "coarse (pauses of 1 s), normal (0.7 s), fine (0.35 s), finest (0.2 s: rapid turn-taking, slowest); "
                    "adaptive = normal, but a chunk that sounds mixed is re-cut at 0.2 s and each part detected on its own; "
                    "auto (default) = finest when several --language are given, else adaptive")
LANGUAGE_HELP = ("languages spoken, comma-separated (ru,en,de or Russian,English): each speech chunk is detected among "
                 "these only (a language Whisper is sure of still wins, tagged as a guess, unless MT_ONLY_LISTED=1); "
                 "one language forces it; omit to detect any of ~100")


def preflight(hours=0.0, tracks=1, offline_targets=(), fetch=True):
    """Before a long job: enough disk for the recording, the offline translation model present (fetched now rather than
    after hours of work), and a word about memory on a small machine. Notes, not refusals, except for the disk."""
    import shutil

    if hours:
        need = int(hours * 3600 * RATE * 2 * tracks)
        try:
            free = shutil.disk_usage(DATA if DATA.exists() else DATA.parent).free
        except OSError:
            free = None
        if free is not None and free < 2 * need:
            sys.exit(f"Not enough free disk for {_limit_text(int(hours * 3600))} of recording: {need // 2**20} MB are needed "
                     f"(twice that to be safe), {free // 2**20} MB are free. Nothing was started.")
    if offline_targets:
        # TranslateGemma or Hy-MT3 when a target is one of its languages, and NLLB in every case: beside either it takes
        # the lines of a language that model lacks, which Whisper may tag in any meeting. A recording does not wait for
        # them (fetch=False): its live worker fetches them beside the work, and its transcription before translating.
        for model, size in (translation_models(offline_targets, True) if fetch else []):
            try:
                fetch_model(model, size)
            except Exception as e:                   # no internet: the transcript must not be lost over the translation
                why = f"{type(e).__name__}: {e}" if isinstance(e, RuntimeError) else type(e).__name__   # our own advice
                print(f"The translation model could not be fetched now ({why}); it is tried again when the "
                      "translation starts, and the transcript is written first either way", file=sys.stderr)
    total = total_memory()
    smaller = "" if business_use() else ", and --translator nllb needs 1.4 GB"     # not offered in business use
    if total and total < 16 * 2**30 and offline_targets and TRANSLATOR == "gemma":
        print(f"This computer has {total // 2**30} GB of memory: TranslateGemma needs about 7 GB (8.5 GB beside the speech "
              f"model while recording); with less than 16 GB the Mac may slow down{smaller}", file=sys.stderr)
    # 12 GB for Hy-MT3: about 6 GB with the speech model is three quarters of an 8 GB Mac and well inside 16 GB (estimates).
    if total and total < 12 * 2**30 and offline_targets and TRANSLATOR == "hy":
        print(f"This computer has {total // 2**30} GB of memory: Hy-MT3 needs about 4.5 GB (about 6 GB beside the speech model "
              f"while recording; estimates); with less than 12 GB the Mac may slow down{smaller}",
              file=sys.stderr)
    if total and total < 12 * 2**30 and hours >= 2:
        # Advice about the machine, not about the recording: a plain line (the app's log), not a note, which the app would
        # put at the top of the transcript with the recording's own notes.
        print(f"This computer has {total // 2**30} GB of memory: a recording this long needs about 3 GB to transcribe; close other big programs",
              file=sys.stderr)


def _speakers(a):
    """--speakers as transcribe_lines wants it: None (off), "auto", or a count; checked before anything long starts."""
    value = getattr(a, "speakers", None)
    if value is None:
        return None
    if value == "auto":
        return "auto"
    if not value.isdigit() or int(value) < 1:
        sys.exit(f"--speakers takes a number of speakers or auto, not {value!r}. Nothing was started.")
    return int(value)


def _check_spoken(spec):
    """Fail at once, before a long job, when a language name is unknown."""
    try:
        parse_languages(spec)
    except ValueError as e:
        sys.exit(f"{e} Nothing was started.")


def utf8_streams():
    """Windows: stdout and stderr in UTF-8. A Windows pipe gets the ANSI code page (cp1252 ...), where an @@LINE with
    Cyrillic raised UnicodeEncodeError and ended the job; and UTF-8 is the default only from Python 3.15 (PEP 686).
    stdout replaces what UTF-8 cannot carry (a lone surrogate from an undecodable file name) instead of failing, and keeps
    "\\n" as the line end (the @@ protocol is one event per line). macOS and Linux keep the streams Python gives them, as
    before: there the locale (or PYTHONIOENCODING, which the Mac app sets to utf-8) decides, a Latin-1 terminal keeps
    getting Latin-1 and an undecodable file name its own bytes (surrogateescape). A stream that cannot be reconfigured
    is left as it is."""
    if sys.platform != "win32":
        return
    for stream, options in ((sys.stdout, dict(errors="replace", newline="\n")), (sys.stderr, dict(errors="backslashreplace"))):
        try:
            stream.reconfigure(encoding="utf-8", **options)
        except Exception:                                # None (pythonw.exe), or a stream without reconfigure()
            pass


def main():
    global TRANSLATOR                                    # --translator chooses the offline translator for this run
    global BUSINESS                                      # --business: business use for this run (as MT_BUSINESS=1)
    global CLAUDE, CLAUDE_EFFORT                         # --claude-model and --claude-effort, for this run
    utf8_streams()
    import signal
    if hasattr(signal, "SIGUSR1"):
        # "Go on anyway" for a job paused for a recording (on_go_on: only a flag, so "Extend" before record() has its own
        # handler is not fatal either, as the default would be); record() puts it back after its recording.
        signal.signal(signal.SIGUSR1, on_go_on)
        signal.signal(signal.SIGUSR2, signal.SIG_IGN)    # "Pause" before record() has its handler: ignored, not fatal
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--version", action="version", version="meeting-transcriber " + VERSION)
    sub = p.add_subparsers(dest="cmd", required=True)
    to = dict(action="append", metavar="LANGUAGE", default=[],
              help="also write a translation file (repeat for several): English, Russian, Spanish ...")
    note_arg = dict(action="append", metavar="TEXT", default=[], dest="notes",
                    help="a note to put at the top of the transcript (repeatable): what the app knows about the recording")
    offline = dict(action="store_true", help="translate on this computer instead of with Claude (no API key; "
                   "with NLLB, the default translator, the first time it downloads a 1.4 GB model; in business use only "
                   "--translator hy or gemma; quality is below Claude's)")
    translator_arg = dict(choices=["nllb", "gemma", "hy"], default=None,
                          help="the offline translator: nllb (default; 1.4 GB, about 200 languages, CPU; non-commercial "
                               "licence, refused in business use), gemma "
                               "(TranslateGemma 12B: Apple silicon and mlx-lm, 7 GB, 51 languages) or hy (Hy-MT3 7B: "
                               "Apple silicon and mlx-lm, 4.2 GB, 102 languages); lines outside gemma's or hy's languages "
                               "go to nllb, or in business use stay untranslated, with a note")
    business_arg = dict(action="store_true",
                        help="business use (as MT_BUSINESS=1): NLLB-200, whose licence (CC-BY-NC 4.0) is non-commercial, "
                             "is never downloaded, loaded or run; offline translation then needs --translator hy or gemma "
                             "(Apple silicon), and a line in a language that model lacks stays untranslated, with a note; "
                             "Claude and the transcription are unchanged")
    claude_model_arg = dict(metavar="MODEL", default=None,
                            help="the Claude model that translates (without --offline): any model id the API knows, such "
                                 f"as {', '.join(CLAUDE_MODELS)}; default {CLAUDE_DEFAULT}, or MT_CLAUDE_MODEL")
    claude_effort_arg = dict(choices=["default", *CLAUDE_EFFORTS], default=None,
                             help="how long Claude thinks before it translates: default (none is sent, so the model's own "
                                  "applies; or MT_CLAUDE_EFFORT), low, medium, high, xhigh or max. Higher is slower and costs "
                                  "more (thinking is billed as output); at xhigh and max the reply is streamed, with room "
                                  f"for {CLAUDE_LONG_TOKENS} tokens, and live lines come later")
    r = sub.add_parser("record", help="record from the microphone, then transcribe")
    r.add_argument("--name", help="a short name for the recording (becomes part of the folder and file names)")
    r.add_argument("--hours", type=float, default=4, help=f"stop by itself after this much recorded audio (default 4, at most {MAX_HOURS}; "
                   "a notice comes 10 minutes before, and " + windows_text("the line extend on stdin, with MT_CONTROL=stdin,",
                                                                            "kill -USR1 <pid>") + " adds an hour)")
    r.add_argument("--device", help="the microphone to record: an input device's index, its exact name, a part of its name that "
                   "fits one device only, or NAME#2 for the second of two inputs with the same name (see: devices); "
                   "default: the system's current input")
    r.add_argument("--language", metavar="LANGUAGES", help=LANGUAGE_HELP)
    r.add_argument("--granularity", choices=["auto", *GRANULARITY], default="auto", help=GRANULARITY_HELP)
    speakers_arg = dict(metavar="N|auto", help="label who spoke (several people on one microphone; in a call both "
                        "sides, You 1 … and Them 1 …): how many speakers (in a call: on the other side; yours are found by "
                        "themselves), or auto to find out")
    diarizer_arg = dict(choices=list(DIARIZERS), default="sherpa", help="how speakers are told apart: sherpa (built in) or "
                        "pyannote (optional, better, slower; pip install -r requirements-pyannote.txt and a Hugging Face token in HF_TOKEN)")
    r.add_argument("--speakers", **speakers_arg)
    r.add_argument("--diarizer", **diarizer_arg)
    r.add_argument("--no-transcribe", action="store_true", help="only record; transcribe later (transcribe <folder>/audio.wav "
                   "--into <folder>, or call <folder>/mic.wav <folder>/system.wav --into <folder>)")
    r.add_argument("--system-device", metavar="DEVICE", help="a second input that carries what the computer plays (the other "
                   "side of a call): a monitor source on Linux, BlackHole or similar on macOS, Stereo Mix on Windows; "
                   "an index, an exact name or a part of a name that fits one device only (see: devices); "
                   "recorded as its own track, so every line says who spoke")
    r.add_argument("--me", default="You", help="name for your microphone in the transcript (default: You)")
    r.add_argument("--them", default="Them", help="name for the other side (default: Them)")
    r.add_argument("--keep-echo", action="store_true", help="keep microphone lines that only repeat the other side (heard from the speakers)")
    r.add_argument("--live", action="store_true", help="transcribe while recording (the lines appear as the meeting goes on; at the "
                   "end only the tail is left to do; the speech model is loaded at the start); with --to every line is "
                   "translated live as well")
    r.add_argument("--out", help="folder for the text files (default: the recording's folder in data/, or with MT_OUT set a "
                   "subfolder of that folder named after the hour the recording began, yy-mm-dd hh, holding the audio too)")
    r.add_argument("--to", **to), r.add_argument("--offline", **offline), r.add_argument("--note", **note_arg)
    r.add_argument("--translator", **translator_arg), r.add_argument("--business", **business_arg)
    r.add_argument("--claude-model", **claude_model_arg), r.add_argument("--claude-effort", **claude_effort_arg)
    c = sub.add_parser("call", help="transcribe a call from two recordings: your microphone and the other side (system audio)")
    c.add_argument("mic", help="the microphone recording")
    c.add_argument("system", help="the recording of what the computer played")
    c.add_argument("--out", help="folder for the text files (default: next to the microphone file)")
    c.add_argument("--into", metavar="FOLDER", help="the data folder to use (a run cut short goes on from its checkpoint there)")
    c.add_argument("--stem", default="call", help="name of the result files (default: call)")
    c.add_argument("--me", default="You", help="name for your microphone in the transcript (default: You)")
    c.add_argument("--them", default="Them", help="name for the other side (default: Them)")
    c.add_argument("--keep-echo", action="store_true", help="keep microphone lines that only repeat the other side")
    c.add_argument("--language", metavar="LANGUAGES", help=LANGUAGE_HELP)
    c.add_argument("--granularity", choices=["auto", *GRANULARITY], default="auto", help=GRANULARITY_HELP)
    c.add_argument("--speakers", **speakers_arg)
    c.add_argument("--diarizer", **diarizer_arg)
    c.add_argument("--to", **to), c.add_argument("--offline", **offline), c.add_argument("--note", **note_arg)
    c.add_argument("--translator", **translator_arg), c.add_argument("--business", **business_arg)
    c.add_argument("--claude-model", **claude_model_arg), c.add_argument("--claude-effort", **claude_effort_arg)
    t = sub.add_parser("transcribe", help="transcribe audio (or video) files into text files")
    t.add_argument("files", nargs="+", help="audio or video files: mp3, m4a, wav, flac, ogg, opus, mp4, mov, mkv, webm, avi ... (a video's sound is used)")
    t.add_argument("--out", help="folder for the text files (default: next to each audio file)")
    t.add_argument("--into", metavar="FOLDER", help="the data folder to use (a run cut short goes on from its checkpoint there)")
    t.add_argument("--stem", help="name of the text files (one file only; default: the audio file's name)")
    t.add_argument("--language", metavar="LANGUAGES", help=LANGUAGE_HELP)
    t.add_argument("--granularity", choices=["auto", *GRANULARITY], default="auto", help=GRANULARITY_HELP)
    t.add_argument("--speakers", **speakers_arg)
    t.add_argument("--diarizer", **diarizer_arg)
    t.add_argument("--track", type=int, help="audio track of a video with several (0 = first, the default)")
    t.add_argument("--to", **to), t.add_argument("--offline", **offline), t.add_argument("--note", **note_arg)
    t.add_argument("--translator", **translator_arg), t.add_argument("--business", **business_arg)
    t.add_argument("--claude-model", **claude_model_arg), t.add_argument("--claude-effort", **claude_effort_arg)
    x = sub.add_parser("translate", help="translate transcript text files (the output of transcribe, or any text)")
    x.add_argument("files", nargs="+")
    x.add_argument("--out", help="folder for the translations (default: next to each file)")
    x.add_argument("--to", **{**to, "required": True}), x.add_argument("--offline", **offline)
    x.add_argument("--translator", **translator_arg), x.add_argument("--business", **business_arg)
    x.add_argument("--claude-model", **claude_model_arg), x.add_argument("--claude-effort", **claude_effort_arg)
    x.add_argument("--from", dest="source", metavar="LANGUAGE",
                   help="language of lines that carry no [time] [lang] tag (needed with --offline for plain text)")
    s = sub.add_parser("show", help="print a stored transcript, optionally translated")
    s.add_argument("id", nargs="?", help="transcript id (default: latest)")
    s.add_argument("--to", metavar="LANGUAGE", help="e.g. English, Russian, Spanish"), s.add_argument("--offline", **offline)
    s.add_argument("--translator", **translator_arg), s.add_argument("--business", **business_arg)
    s.add_argument("--claude-model", **claude_model_arg), s.add_argument("--claude-effort", **claude_effort_arg)
    fo = sub.add_parser("follow", help="transcribe one or two WAV files while they are still being written (the app's calls)")
    fo.add_argument("files", nargs="+", help="mic.wav [system.wav]")
    fo.add_argument("--into", metavar="FOLDER", required=True, help="the data folder of the recording")
    fo.add_argument("--language", metavar="LANGUAGES", help=LANGUAGE_HELP)
    fo.add_argument("--granularity", choices=["auto", *GRANULARITY], default="auto", help=GRANULARITY_HELP)
    fo.add_argument("--me", default="You"), fo.add_argument("--them", default="Them")
    fo.add_argument("--to", **{**to, "help": "also translate every line live, into this language (repeat for several)"})
    fo.add_argument("--offline", **offline)
    fo.add_argument("--translator", **translator_arg), fo.add_argument("--business", **business_arg)
    fo.add_argument("--claude-model", **claude_model_arg), fo.add_argument("--claude-effort", **claude_effort_arg)
    pr = sub.add_parser("prepare", help="check ffmpeg and download the speech model (once, before first use)")
    pr.add_argument("--business", **business_arg)           # prepare fetches no translation model, NLLB-200 least of all
    rn = sub.add_parser("rename", help="name the speakers of a stored meeting: rename <id|folder> \"Speaker 1=Anna\" ...")
    rn.add_argument("id", help="a data id or folder with transcript.json")
    rn.add_argument("names", nargs="+", metavar="LABEL=NAME", help="\"Speaker 1=Anna\" (or \"Them 2=Boris\" for a call)")
    sub.add_parser("list", help="list stored transcripts")
    sub.add_parser("devices", help="list the audio devices (the inputs for --device and --system-device, by index or name)")
    a = p.parse_args()
    if getattr(a, "translator", None):
        TRANSLATOR = a.translator
    if getattr(a, "business", False):
        BUSINESS = True
    if (getattr(a, "claude_model", None) or "").strip():
        CLAUDE = a.claude_model.strip()
    if getattr(a, "claude_effort", None):
        CLAUDE_EFFORT = claude_effort(a.claude_effort, "--claude-effort")
    if a.cmd in ("prepare", "show", *LONG_COMMANDS):
        compute_device()                                 # an unknown MT_DEVICE stops here, before anything long starts
    if control_wanted() and a.cmd in LONG_COMMANDS:
        CONTROL.start()                                  # as early as possible: a stop or cancel while starting counts
    keep_awake(a.cmd)                                    # the computer stays awake while this process runs (not a closed lid)
    try:
        run(a)
    finally:
        # The work is done (or failed): from here on an end of stdin, say a front end closing the pipe on @@DONE, must not
        # turn the exit status into SIGTERM's, nor a late stop raise KeyboardInterrupt while the interpreter exits.
        CONTROL.listen({verb: (lambda: None) for verb in (*CONTROL_VERBS, "eof")})


def run(a):
    """The command main() parsed into `a`."""
    if a.cmd == "list":
        for x in sorted(DATA.glob("*/transcript.json")):
            print(x.parent.name)
    elif a.cmd == "rename":
        mapping = {}
        for item in a.names:
            label, _, name = item.partition("=")
            if not label.strip() or not name.strip():
                sys.exit(f"{item!r}: use LABEL=NAME, for example \"Speaker 1=Anna\". Nothing was changed.")
            mapping[label.strip()] = name.strip()
        folder = Path(a.id)
        rename_speakers(folder if (folder / "transcript.json").exists() else _dir(a.id), mapping)
        if EVENTS:
            ev("DONE", 0)
    elif a.cmd == "prepare":
        import shutil
        ok = ensure_ffmpeg()
        try:
            ensure_diarization_models()
        except Exception as e:                       # no internet, or the package is missing: said, not fatal (fetched at first use)
            note(f"The speaker-separation models could not be fetched now ({e}); they are fetched when first needed")
        ev("CHECK", "ffmpeg", "ok" if ok else "missing") if EVENTS else print("ffmpeg:", "ok" if ok else
                                                                             f"MISSING (could not be fetched; {ffmpeg_hint().split(': ', 1)[1]})")
        if not ok:
            sys.exit(f"ffmpeg and ffprobe are needed and could not be fetched. Connect to the internet and try again, or install them ({ffmpeg_hint()}).")
        ev("STAGE", f"Loading the speech model {WHISPER} (the first time it is downloaded, about 1.6 GB)") if EVENTS else print("loading model", WHISPER)
        get_model()
        if engine_name() == "mlx":                   # the Apple-GPU model as well; the CPU one above stays as the fallback
            from huggingface_hub import snapshot_download
            text = f"Loading the Apple-GPU speech model {mlx_repo()} (the first time it is downloaded, about 1.6 GB)"
            ev("STAGE", text) if EVENTS else print(text, file=sys.stderr)
            snapshot_download(mlx_repo())
        ev("CHECK", "engine", engine_name()) if EVENTS else print("engine:", engine_name())
        ev("READY") if EVENTS else print("ready")
    elif a.cmd == "follow":
        _need_key(a.to, a.offline)
        _check_spoken(a.language)
        preflight(0, 2, a.to if a.offline else (), fetch=False)          # beside a call: the live worker fetches
        follow([Path(f) for f in a.files], _data_dir(a.into, "call"), a.language, a.granularity, a.me, a.them,
               targets=a.to, offline=a.offline)
    elif a.cmd == "devices":
        import sounddevice as sd
        print(sd.query_devices())
        print("\nrecord --device <index or name> picks the microphone (a part of the name is enough when it fits one device); "
              "--system-device likewise for the input that carries what the computer plays. The ones marked > and < are the "
              "system's current input and output." + windows_text(
                  " Windows lists every device once per host API (the name after the comma); --device and --system-device "
                  "take the Windows WASAPI ones only.", ""), file=sys.stderr)
    elif a.cmd == "show":
        _need_key([a.to] if a.to else [], a.offline)
        show(_dir(a.id), a.to, a.offline)
    elif a.cmd == "record":
        if not 0 < a.hours <= MAX_HOURS:
            sys.exit(f"--hours must be above 0 and at most {MAX_HOURS}. Nothing was started.")
        check_name(a.name)
        translating = not a.no_transcribe or a.live          # record only: no translation follows, unless the live one
        if translating:
            _need_key(a.to, a.offline)
        _check_spoken(a.language)
        stays = not a.no_transcribe and not a.out and OUT is None    # the text files are written into the data folder

        def refuse(folder):                                # now, and again on a numbered folder (_new_dir)
            problem = windows_path_problem(folder, a.to if translating else [], a.offline,
                                           (a.name or "recording") if stays else None)
            if problem:
                sys.exit(f"{problem}. Nothing was started.")
        refuse(_data_path(None, a.name))
        device, system_device = resolve_device(a.device), resolve_device(a.system_device, "computer's-sound")   # before any download
        preflight(a.hours, 2 if a.system_device else 1, a.to if a.offline and translating else (), fetch=False)
        live = {"language": a.language, "granularity": a.granularity, "me": a.me, "them": a.them,
                "targets": a.to, "offline": a.offline, "hand_on": not a.no_transcribe} if a.live else None
        rec_notes = []
        try:
            d, wav, system_wav = record(a.name, a.hours, device, system_device, live, notes=rec_notes, check=refuse)
        except RecordingCancelled as e:
            if e.folder is None:                           # cancelled before the folder was made: nothing was recorded
                note(f"Recording cancelled ({e}) before it began; nothing was recorded")
            else:
                note(f"Recording cancelled ({e}); the audio is kept in {e.folder}, nothing is transcribed")
                announce(e.folder)
            if EVENTS:
                ev("DONE", 0)
            return
        if a.no_transcribe:
            ev("OUT", d) if EVENTS else print(d)
            if EVENTS:
                ev("DONE", 0)
        else:
            if EVENTS:
                ev("STAGE", "Transcribing the recording")
            problems = []
            notes = (a.notes or []) + rec_notes            # what happened while recording goes into the transcript too
            if system_wav:
                doc = transcribe_call(wav, system_wav, d, a.me, a.them, a.language, a.granularity, not a.keep_echo, notes,
                                      speakers=_speakers(a), diarizer=a.diarizer, problems=problems)
            else:
                doc = transcribe(wav, d, a.language, granularity=a.granularity, notes=notes, speakers=_speakers(a), diarizer=a.diarizer)
            audio = [(wav, ".mic.wav"), (system_wav, ".system.wav")] if system_wav else [(wav, ".wav")]
            _each([wav], lambda _: write_outputs(doc, result_folder(a.out, d, d), a.name or "recording", a.to,
                                                         offline=a.offline, data=d, audio=audio))
            if problems:
                sys.exit(1)
    elif a.cmd == "call":
        check_name(a.stem, "stem")
        _need_key(a.to, a.offline)
        _check_spoken(a.language)
        preflight(0, 2, a.to if a.offline else ())
        for f in (a.mic, a.system):
            if not Path(f).is_file():
                sys.exit(f"No such file: {f}")
        mic = Path(a.mic)

        def refuse(folder):                                # now, and again on a numbered folder (_new_dir)
            problem = windows_path_problem(folder, a.to, a.offline)
            if problem:
                sys.exit(f"{problem}. Nothing was started.")
        refuse(_data_path(a.into, a.stem))
        d = _data_dir(a.into, a.stem, refuse)
        problems = []
        doc = transcribe_call(mic, Path(a.system), d, a.me, a.them, a.language, a.granularity, not a.keep_echo, a.notes,
                              speakers=_speakers(a), diarizer=a.diarizer, problems=problems)
        _each([mic], lambda _: write_outputs(doc, result_folder(a.out, mic.parent, d), a.stem, a.to, offline=a.offline, data=d,
                                             audio=[(mic, ".mic.wav"), (Path(a.system), ".system.wav")]))
        if problems:
            sys.exit(1)
    elif a.cmd == "transcribe":
        _need_key(a.to, a.offline)
        _check_spoken(a.language)
        preflight(0, 1, a.to if a.offline else ())

        if (a.into or a.stem) and len(a.files) > 1:
            sys.exit("--into and --stem name one data folder and one file, so they work for one file at a time. Nothing was started.")
        check_name(a.stem, "stem")

        # With one output folder, two files of the same name (a Zoom folder per meeting, each with audio_only.m4a) would
        # write the same <stem>.transcript.txt: every file gets a stem of its own, decided for the whole batch up front.
        stems = dict(zip(a.files, unique_stems(a.files))) if a.out and not a.stem else {}

        def work(src):
            stem = a.stem or stems.get(str(src), src.stem)
            if stem != src.stem:
                print(f"note: {src} shares its name with another file; its files are called {stem}.*", file=sys.stderr)

            def refuse(folder):                            # now, and again on a numbered folder (_new_dir)
                problem = windows_path_problem(folder, a.to, a.offline)
                if problem:
                    raise RuntimeError(f"{problem}; nothing was transcribed")     # this file only: the batch goes on
            refuse(_data_path(a.into, stem))
            d = _data_dir(a.into, stem, refuse)
            doc = transcribe(src, d, a.language, a.track, a.granularity, notes=a.notes, speakers=_speakers(a), diarizer=a.diarizer)
            return write_outputs(doc, result_folder(a.out, src.parent, d), stem, a.to, offline=a.offline, data=d, audio=[(src, ".wav")])
        _each(a.files, work)
    elif a.cmd == "translate":
        _need_key(a.to, a.offline)

        def work(src):
            if src.is_dir() or (DATA / str(src)).is_dir():           # a stored meeting: its transcript.json and its cache
                folder = src if src.is_dir() else DATA / str(src)
                if not (folder / "transcript.json").exists():
                    raise RuntimeError(f"{folder} holds no transcript.json")
                doc = _load(folder)
                stem = re.sub(r"^\d{8}-\d{6}-?", "", folder.name) or "recording"
                return write_outputs(doc, result_folder(a.out, folder, folder), stem, a.to, transcript=False,
                                     offline=a.offline, source=a.source, data=folder)
            doc = parse_transcript(src.read_text(encoding="utf-8-sig"))
            if not doc["lines"]:
                raise RuntimeError("no text in the file")
            stem = src.stem[:-len(".transcript")] if src.stem.endswith(".transcript") else src.stem
            # A transcript in the output folder already (a meeting's own file) is translated beside itself, under its name;
            # any other file goes to this hour's folder, under a name of its own there (claim_stem, owner = the file).
            here = OUT is not None and not a.out and _within(src, OUT)
            return write_outputs(doc, src.parent if here else result_folder(a.out, src.parent), stem, a.to, transcript=False,
                                 protect=src, offline=a.offline, source=a.source, owner=str(src.resolve()))
        _each(a.files, work)


if __name__ == "__main__":
    main()
