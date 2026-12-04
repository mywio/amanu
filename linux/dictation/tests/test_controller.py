from concurrent.futures import Future
from dataclasses import replace

import numpy as np
import pytest

from amanu_dictation.controller import DictationController
from amanu_dictation.settings import Settings, SettingsStore


class Executor:
    def __init__(self):
        self.jobs = []
    def submit(self, function, *args):
        future = Future()
        self.jobs.append((future, function, args))
        return future
    def finish(self, index=0, *, result=None, run=True):
        future, function, args = self.jobs[index]
        if not future.running() and not future.set_running_or_notify_cancel():
            return
        if run:
            result = function(*args)
        future.set_result(result)
    def shutdown(self, wait=False):
        pass


class Capture:
    def __init__(self):
        self.started = 0
        self.cancelled = 0
        self.elapsed = 1.5
        self.level = .5
        self.failure = None
        self.last_error = None
        self.reached_limit = False
    def start(self, settings):
        self.started += 1
    def stop(self):
        return np.ones(16000, dtype=np.float32), 16000
    def cancel(self):
        self.cancelled += 1


class Recognizer:
    def prepare(self, settings, event):
        pass
    def transcribe(self, *args):
        return "Recognized words."
    def release(self):
        pass


class Delivery:
    def __init__(self):
        self.outputs = []
    def target(self):
        return None
    def deliver(self, text, mode, target):
        self.outputs.append(text)
        return "Copied."
    def close(self):
        pass


class Cues:
    def play(self, *args):
        return 0
    def stop(self):
        pass


@pytest.fixture
def controller(app, tmp_path):
    instance = DictationController(replace(Settings(), enabled=True, audio_cues=False), SettingsStore(tmp_path / "settings.json"),
                                   capture=Capture(), recognizer=Recognizer(), delivery=Delivery(), cues=Cues(), executor=Executor())
    yield instance
    instance.shutdown()


def drain(app):
    for _ in range(5):
        app.processEvents()


def test_cancelled_prepare_cannot_open_microphone_later(controller, app):
    controller.start()
    late = controller.executor.jobs[0][0]
    late.set_running_or_notify_cancel()
    controller.cancel()
    controller.start()
    late.set_result(None)
    drain(app)
    assert controller.phase == "preparing" and controller.capture.started == 0
    controller.executor.finish(1)
    drain(app)
    assert controller.phase == "listening" and controller.capture.started == 1


def test_cancelled_recognition_cannot_write_clipboard(controller, app):
    controller.start()
    controller.executor.finish()
    drain(app)
    controller.stop()
    late = controller.executor.jobs[1][0]
    late.set_running_or_notify_cancel()
    controller.cancel()
    late.set_result("This must not be delivered.")
    drain(app)
    assert controller.delivery.outputs == []
    assert controller.last_text == ""


def test_hold_released_during_warmup_does_not_begin_capture(controller, app):
    controller.settings = replace(controller.settings, shortcut_mode="hold")
    controller.shortcut_pressed()
    future = controller.executor.jobs[0][0]
    future.set_running_or_notify_cancel()
    controller.shortcut_released()
    future.set_result(None)
    drain(app)
    assert controller.capture.started == 0 and controller.phase == "idle"


def test_button_can_start_in_hold_mode_and_result_delivers_once(controller, app):
    controller.settings = replace(controller.settings, shortcut_mode="hold")
    controller.start()
    controller.executor.finish()
    drain(app)
    assert controller.phase == "listening"
    controller.stop()
    controller.executor.finish(1)
    drain(app)
    assert controller.phase == "done"
    assert controller.delivery.outputs == ["Recognized words."]


def test_device_failure_does_not_transcribe_partial_audio(controller, app):
    controller.start()
    controller.executor.finish()
    drain(app)
    controller.capture.failure = "Device disconnected."
    controller._tick()
    assert controller.phase == "failed"
    assert controller.capture.cancelled == 1
    assert len(controller.executor.jobs) == 1
    assert controller.delivery.outputs == []


def test_moving_indicator_preserves_active_utterance(controller, app):
    controller.start()
    controller.executor.finish()
    drain(app)
    controller.save_position("display-1", .3, .7)
    assert controller.phase == "listening" and controller.capture.cancelled == 0
    assert controller.settings.indicator_placement == "custom"
    assert controller.store.read().indicator_x == .3


def test_empty_recognition_does_not_erase_clipboard(controller, app):
    controller.start()
    controller.executor.finish()
    drain(app)
    controller.stop()
    controller.executor.finish(1, result="", run=False)
    drain(app)
    assert controller.message == "No speech detected."
    assert controller.delivery.outputs == []
