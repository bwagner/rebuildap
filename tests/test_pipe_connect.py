"""The first pipe call must not wait forever for Audacity to connect.

On 2026-12-30 `transpose` hung silently from the hotkey: rebuildap and Audacity were
both blocked opening the to-pipe and never met. These tests use real FIFOs under
tmp_path with a thread playing Audacity; nothing here can reach the real pipe.
"""

import os
import threading
import time

import pytest

import rebuildap
from rebuildap import audacity_funcs as af
from rebuildap import audacity_present as ap

SHORT_TIMEOUT = 0.2
BACK_TO_BACK_REQUESTS = 30
TEST_DEADLINE = 5.0
REPLY = '[ { "name":"chords", "kind":"label" } ]\nBatchCommand finished: OK\n\n'


@pytest.fixture
def pipes(tmp_path, monkeypatch, real_connecting_query):
    to, from_ = tmp_path / "to", tmp_path / "from"
    os.mkfifo(to)
    os.mkfifo(from_)
    monkeypatch.setattr(ap, "_SCRIPT_PIPE_TO", str(to))
    monkeypatch.setattr(ap, "_SCRIPT_PIPE_FROM", str(from_))
    monkeypatch.setattr(af, "PIPE_CONNECT_TIMEOUT", SHORT_TIMEOUT)
    monkeypatch.setattr(af, "_CONNECT_ATTEMPT_SECONDS", SHORT_TIMEOUT / 2)
    return to, from_


def _serve(pipes, reply=REPLY, delay=0.0):
    """Play Audacity for one session, opening the FIFOs in its order."""
    received = []

    def server():
        with open(pipes[0]) as commands, open(pipes[1], "w") as replies:
            received.append(commands.readline())
            if not received[-1]:
                return  # the client hung up without sending anything
            time.sleep(delay)
            replies.write(reply)

    thread = threading.Thread(target=server, daemon=True)
    thread.start()
    return received, thread


def test_get_tracks_reads_the_reply(pipes):
    received, server = _serve(pipes)
    assert af.get_tracks() == [{"name": "chords", "kind": "label"}]
    server.join(TEST_DEADLINE)
    assert received == ['GetInfo: Type="Tracks" Format="JSON"\n']


def test_get_tracks_gives_up_when_audacity_never_connects(pipes):
    started = time.monotonic()
    with pytest.raises(TimeoutError, match="did not connect"):
        af.get_tracks()
    assert time.monotonic() - started < TEST_DEADLINE


def test_get_tracks_gives_up_when_only_one_pipe_connects(pipes):
    release = threading.Event()

    def half_server():
        with open(pipes[0]):
            release.wait(TEST_DEADLINE)

    threading.Thread(target=half_server, daemon=True).start()
    try:
        with pytest.raises(TimeoutError, match="did not connect"):
            af.get_tracks()
    finally:
        release.set()


def test_a_slow_reply_is_waited_for(pipes):
    """Giving up after sending makes Audacity's late reply kill it (SIGPIPE)."""
    _serve(pipes, delay=SHORT_TIMEOUT * 3)
    assert af.get_tracks()


def test_nothing_is_sent_when_audacity_connects_after_the_timeout(pipes):
    timed_out = threading.Event()
    received = []

    def late_server():
        with open(pipes[0]) as commands:
            timed_out.wait(TEST_DEADLINE)
            with open(pipes[1], "w"):
                received.append(commands.readline())

    server = threading.Thread(target=late_server, daemon=True)
    server.start()
    with pytest.raises(TimeoutError):
        af.get_tracks()
    timed_out.set()
    server.join(TEST_DEADLINE)
    assert received == [""]  # EOF: the abandoned attempts hung up without a command


def test_a_connection_audacity_closes_early_does_not_loop(pipes):
    _serve(pipes, reply="")
    with pytest.raises(TimeoutError):
        af.get_tracks()


@pytest.mark.parametrize("gap", [0.0, 0.02], ids=["at once", "after a gap"])
def test_back_to_back_requests_survive_recreated_pipes(pipes, monkeypatch, gap):
    """Audacity deletes and recreates both FIFOs after every client.

    The first version of the timeout read that gap as "module not enabled", so
    every transpose failed on its second request.
    """
    monkeypatch.setattr(af, "PIPE_CONNECT_TIMEOUT", TEST_DEADLINE)
    to, from_ = pipes

    def server():
        for _ in range(BACK_TO_BACK_REQUESTS):
            with open(to) as commands, open(from_, "w") as replies:
                while commands.readline():
                    replies.write(REPLY)
                    replies.flush()
            to.unlink()
            from_.unlink()
            time.sleep(gap)
            os.mkfifo(from_)
            os.mkfifo(to)

    threading.Thread(target=server, daemon=True).start()
    for _ in range(BACK_TO_BACK_REQUESTS):
        assert af.get_tracks()


def test_a_failed_command_is_an_error(pipes):
    _serve(pipes, reply="BatchCommand finished: Failed!\n\n")
    with pytest.raises(af.pa.PyAudacityException):
        af.get_tracks()


def test_missing_pipes_name_the_module(pipes):
    for pipe in pipes:
        pipe.unlink()
    with pytest.raises(ap.ScriptPipeUnavailableError, match="mod-script-pipe"):
        af.get_tracks()
    assert not any(pipe.exists() for pipe in pipes)


def test_transpose_reports_the_timeout_and_fails(pipes, monkeypatch, capsys):
    monkeypatch.setattr(ap, "is_audacity_running", lambda: True)
    monkeypatch.setattr(ap, "is_audacity_window_open", lambda: True)
    assert rebuildap.main(["transpose", "3"]) == 1
    # The hotkey alert shows only the first line, so that one must say what to do.
    first_line = capsys.readouterr().err.splitlines()[0]
    assert "did not connect" in first_line
    assert "reopen" in first_line
