from dataclasses import fields, replace
import json
import errno
import os
import socket
import threading
import time

from PySide6.QtCore import QRect, QSize
import pytest

from amanu_dictation.desktop import FocusTarget, same_target
from amanu_dictation.indicator import custom_fractions, indicator_geometry
from amanu_dictation.ipc import CommandServer, decode_command, send_command, socket_path
from amanu_dictation.settings import PLACEMENTS, Settings


@pytest.mark.parametrize("placement", PLACEMENTS)
def test_every_indicator_preset_fits_negative_origin_display(placement):
    screen = QRect(-1920, 35, 1920, 1045)
    frame = indicator_geometry(screen, QSize(380, 128), placement, 24)
    assert screen.contains(frame)
    if "left" in placement:
        assert frame.x() == screen.x() + 24
    if "right" in placement:
        assert frame.right() == screen.right() - 24
    if placement.startswith("middle"):
        assert abs(frame.center().y() - screen.center().y()) <= 1


def test_custom_position_round_trips_and_oversize_clamps():
    screen = QRect(1100, -300, 1600, 900)
    frame = indicator_geometry(screen, QSize(380, 128), "custom", 24, .23, .87)
    x, y = custom_fractions(screen, frame, 24)
    assert x == pytest.approx(.23, abs=.001) and y == pytest.approx(.87, abs=.001)
    tiny = QRect(-10, -10, 100, 50)
    assert indicator_geometry(tiny, QSize(900, 300), "bottom-right", 100) == tiny


def test_focus_guard_rejects_different_field_cursor_window_and_missing_target():
    original = FocusTarget(10, 11, 9, object(), 5, ((5, 5),))
    assert same_target(original, original)
    assert not same_target(original, replace(original, field=object()))
    assert not same_target(original, replace(original, caret=6))
    assert not same_target(original, replace(original, window_id=12))
    assert not same_target(original, None)
    assert not same_target(None, None)


@pytest.mark.parametrize("message", [b'{"action":"paste","text":"secret"}', b'{"action":"toggle","text":"secret"}', b'[]', b'{"action":"unknown"}', b'x' * 1025])
def test_ipc_never_accepts_transcription_text(message):
    with pytest.raises((ValueError, TypeError)):
        decode_command(message)


def test_ipc_owner_only_round_trip_and_single_instance(app):
    path = socket_path()
    # Some hosted development sandboxes prohibit AF_UNIX bind entirely. CI
    # must exercise this integration instead of accepting that limitation.
    probe_path = str(path) + ".probe"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
            probe.bind(probe_path)
    except PermissionError as error:
        if error.errno == errno.EPERM and not os.environ.get("GITHUB_ACTIONS"):
            pytest.skip("This host prohibits Unix sockets; GitHub CI must run the IPC integration.")
        raise
    finally:
        if os.path.exists(probe_path):
            os.unlink(probe_path)
    received = []
    server = CommandServer(path=path)
    server.command.connect(received.append)
    server.start()
    info = path.stat()
    # Qt's UserAccessOption grants the owner 0700 on Unix. The execute bit
    # does not weaken socket isolation; ownership and zero group/other access
    # are the contract, rather than the exact permissions used for JSON files.
    assert info.st_uid == os.getuid()
    assert info.st_mode & 0o077 == 0
    assert info.st_mode & 0o600 == 0o600
    duplicate = CommandServer(path=path)
    with pytest.raises(RuntimeError):
        duplicate.start()
    result = []
    thread = threading.Thread(target=lambda: result.append(send_command("toggle", path=path)))
    thread.start()
    deadline = time.monotonic() + 3
    while thread.is_alive() and time.monotonic() < deadline:
        app.processEvents()
        thread.join(.005)
    assert result == [True] and received == ["toggle"]
    server.close()


def test_settings_window_exposes_every_persistent_field(app, monkeypatch, tmp_path):
    from amanu_dictation.controller import DictationController
    from amanu_dictation.settings import SettingsStore
    from amanu_dictation.window import SettingsWindow
    monkeypatch.setattr("amanu_dictation.window.microphones", lambda: [])
    controller = DictationController(Settings(), SettingsStore(tmp_path / "settings.json"))
    window = SettingsWindow(controller)
    assert set(window.controls) == {field.name for field in fields(Settings)}
    assert window.collect() == Settings()
    window.controls["enabled"].setChecked(True)
    assert window.save()
    assert controller.settings.enabled and controller.store.read().enabled
    window.allow_close = True
    window.close()
    controller.shutdown()


def test_wayland_shortcuts_share_socket_across_session_environments(monkeypatch):
    monkeypatch.setenv("WAYLAND_DISPLAY", "wayland-0")
    monkeypatch.setenv("DISPLAY", ":0")
    monkeypatch.setenv("XDG_SESSION_ID", "4")
    path = socket_path()
    monkeypatch.delenv("XDG_SESSION_ID")
    monkeypatch.setenv("DISPLAY", ":1")
    assert socket_path() == path
    monkeypatch.setenv("WAYLAND_DISPLAY", "wayland-1")
    assert socket_path() != path
