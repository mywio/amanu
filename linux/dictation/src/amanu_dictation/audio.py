from __future__ import annotations

from dataclasses import dataclass
import threading
import weakref
import time
import numpy as np

from .settings import Settings


class CaptureError(RuntimeError):
    pass


@dataclass(frozen=True)
class Microphone:
    index: int
    identity: str
    label: str
    sample_rate: float


_captures = weakref.WeakSet()


def microphones() -> list[Microphone]:
    import sounddevice as sd
    # PortAudio enumerates devices only at initialization. All stream
    # lifecycle calls are made by the Qt thread, never by the audio callback.
    if not any(capture.stream is not None for capture in _captures):
        sd.stop()
        sd._terminate()
        sd._initialize()
    hosts = sd.query_hostapis()
    result = []
    seen: dict[str, int] = {}
    for index, item in enumerate(sd.query_devices()):
        if item["max_input_channels"] < 1:
            continue
        base = f"{hosts[item['hostapi']]['name']} / {item['name']}"
        seen[base] = seen.get(base, 0) + 1
        identity = f"{base} #{seen[base]}"
        result.append(Microphone(index, identity, base, float(item["default_samplerate"])))
    return result


class SampleBuffer:
    """A fixed allocation; the PortAudio callback cannot grow an utterance."""

    def __init__(self, maximum_samples: int):
        if maximum_samples <= 0:
            raise ValueError("The audio buffer must be positive.")
        self._data = np.empty(maximum_samples, dtype=np.float32)
        self.maximum_samples = maximum_samples
        self.count = 0
        self.level = 0.0
        self.last_buffer: float | None = None
        self.error: str | None = None
        self.closed = False
        self._lock = threading.Lock()

    def append(self, audio: np.ndarray, *, now: float, overflow: bool = False) -> None:
        with self._lock:
            if self.closed or self.error or self.count >= self.maximum_samples:
                return
            if overflow:
                self.error = "The microphone dropped audio. Try dictating again."
                return
            if audio.dtype != np.float32 or audio.ndim not in (1, 2) or (audio.ndim == 2 and audio.shape[1] == 0):
                self.error = "The microphone returned an unsupported audio buffer."
                return
            amount = min(len(audio), self.maximum_samples - self.count)
            if amount == 0:
                return
            target = self._data[self.count:self.count + amount]
            if audio.ndim == 1:
                np.copyto(target, audio[:amount])
            elif audio.shape[1] == 1:
                np.copyto(target, audio[:amount, 0])
            else:
                np.mean(audio[:amount], axis=1, out=target)
            if not np.isfinite(target).all():
                self.error = "The microphone returned invalid samples."
                return
            self.count += amount
            self.level = min(1.0, max(abs(float(target.min())), abs(float(target.max()))))
            self.last_buffer = now

    def snapshot(self) -> tuple[int, float, float | None, str | None]:
        with self._lock:
            return self.count, self.level, self.last_buffer, self.error

    def take(self) -> np.ndarray:
        with self._lock:
            if self.closed:
                return np.empty(0, dtype=np.float32)
            self.closed = True
            result = self._data[:self.count] if self.error is None else np.empty(0, dtype=np.float32)
            self._data = np.empty(0, dtype=np.float32)
            return result

    def discard(self) -> None:
        with self._lock:
            self.closed = True
            self._data = np.empty(0, dtype=np.float32)
            self.count = 0
            self.level = 0


