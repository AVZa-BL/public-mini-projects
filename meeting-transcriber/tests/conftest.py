import signal
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).parent.parent))
import mt


@pytest.fixture(autouse=True)
def _signal_handlers_as_they_were():
    """follow() installs SIGINT/SIGTERM/SIGHUP handlers and never puts the old ones back (its process ends after it): in
    pytest they would outlive the test, so a later test's SIGINT would no longer raise KeyboardInterrupt (it would record
    to its limit instead) and pytest could no longer be stopped by SIGTERM or Ctrl+C. Each test gets them back."""
    names = [name for name in ("SIGINT", "SIGTERM", "SIGHUP") if hasattr(signal, name)]
    saved = {name: signal.getsignal(getattr(signal, name)) for name in names}
    yield
    for name, handler in saved.items():
        if handler is not None:                      # None: a handler not installed from Python, which cannot be put back
            signal.signal(getattr(signal, name), handler)


@pytest.fixture(autouse=True)
def _lock_files_of_its_own(monkeypatch, tmp_path_factory):
    """Every test of every file has mt.py's lock files (live.lock, the translation model's slot) in a folder of its own,
    and no live marker counted as this process's. Since 1.15.1 a processing job pauses while live.lock is held by another
    process, and every `record` holds it: a test must not wait for the real app's recording on this Mac, for another test
    run, or for a marker an earlier test left behind. No @@STAGE has been sent yet either, as in a new process (a job
    that paused for a recording sends the one before the pause again), and no "Go on anyway" was asked (1.18.0)."""
    monkeypatch.setattr(mt, "LOCK_DIR", str(tmp_path_factory.mktemp("locks")))
    monkeypatch.setattr(mt, "_OWN_MARKERS", set())
    monkeypatch.setattr(mt, "_STAGE", [None])
    monkeypatch.setattr(mt, "_GO_ON", mt.threading.Event())
    monkeypatch.setattr(mt, "_WENT_ON", [])
    monkeypatch.setattr(mt, "_HOLDERS_SEEN", [])
