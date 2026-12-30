"""Keeps the offline suite genuinely offline.

The suite used to be offline only by *control flow*: several tests call
``check_label_age`` with no fakes at all and never reach Audacity purely because
an early return fires first. That is fragile. On 2026-07-25 a mutation-test run
disabled one such early return, and the suite drove the user's real Audacity and
handed it a pytest temp file containing four bytes — raising a modal "Error
Opening File or Project" dialog that had to be dismissed by hand, and that can
wedge the scripting pipe.

So every test that is not marked ``audacity`` gets the outside world removed:
touching Audacity now fails loudly instead of doing it. A test that wants the
live layer faked in a particular way still monkeypatches it as before — the test
body runs after this fixture, so its own patches win.

The blocked names are the places where this package actually reaches out:

- ``pa.do``                  — every scripting-pipe command
- ``_query_with_connect_timeout`` - ``get_tracks``' own round-trip on the FIFOs,
                               bypassing pa.do. Tests that point the FIFO paths at
                               tmp_path get it back via ``real_connecting_query``.
- ``start_audacity``         - ``subprocess.run(["open", "-a", "Audacity"])``
- ``_probe_tracks_with_timeout`` — talks to the FIFOs directly, bypassing pa.do
- ``subprocess.run``         - every AppleScript / GUI keystroke goes through
                               ``run_osascript`` -> here, as does the
                               quantize_labels shell-out. ``git`` is the one
                               exception and is let through: it reaches a
                               tmp_path repo, never Audacity, and
                               ``git_tracking`` exists to parse git's own
                               output, which a fake would only assert against
                               our idea of it.
- ``psutil.Process.open_files`` - which files a live process holds open, read to
                               find the path of the project Audacity has open.
                               Read-only, but the answer would be whatever the
                               developer's Audacity has open at the time.
- ``APPLICATION_DIRS``       - the /Applications scan behind the "wrong Audacity
                               version" diagnostic. Emptied rather than blocked:
                               it is read on error paths several tests exercise,
                               and left alone those tests would assert against
                               whatever Audacity the developer's machine happens
                               to have installed.
- ``_dismissing_no_region_dialog`` — replaced by an idle stand-in rather than
                               blocked. It is a *background watcher*: blocking it
                               would raise inside a daemon thread, where pytest can
                               only report an unhandled-thread warning that names
                               no test. An idle watcher keeps the default "no
                               dialog appeared" path, which is what every test that
                               is not about the watcher expects.

``run_osascript`` itself is deliberately *not* blocked: several tests unit-test its
own logic (splitting, stripping, the Accessibility hint) with ``subprocess.run``
faked beneath it, which is legitimate offline work and still cannot reach osascript.

Tests marked ``audacity`` are exempt: they are meant to drive a real Audacity and
are deselected by default (``addopts = "-m 'not audacity'"``).
"""

import subprocess
import threading
from contextlib import contextmanager

import psutil
import pytest

from rebuildap import audacity_funcs as af
from rebuildap import audacity_present as ap

AUDACITY_MARKER = "audacity"
_REAL_SUBPROCESS_RUN = subprocess.run
_REAL_CONNECTING_QUERY = af._query_with_connect_timeout


@contextmanager
def _idle_watcher():
    """Stand-in for the no-region dialog watcher: nothing ever appears."""
    yield threading.Event()


def _forbidden(what):
    """A stand-in that fails the test rather than reaching the outside world."""

    def blocked(*args, **kwargs):
        detail = ""
        if args:
            detail = f" (called with {args[0]!r})"
        raise AssertionError(
            f"Offline test reached the live layer: {what}{detail}.\n"
            "Fake it in the test (monkeypatch), or mark the test "
            f"@pytest.mark.{AUDACITY_MARKER} if it is meant to drive a real "
            "Audacity. See tests/conftest.py."
        )

    return blocked


def _except_git(what):
    """Block subprocess.run, but let ``git`` through.

    git cannot reach Audacity, and the tests that use it drive a repo under
    tmp_path. Blocking it would force ``git_tracking`` to be tested against a
    fake of ``--porcelain -z``, which is the one thing such a test must not do:
    the module's whole job is parsing that format, so a fake would happily
    agree with the code's misreading of it.
    """
    blocked = _forbidden(what)

    def run(*args, **kwargs):
        command = args[0] if args else kwargs.get("args")
        if isinstance(command, (list, tuple)) and command and str(command[0]) == "git":
            return _REAL_SUBPROCESS_RUN(*args, **kwargs)
        return blocked(*args, **kwargs)

    return run


@pytest.fixture(autouse=True)
def no_live_audacity(request, monkeypatch):
    """Block every route to a real Audacity unless the test opts in."""
    if request.node.get_closest_marker(AUDACITY_MARKER):
        return  # this test is *supposed* to drive Audacity

    monkeypatch.setattr(af.pa, "do", _forbidden("pa.do"), raising=False)
    monkeypatch.setattr(
        af, "_query_with_connect_timeout", _forbidden("_query_with_connect_timeout")
    )
    monkeypatch.setattr(ap, "start_audacity", _forbidden("start_audacity"))
    monkeypatch.setattr(
        ap, "_probe_tracks_with_timeout", _forbidden("_probe_tracks_with_timeout")
    )
    # Beneath osascript and the quantize_labels shell-out. Tests that legitimately
    # fake a subprocess call patch it again in their own body, which wins.
    monkeypatch.setattr(subprocess, "run", _except_git("subprocess.run"))
    # Never the developer's real Audacity. Tests that need open files fake
    # process_iter with processes of their own, whose open_files this does not touch.
    monkeypatch.setattr(
        psutil.Process, "open_files", _forbidden("psutil.Process.open_files")
    )
    # No real /Applications, so the version diagnostic reports "nothing found"
    # by default. Tests about that diagnostic point it at a tmp_path instead.
    monkeypatch.setattr(ap, "APPLICATION_DIRS", ())
    # A watcher thread cannot be *blocked* usefully - it would raise where only
    # an unnamed thread warning surfaces - so it is stubbed idle instead.
    monkeypatch.setattr(af, "_dismissing_no_region_dialog", _idle_watcher)


@pytest.fixture
def real_connecting_query(no_live_audacity, monkeypatch):
    """Undo the block on ``_query_with_connect_timeout``.

    Only for tests that also point ``ap._SCRIPT_PIPE_TO``/``_FROM`` at tmp_path.
    """
    monkeypatch.setattr(af, "_query_with_connect_timeout", _REAL_CONNECTING_QUERY)