class AudioCapture:
    def __init__(self, *, clock=time.monotonic):
        _captures.add(self)
        self.clock = clock
        self.stream = None
        self.buffer: SampleBuffer | None = None
        self.sample_rate = 16000.0
        self.started_at: float | None = None
        self.limit_seconds = 0.0
        self.last_error: str | None = None

    def start(self, settings: Settings) -> None:
        import sounddevice as sd
        self.cancel()
        settings = settings.validated()
        available = microphones()
        if settings.microphone:
            selected = next((item for item in available if item.identity == settings.microphone), None)
            if selected is None:
                raise CaptureError("The selected microphone is disconnected. Choose a microphone in Settings.")
            index = selected.index
        else:
            index = sd.default.device[0]
            selected = next((item for item in available if item.index == index), None)
        if selected is None:
            raise CaptureError("No default microphone is available. Choose a microphone in Settings.")
        for channels, rate in ((1, 16000.0), (1, selected.sample_rate), (2, 16000.0), (2, selected.sample_rate)):
            try:
                sd.check_input_settings(device=index, channels=channels, dtype="float32", samplerate=rate)
                break
            except sd.PortAudioError:
                continue
        else:
            raise CaptureError("This microphone does not support mono or stereo capture.")
        self.sample_rate = rate
        self.buffer = SampleBuffer(settings.sample_limit(rate))
        self.limit_seconds = self.buffer.maximum_samples / rate
        samples = self.buffer
        clock = self.clock

        def callback(indata, frames, timing, status):
            # Only the normalized samples and tiny status values leave this
            # callback. Recognition and resampling run after capture stops.
            samples.append(indata, now=clock(), overflow=bool(status.input_overflow))

        self.started_at = clock()
        try:
            self.stream = sd.InputStream(device=index, samplerate=rate, channels=channels,
                                         dtype="float32", callback=callback)
            self.stream.start()
        except Exception:
            self.cancel()
            raise

    @property
    def elapsed(self) -> float:
        return max(0.0, self.clock() - self.started_at) if self.started_at is not None else 0.0

    @property
    def level(self) -> float:
        return self.buffer.snapshot()[1] if self.buffer else 0.0

    @property
    def reached_limit(self) -> bool:
        return bool(self.buffer and (self.buffer.snapshot()[0] >= self.buffer.maximum_samples or self.elapsed >= self.limit_seconds))

    @property
    def failure(self) -> str | None:
        if self.last_error:
            return self.last_error
        if not self.buffer or self.started_at is None:
            return None
        count, _, last, error = self.buffer.snapshot()
        if error:
            self.last_error = error
        elif last is None and self.elapsed >= 3:
            self.last_error = "The microphone did not provide audio. Check its permissions and connection."
        elif last is not None and count < self.buffer.maximum_samples and self.clock() - last >= 3:
            self.last_error = "The microphone stopped providing audio. Reconnect it and try again."
        elif self.stream is not None:
            try:
                if not self.stream.active and not self.reached_limit:
                    self.last_error = "The microphone stream stopped. Start dictation again."
            except Exception:
                self.last_error = "The microphone disconnected. Reconnect it and try again."
        return self.last_error

    def stop(self) -> tuple[np.ndarray, float]:
        self.failure
        stream, self.stream = self.stream, None
        if stream is not None:
            try:
                stream.stop()
            except Exception as error:
                self.last_error = self.last_error or f"Cannot stop the microphone: {error}"
            finally:
                try:
                    stream.close()
                except Exception as error:
                    self.last_error = self.last_error or f"Cannot close the microphone: {error}"
        if self.buffer:
            self.last_error = self.last_error or self.buffer.snapshot()[3]
        if self.last_error:
            if self.buffer:
                self.buffer.discard()
            result = np.empty(0, dtype=np.float32)
        else:
            result = self.buffer.take() if self.buffer else np.empty(0, dtype=np.float32)
        self.buffer = None
        self.started_at = None
        return result, self.sample_rate

    def cancel(self) -> None:
        stream, self.stream = self.stream, None
        error = None
        if stream is not None:
            try:
                stream.abort()
            except Exception as failure:
                error = failure
            finally:
                try:
                    stream.close()
                except Exception as failure:
                    error = error or failure
        if self.buffer:
            self.buffer.discard()
        self.buffer = None
        self.started_at = None
        self.last_error = None
        if error:
            raise CaptureError(f"Cannot close the microphone: {error}")


def cue_samples(profile: str, volume: float) -> tuple[np.ndarray, int]:
    rate = 48000
    duration = 0.12
    frequencies = {"soft": 660, "bright": 1000, "low": 440}
    if profile not in frequencies or volume <= 0:
        return np.empty(0, dtype=np.float32), rate
    t = np.arange(int(rate * duration), dtype=np.float32) / rate
    envelope = np.sin(np.pi * t / duration) ** 2
    tone = np.sin(2 * np.pi * frequencies[profile] * t) * envelope * min(1, max(0, volume)) * 0.35
    return tone.astype(np.float32), rate


class CuePlayer:
    def play(self, profile: str, volume: float) -> float:
        samples, rate = cue_samples(profile, volume)
        if not len(samples):
            return 0
        try:
            import sounddevice as sd
            sd.play(samples, samplerate=rate, blocking=False)
            return len(samples) / rate
        except Exception:
            return 0

    def stop(self) -> None:
        try:
            import sounddevice as sd
            sd.stop()  # Only sounddevice convenience playback; not our InputStream.
        except Exception:
            pass
