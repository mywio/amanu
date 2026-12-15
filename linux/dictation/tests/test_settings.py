from dataclasses import replace
import json
import os

import pytest

from amanu_dictation.settings import Settings, SettingsStore, normalize_shortcut


def test_settings_round_trip_and_private_atomic_file(tmp_path):
    path = tmp_path / "settings.json"
    store = SettingsStore(path)
    wanted = replace(Settings(), enabled=True, model="base", language=" EN ", max_buffer_mb=22.5,
                     shortcut="alt + control + space", indicator_placement="custom", indicator_x=.23)
    saved = store.save(wanted)
    assert store.read() == saved
    assert saved.language == "en"
    assert saved.shortcut == "Ctrl+Alt+Space"
    assert path.stat().st_mode & 0o777 == 0o600
    assert [item for item in tmp_path.iterdir() if item.is_file()] == [path]


@pytest.mark.parametrize("field,value", [
    ("max_duration_seconds", float("nan")), ("max_buffer_mb", float("inf")),
    ("max_buffer_mb", 0), ("max_duration_seconds", -1), ("cpu_threads", True),
    ("cpu_threads", 2.5), ("enabled", "false"), ("model", "remote-api"),
    ("cue_volume", 2), ("indicator_opacity", .1), ("indicator_x", -1),
    ("language", "English"), ("shortcut", "Space"), ("shortcut", "Ctrl+Ctrl+A"),
])
def test_invalid_settings_rejected(field, value):
    with pytest.raises(ValueError):
        replace(Settings(), **{field: value}).validated()


def test_missing_fields_migrate_and_future_fields_are_preserved(tmp_path):
    path = tmp_path / "settings.json"
    path.write_text(json.dumps({"model": "small", "futureVersion": {"foo": 7}}))
    store = SettingsStore(path)
    current = store.read()
    assert current.max_duration_seconds == 300
    assert current.indicator_placement == "top-center"
    store.save(replace(current, enabled=True))
    assert json.loads(path.read_text())["futureVersion"] == {"foo": 7}


def test_invalid_existing_file_and_failed_replace_are_not_overwritten(tmp_path, monkeypatch):
    path = tmp_path / "settings.json"
    path.write_text('{"max_buffer_mb": "broken"}')
    store = SettingsStore(path)
    with pytest.raises(ValueError):
        store.save(Settings())
    assert path.read_text() == '{"max_buffer_mb": "broken"}'
    path.write_text('{"model": "tiny"}')
    monkeypatch.setattr(os, "replace", lambda *args: (_ for _ in ()).throw(OSError("Disk full")))
    with pytest.raises(OSError):
        store.save(Settings())
    assert path.read_text() == '{"model": "tiny"}'
    assert len([item for item in tmp_path.iterdir() if item.is_file()]) == 1


def test_capture_limit_uses_first_of_duration_and_bytes():
    assert Settings().sample_limit(16000) == 4_800_000
    assert replace(Settings(), max_buffer_mb=1).sample_limit(48000) == 250_000
    assert replace(Settings(), max_duration_seconds=1).sample_limit(16000) == 16_000


def test_shortcut_conflict_and_canonical_navigation():
    assert normalize_shortcut("super + shift + PageUp") == "Shift+Super+Page_Up"
    assert normalize_shortcut("Shift+Super+Page_Up") == "Shift+Super+Page_Up"
    with pytest.raises(ValueError):
        replace(Settings(), cancel_shortcut="Ctrl+Alt+Space").validated()
