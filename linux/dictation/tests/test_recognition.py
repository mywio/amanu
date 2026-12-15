from concurrent.futures import CancelledError
from dataclasses import replace
import threading
from types import SimpleNamespace

import numpy as np
import pytest

from amanu_dictation.recognition import LocalRecognizer, normalize_audio
from amanu_dictation.settings import Settings


class Hardware:
    @staticmethod
    def get_cuda_device_count():
        return 0
    @staticmethod
    def get_supported_compute_types(device, device_index=0):
        return {"int8", "float32"}


def test_fileless_local_transcription_reuses_model_but_resets_context(tmp_path):
    calls = []
    models = []
    class Model:
        def __init__(self, name, **kwargs):
            models.append((name, kwargs))
        def transcribe(self, audio, **kwargs):
            assert isinstance(audio, np.ndarray) and audio.dtype == np.float32
            calls.append((audio.copy(), kwargs))
            return iter((SimpleNamespace(text=" Hello "), SimpleNamespace(text="world."))), None
    recognizer = LocalRecognizer(model_factory=Model, hardware=Hardware)
    settings = replace(Settings(), cache_directory=str(tmp_path / "models"), model="tiny", language=" EN ")
    for _ in range(2):
        result = recognizer.transcribe(np.ones(4800, dtype=np.float32) * .02, 48000, settings, threading.Event())
        assert result == "Hello world."
    assert len(models) == 1
    assert models[0][1]["compute_type"] == "int8"
    assert all(kwargs["condition_on_previous_text"] is False and kwargs["language"] == "en" for _, kwargs in calls)
    assert all(len(audio) == 1600 for audio, _ in calls)
    assert not list(tmp_path.rglob("*.*")), "No audio or transcript file is written"
    recognizer.release()
    assert recognizer._model is None


def test_cancelled_segment_is_never_returned():
    cancelled = threading.Event()
    class Model:
        def __init__(self, *args, **kwargs):
            pass
        def transcribe(self, audio, **kwargs):
            def segments():
                yield SimpleNamespace(text="first")
                cancelled.set()
                yield SimpleNamespace(text="late")
            return segments(), None
    recognizer = LocalRecognizer(model_factory=Model, hardware=Hardware)
    with pytest.raises(CancelledError):
        recognizer.transcribe(np.ones(16000, dtype=np.float32), 16000, Settings(), cancelled)


def test_silence_and_short_audio_do_not_load_model():
    def unexpected(*args, **kwargs):
        raise AssertionError("Silence must not load a recognizer")
    recognizer = LocalRecognizer(model_factory=unexpected, hardware=Hardware)
    assert recognizer.transcribe(np.zeros(16000, dtype=np.float32), 16000, Settings(), threading.Event()) == ""
    assert recognizer.transcribe(np.ones(100, dtype=np.float32), 16000, Settings(), threading.Event()) == ""


def test_unavailable_cuda_does_not_silently_switch_to_cpu():
    recognizer = LocalRecognizer(hardware=Hardware)
    with pytest.raises(ValueError, match="CUDA"):
        recognizer.prepare(replace(Settings(), device="cuda"), threading.Event())


def test_resampling_rejects_corrupt_audio():
    with pytest.raises(ValueError):
        normalize_audio(np.array([np.nan], dtype=np.float32), 16000)
    with pytest.raises(ValueError):
        normalize_audio(np.zeros((10, 2), dtype=np.float32), 16000)
