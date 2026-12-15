from __future__ import annotations

from concurrent.futures import CancelledError, ThreadPoolExecutor
from dataclasses import replace
import threading

from PySide6.QtCore import QObject, QTimer, Signal, Slot, Qt
from PySide6.QtWidgets import QApplication

from .audio import AudioCapture, CuePlayer
from .desktop import TextDelivery
from .recognition import LocalRecognizer
from .settings import Settings, SettingsStore


class DictationController(QObject):
    changed = Signal()
    settings_changed = Signal(object)
    worker_finished = Signal(int, str, object)

    def __init__(self, settings: Settings, store: SettingsStore, *, capture=None, recognizer=None,
                 delivery=None, cues=None, executor=None, parent=None):
        super().__init__(parent)
        self.settings = settings.validated()
        self.store = store
        self.capture = capture or AudioCapture()
        self.recognizer = recognizer or LocalRecognizer()
        self.delivery = delivery or TextDelivery()
        self.cues = cues or CuePlayer()
        self.executor = executor or ThreadPoolExecutor(max_workers=1, thread_name_prefix="amanu-dictation")
        self.phase = "idle"
        self.message = ("Ready. Use your shortcut or Start dictation." if self.settings.enabled
                        else "Enable dictation, choose a model, then start speaking.")
        self.last_text = ""
        self.elapsed = 0.0
        self.level = 0.0
        self.epoch = 0
        self.cancel_event = threading.Event()
        self.future = None
        self.session_settings = self.settings
        self.target = None
        self.shortcut_down = False
        self.from_hold = False
        self.closed = False
        self.tick = QTimer(self)
        self.tick.setInterval(80)
        self.tick.timeout.connect(self._tick)
        self.cue_timer = QTimer(self)
        self.cue_timer.setSingleShot(True)
        self.cue_timer.timeout.connect(self._begin_capture)
        self.result_timer = QTimer(self)
        self.result_timer.setSingleShot(True)
        self.result_timer.timeout.connect(self.dismiss)
        self.idle_timer = QTimer(self)
        self.idle_timer.setSingleShot(True)
        self.idle_timer.timeout.connect(self._release_model)
        self.worker_finished.connect(self._finished, Qt.ConnectionType.QueuedConnection)

    @property
    def busy(self) -> bool:
        return self.phase in ("preparing", "listening", "processing")

    def _set(self, phase: str, message: str):
        self.phase, self.message = phase, message
        self.changed.emit()

    def _submit(self, kind: str, function, *args):
        token = self.epoch
        future = self.executor.submit(function, *args)
        self.future = future

        def finished(result):
            if not self.closed:
                try:
                    self.worker_finished.emit(token, kind, result)
                except RuntimeError:
                    pass
        future.add_done_callback(finished)

    def _new_request(self):
        self.epoch += 1
        self.cancel_event.set()
        self.cancel_event = threading.Event()
        self.result_timer.stop()
        self.idle_timer.stop()
        self.cue_timer.stop()
        self.elapsed, self.level = 0.0, 0.0

    def start(self, *, from_hold: bool = False):
        if self.closed or self.busy:
            return
        if not self.settings.enabled:
            self._set("failed", "Enable dictation in Settings first.")
            return
        self._new_request()
        self.from_hold = from_hold
        self.session_settings = self.settings
        self.target = self.delivery.target() if self.settings.output_mode == "insert" else None
        self._set("preparing", "Loading the local model. First use downloads model files; wait for Listening.")
        self._submit("prepare", self.recognizer.prepare, self.session_settings, self.cancel_event)

    def warmup(self):
        if self.closed or self.busy:
            return
        self._new_request()
        self.from_hold = False
        self.session_settings = self.settings
        self._set("preparing", "Downloading or loading the selected model. The microphone is off.")
        self._submit("warmup", self.recognizer.prepare, self.session_settings, self.cancel_event)

    def toggle(self):
        if self.phase == "listening":
            self.stop()
        elif self.phase == "preparing":
            self.cancel()
        elif self.phase != "processing":
            self.start()

    def shortcut_pressed(self):
        if self.shortcut_down:
            return
        self.shortcut_down = True
        if self.settings.shortcut_mode == "hold":
            self.start(from_hold=True)
        else:
            self.toggle()

    def shortcut_released(self):
        self.shortcut_down = False
        if not self.from_hold:
            return
        if self.phase == "listening":
            self.stop()
        elif self.phase == "preparing":
            self.cancel()

    def _begin_capture(self):
        if self.closed or self.phase != "preparing" or self.cancel_event.is_set():
            return
        if self.from_hold and not self.shortcut_down:
            self.cancel()
            return
        try:
            self.capture.start(self.session_settings)
        except Exception as error:
            self.fail(f"Cannot start the microphone: {error}")
            return
        self.tick.start()
        self._set("listening", "Speak naturally. Finish to transcribe, or cancel to discard.")

    def _tick(self):
        if self.phase != "listening":
            return
        try:
            self.elapsed, self.level = self.capture.elapsed, self.capture.level
            error = self.capture.failure
            limit = self.capture.reached_limit
        except Exception as error:
            self.fail(f"Cannot read the microphone: {error}")
            return
        if error:
            self.fail(error)
        elif limit:
            self.stop()
        else:
            self.changed.emit()

    def stop(self):
        if self.phase == "preparing":
            self.cancel()
            return
        if self.phase != "listening":
            return
        self.tick.stop()
        try:
            self.elapsed = self.capture.elapsed
            samples, rate = self.capture.stop()
            if self.capture.last_error:
                self.fail(self.capture.last_error)
                return
        except Exception as error:
            self.fail(f"Cannot finish microphone capture: {error}")
            return
        self.from_hold = False
        if self.session_settings.audio_cues:
            self.cues.play(self.session_settings.stop_cue, self.session_settings.cue_volume)
        self.level = 0
        self._set("processing", "Transcribing on this computer. You can cancel before text is delivered.")
        self._submit("transcribe", self.recognizer.transcribe, samples, rate, self.session_settings, self.cancel_event)

    @Slot(int, str, object)
    def _finished(self, token, kind, future):
        if self.closed or token != self.epoch or self.cancel_event.is_set():
            return
        self.future = None
        try:
            result = future.result()
        except CancelledError:
            self.cancel()
            return
        except Exception as error:
            self.fail(f"Local transcription failed: {error}")
            return
        if kind == "prepare":
            if self.from_hold and not self.shortcut_down:
                self.cancel()
                return
            delay = 0
            if self.session_settings.audio_cues:
                delay = self.cues.play(self.session_settings.start_cue, self.session_settings.cue_volume)
            # The start cue finishes before opening the microphone, so the
            # app's own cue is not fed into the recognizer.
            self.cue_timer.start(round(delay * 1000) + (40 if delay else 0))
        elif kind == "warmup":
            self._complete("Model ready. Start dictation whenever you are ready.")
        elif kind == "transcribe":
            text = result.strip()
            if not text:
                self._complete("No speech detected.")
                return
            # The generation check is repeated immediately before the only
            # output side effect. Cancelled requests cannot reach the clipboard.
            if token != self.epoch or self.cancel_event.is_set():
                return
            self.last_text = text
            try:
                message = self.delivery.deliver(text, self.session_settings.output_mode, self.target)
            except Exception as error:
                self._complete(f"Transcribed. Copy the result in Settings; clipboard failed: {error}")
                return
            self._complete(message)

    def _complete(self, message: str):
        self.from_hold = False
        self._set("done", message)
        self.result_timer.start(round(self.settings.result_display_seconds * 1000))
        self._schedule_release()

    def _close_capture(self):
        self.tick.stop()
        self.cue_timer.stop()
        try:
            self.capture.cancel()
        except Exception:
            pass
        try:
            self.cues.stop()
        except Exception:
            pass

    def cancel(self):
        if self.closed:
            return
        self.epoch += 1
        self.cancel_event.set()
        if self.future:
            self.future.cancel()
            self.future = None
        self._close_capture()
        self.from_hold = False
        self.target = None
        self.level = 0
        self.result_timer.stop()
        self._set("idle", "Dictation cancelled. Audio discarded; no text was delivered.")
        self._schedule_release()

    def fail(self, message: str):
        self.epoch += 1
        self.cancel_event.set()
        if self.future:
            self.future.cancel()
            self.future = None
        self._close_capture()
        self.from_hold = False
        self.target = None
        self.level = 0
        self.result_timer.stop()
        self._set("failed", message)
        self._schedule_release()

    def dismiss(self):
        if not self.busy:
            self._set("idle", "Ready. Use your shortcut or Start dictation.")

    def save_settings(self, settings: Settings):
        updated = self.store.save(settings)
        # Capture, target and model belong to the request's immutable settings.
        # Applying new settings cancels that request before re-registering keys.
        if self.busy:
            self.cancel()
        old_key = self.settings.model_key
        self.settings = updated
        self.shortcut_down = False
        if old_key != updated.model_key or not updated.enabled:
            self._release_model()
        self.settings_changed.emit(updated)
        self.changed.emit()
        return updated

    def save_position(self, display: str, x: float, y: float):
        updated = replace(self.settings, indicator_display=display, indicator_placement="custom", indicator_x=x, indicator_y=y)
        try:
            self.settings = self.store.save(updated)
        except Exception as error:
            self.message = f"The indicator moved, but its position could not be saved: {error}"
            self.changed.emit()
            return
        # Moving the indicator never interrupts an active utterance.
        self.settings_changed.emit(self.settings)

    def copy_last(self):
        if self.last_text:
            QApplication.clipboard().setText(self.last_text)
            self.message = "Last result copied."
            self.changed.emit()

    def _schedule_release(self):
        self.idle_timer.start(round(self.settings.model_idle_seconds * 1000))

    def _release_model(self):
        self.idle_timer.stop()
        if not self.closed:
            # This goes through the same single worker as recognition. A
            # cancelled native decoder must return before its model is freed.
            self.executor.submit(self.recognizer.release)

    def shutdown(self):
        if self.closed:
            return self.shutdown_future
        self.cancel()
        self.idle_timer.stop()
        self.closed = True
        self.shutdown_future = self.executor.submit(self.recognizer.release)
        self.executor.shutdown(wait=False)
        self.delivery.close()
        return self.shutdown_future
