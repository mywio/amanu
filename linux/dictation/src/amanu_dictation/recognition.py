from __future__ import annotations

from concurrent.futures import CancelledError
import gc
from math import gcd
import threading
import numpy as np

from .settings import Settings


def check_cancelled(cancelled: threading.Event) -> None:
    if cancelled.is_set():
        raise CancelledError()


def normalize_audio(samples: np.ndarray, sample_rate: float) -> np.ndarray:
    if samples.ndim != 1 or not np.isfinite(samples).all():
        raise ValueError("Invalid dictation audio.")
    if not 8000 <= sample_rate <= 384000:
        raise ValueError("Unsupported microphone sample rate.")
    if sample_rate == 16000:
        return np.ascontiguousarray(samples, dtype=np.float32)
    from scipy.signal import resample_poly
    native = round(sample_rate)
    divisor = gcd(native, 16000)
    return resample_poly(samples, 16000 // divisor, native // divisor).astype(np.float32, copy=False)


class LocalRecognizer:
    """Called only by one serialized worker; it never receives an audio path."""

    def __init__(self, *, model_factory=None, hardware=None):
        self._model_factory = model_factory
        self._hardware = hardware
        self._model = None
        self._key = None

    def prepare(self, settings: Settings, cancelled: threading.Event) -> None:
        settings = settings.validated()
        check_cancelled(cancelled)
        if self._key == settings.model_key and self._model is not None:
            return
        self.release()
        if self._hardware is None:
            import ctranslate2
            hardware = ctranslate2
        else:
            hardware = self._hardware
        device = settings.device
        if device == "auto":
            device = "cuda" if hardware.get_cuda_device_count() else "cpu"
        if device == "cuda" and hardware.get_cuda_device_count() <= settings.device_index:
            raise ValueError("The selected CUDA device is unavailable. Choose CPU or install the required CUDA runtime.")
        compute = settings.compute_type
        if compute == "auto":
            compute = "float16" if device == "cuda" else "int8"
        supported = hardware.get_supported_compute_types(device, device_index=settings.device_index)
        if compute not in supported:
            raise ValueError(f"{compute} is unavailable on {device}. Supported types: {', '.join(sorted(supported))}.")
        if self._model_factory is None:
            from faster_whisper import WhisperModel
            factory = WhisperModel
        else:
            factory = self._model_factory
        settings.cache_path.mkdir(parents=True, exist_ok=True)
        model = factory(settings.model, device=device, device_index=settings.device_index,
                        compute_type=compute, cpu_threads=settings.cpu_threads, num_workers=1,
                        download_root=str(settings.cache_path))
        if cancelled.is_set():
            del model
            gc.collect()
            raise CancelledError()
        self._model = model
        self._key = settings.model_key

    def transcribe(self, samples: np.ndarray, sample_rate: float, settings: Settings,
                   cancelled: threading.Event) -> str:
        settings = settings.validated()
        check_cancelled(cancelled)
        audio = normalize_audio(samples, sample_rate)
        if len(audio) < 1600 or not len(audio) or float(np.max(np.abs(audio))) <= 1e-7:
            return ""
        self.prepare(settings, cancelled)
        check_cancelled(cancelled)
        segments, _ = self._model.transcribe(
            audio, language=None if settings.language == "auto" else settings.language,
            task="transcribe", beam_size=settings.beam_size, condition_on_previous_text=False,
            temperature=0.0, vad_filter=True, word_timestamps=False,
        )
        text = []
        try:
            for segment in segments:
                check_cancelled(cancelled)
                if segment.text.strip():
                    text.append(segment.text.strip())
            check_cancelled(cancelled)
        finally:
            close = getattr(segments, "close", None)
            if close:
                close()
        return " ".join(text)

    def release(self) -> None:
        self._model = None
        self._key = None
        gc.collect()
