import numpy as np
import pytest

from amanu_dictation.audio import AudioCapture, CaptureError, SampleBuffer, cue_samples


def test_stereo_is_mixed_once_and_buffer_never_grows():
    buffer = SampleBuffer(3)
    buffer.append(np.array([[1, -1], [.4, .8], [1, 1], [.2, .2]], dtype=np.float32), now=7)
    buffer.append(np.ones((10, 2), dtype=np.float32), now=8)
    result = buffer.take()
    np.testing.assert_allclose(result, [0, .6, 1])
    assert result.nbytes == 12
    assert buffer.take().size == 0
    buffer.append(np.ones(2, dtype=np.float32), now=9)
    assert buffer.count == 3


@pytest.mark.parametrize("kind", ["overflow", "nan", "wrong-format"])
def test_bad_capture_discards_every_sample(kind):
    buffer = SampleBuffer(10)
    buffer.append(np.ones(2, dtype=np.float32), now=1)
    audio = np.array([np.nan], dtype=np.float32) if kind == "nan" else np.ones(2, dtype=np.float64 if kind == "wrong-format" else np.float32)
    buffer.append(audio, now=2, overflow=kind == "overflow")
    assert buffer.snapshot()[3]
    assert buffer.take().size == 0


class FailingStream:
    active = True

    def __init__(self):
        self.closed = False

    def stop(self):
        raise RuntimeError("device gone")

    abort = stop

    def close(self):
        self.closed = True
        raise RuntimeError("already gone")


def capture_with_stream():
    capture = AudioCapture(clock=lambda: 1)
    capture.started_at = 0
    capture.limit_seconds = 10
    capture.stream = FailingStream()
    capture.buffer = SampleBuffer(10)
    capture.buffer.append(np.ones(2, dtype=np.float32), now=1)
    return capture


def test_stop_and_cancel_cleanup_survive_portaudio_errors():
    capture = capture_with_stream()
    stream = capture.stream
    result, _ = capture.stop()
    assert stream.closed
    assert result.size == 0
    assert capture.stream is None and capture.buffer is None and capture.started_at is None
    assert "stop" in capture.last_error
    capture = capture_with_stream()
    with pytest.raises(CaptureError):
        capture.cancel()
    assert capture.stream is None and capture.buffer is None and capture.started_at is None


def test_no_buffers_and_stalled_device_are_distinct_from_silence():
    time = [0.0]
    capture = AudioCapture(clock=lambda: time[0])
    capture.started_at = 0
    capture.limit_seconds = 10
    capture.buffer = SampleBuffer(100)
    time[0] = 3.1
    assert "did not provide audio" in capture.failure
    capture.last_error = None
    capture.buffer.append(np.zeros(10, dtype=np.float32), now=3)
    assert capture.failure is None
    time[0] = 7
    assert "stopped providing audio" in capture.failure


def test_stop_drains_callback_before_returning_audio():
    capture = AudioCapture(clock=lambda: .5)
    capture.started_at = 0
    capture.limit_seconds = 10
    capture.buffer = SampleBuffer(10)
    buffer = capture.buffer

    class Stream:
        active = True
        def stop(self):
            buffer.append(np.array([.1, .2], dtype=np.float32), now=.5)
        def close(self):
            pass

    capture.stream = Stream()
    samples, _ = capture.stop()
    np.testing.assert_allclose(samples, [.1, .2])


def test_cues_are_finite_faded_memory_arrays():
    audio, rate = cue_samples("soft", .5)
    assert audio.dtype == np.float32 and rate == 48000
    assert np.isfinite(audio).all() and len(audio) == 5760
    assert audio[0] == 0 and abs(audio[-1]) < .0001
    assert cue_samples("none", 1)[0].size == 0


def test_stereo_only_input_refreshes_and_downmixes(monkeypatch):
    import sounddevice as sd
    from amanu_dictation.settings import Settings

    events = []
    monkeypatch.setattr(sd, "stop", lambda: None)
    monkeypatch.setattr(sd, "_terminate", lambda: events.append("terminate"))
    monkeypatch.setattr(sd, "_initialize", lambda: events.append("initialize"))
    monkeypatch.setattr(sd, "query_hostapis", lambda: [{"name": "ALSA"}])
    monkeypatch.setattr(sd, "query_devices", lambda: [
        dict(max_input_channels=2, name="Interface", hostapi=0, default_samplerate=48000)
    ])

    def check(*, channels, samplerate, **kwargs):
        if channels != 2 or samplerate != 48000:
            raise sd.PortAudioError("unsupported format")

    class Stream:
        active = True

        def __init__(self, *, callback, channels, **kwargs):
            assert channels == 2
            self.callback = callback

        def start(self):
            status = sd.CallbackFlags()
            self.callback(np.array([[0.2, 0.6]], dtype=np.float32), 1, None, status)

        def stop(self):
            pass

        def close(self):
            pass

    monkeypatch.setattr(sd, "check_input_settings", check)
    monkeypatch.setattr(sd, "InputStream", Stream)
    capture = AudioCapture()
    capture.start(Settings(microphone="ALSA / Interface #1"))
    samples, rate = capture.stop()
    assert events == ["terminate", "initialize"]
    assert rate == 48000
    np.testing.assert_allclose(samples, [0.4])
