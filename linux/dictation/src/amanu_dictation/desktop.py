from __future__ import annotations

from dataclasses import dataclass
import os
import time

from PySide6.QtCore import QObject, QSocketNotifier, QTimer, Signal
from PySide6.QtWidgets import QApplication

from .settings import Settings, normalize_shortcut


def is_wayland() -> bool:
    app = QApplication.instance()
    return (os.environ.get("XDG_SESSION_TYPE", "").lower() == "wayland"
            or bool(os.environ.get("WAYLAND_DISPLAY"))
            or bool(app and app.platformName().startswith("wayland")))


def is_x11() -> bool:
    app = QApplication.instance()
    return not is_wayland() and bool(os.environ.get("DISPLAY")) and (app is None or app.platformName() == "xcb")


class GlobalShortcuts(QObject):
    pressed = Signal()
    released = Signal()
    cancelled = Signal()
    failure = Signal(str)

    def __init__(self, parent=None):
        super().__init__(parent)
        self.display = None
        self.notifier = None
        self.bindings = {}
        self.held = False
        self.release_timer = QTimer(self)
        self.release_timer.setSingleShot(True)
        self.release_timer.setInterval(30)
        self.release_timer.timeout.connect(self._release)

    def configure(self, settings: Settings) -> str:
        self.close()
        if not settings.enabled:
            return "Dictation is disabled."
        if not is_x11():
            return "Bind amanu-dictation --toggle in your compositor. Hold mode uses --press and --release."
        from Xlib import X, XK, display
        errors = []
        try:
            self.display = display.Display()
            root = self.display.screen().root
            num_lock = 0
            num_key = self.display.keysym_to_keycode(XK.string_to_keysym("Num_Lock"))
            for index, keycodes in enumerate(self.display.get_modifier_mapping()):
                if num_key and num_key in keycodes:
                    num_lock |= 1 << index
            ignore = X.LockMask | num_lock
            modifier_masks = {"Ctrl": X.ControlMask, "Alt": X.Mod1Mask,
                              "Shift": X.ShiftMask, "Super": X.Mod4Mask}
            self.modifier_mask = X.ShiftMask | X.ControlMask | X.Mod1Mask | X.Mod4Mask
            self.ignore_mask = ignore
            for action, shortcut in (("dictation", settings.shortcut), ("cancel", settings.cancel_shortcut)):
                parts = normalize_shortcut(shortcut).split("+")
                key = parts[-1]
                keysym = XK.string_to_keysym("space" if key == "Space" else key)
                if not keysym:
                    raise ValueError(f"The current keyboard does not provide {key}.")
                keycode = self.display.keysym_to_keycode(keysym)
                if not keycode and len(key) == 1:
                    keycode = self.display.keysym_to_keycode(XK.string_to_keysym(key.lower()))
                if not keycode:
                    raise ValueError(f"The current keyboard does not provide {key}.")
                modifiers = 0
                for part in parts[:-1]:
                    modifiers |= modifier_masks[part]
                self.bindings[(keycode, modifiers)] = action
                for extra in {0, X.LockMask, num_lock, ignore}:
                    root.grab_key(keycode, modifiers | extra, False, X.GrabModeAsync, X.GrabModeAsync,
                                  onerror=lambda error, request: errors.append(error))
            self.display.sync()
            if errors:
                raise ValueError("A dictation shortcut is already used by another application. Choose a different shortcut.")
            self.notifier = QSocketNotifier(self.display.fileno(), QSocketNotifier.Type.Read, self)
            self.notifier.activated.connect(self._read)
            return f"Global shortcut ready: {settings.shortcut}."
        except Exception as error:
            self.close()
            return f"Global shortcuts unavailable: {error} Use the buttons or compositor commands."

    def _read(self, *_):
        from Xlib import X
        try:
            while self.display and self.display.pending_events():
                event = self.display.next_event()
                if event.type == X.KeyPress:
                    action = self.bindings.get((event.detail, event.state & self.modifier_mask))
                    if action == "cancel":
                        self.cancelled.emit()
                    elif action == "dictation":
                        self.release_timer.stop()
                        if not self.held:
                            self.held = True
                            self.pressed.emit()
                elif event.type == X.KeyRelease and self.held:
                    if any(code == event.detail and action == "dictation" for (code, _), action in self.bindings.items()):
                        # X11 repeat is a release/press pair. Defer only the release,
                        # so a held shortcut cannot start a succession of utterances.
                        self.release_code = event.detail
                        self.release_timer.start()
        except Exception as error:
            self.close()
            self.failure.emit(f"Global shortcuts stopped: {error}")

    def _release(self):
        if self.held and self.display:
            # Check physical state even when the Qt event loop was blocked
            # long enough for the repeat press to be waiting in Xlib.
            try:
                keys = self.display.query_keymap()
                self._read()
                code = self.release_code
                if keys[code >> 3] & (1 << (code & 7)):
                    return
            except Exception as error:
                self.close()
                self.failure.emit(f"Global shortcuts stopped: {error}")
                return
        if self.held:
            self.held = False
            self.released.emit()

    def close(self):
        self.release_timer.stop()
        if self.notifier:
            self.notifier.setEnabled(False)
            self.notifier.deleteLater()
            self.notifier = None
        if self.display:
            from Xlib import X
            try:
                self.display.screen().root.ungrab_key(X.AnyKey, X.AnyModifier)
                self.display.sync()
            except Exception:
                pass
            self.display.close()
            self.display = None
        self.bindings.clear()
        self.held = False


@dataclass(frozen=True)
class FocusTarget:
    window_id: int
    input_id: int
    process_id: int
    field: object
    caret: int
    selections: tuple


def same_target(before: FocusTarget | None, after: FocusTarget | None) -> bool:
    return before is not None and after is not None and before == after


class TextDelivery:
    """Clipboard is universal. X11 paste additionally requires a stable field."""

    def __init__(self):
        self.display = None
        self.atspi = None
        if is_x11():
            try:
                from Xlib import display
                self.display = display.Display()
                import pyatspi
                self.atspi = pyatspi
            except Exception:
                pass

    @property
    def supports_insertion(self) -> bool:
        return self.display is not None and self.atspi is not None and is_x11()

    def _property(self, window, name):
        from Xlib import X
        value = window.get_full_property(self.display.intern_atom(name), X.AnyPropertyType)
        return value.value if value is not None else None

    def target(self) -> FocusTarget | None:
        if not self.supports_insertion:
            return None
        try:
            root = self.display.screen().root
            active = self._property(root, "_NET_ACTIVE_WINDOW")
            focused = self.display.get_input_focus().focus
            input_id = getattr(focused, "id", 0)
            if not input_id or input_id <= 1 or active is None or not len(active):
                return None
            window = self.display.create_resource_object("window", int(active[0]))
            classes = " ".join(window.get_wm_class() or ()).lower()
            if any(name in classes for name in ("terminal", "xterm", "konsole", "alacritty", "kitty", "wezterm", "terminator", "tilix", "urxvt", "rxvt", "ghostty", "foot")):
                return None
            pid = self._property(window, "_NET_WM_PID")
            if pid is None or not len(pid) or int(pid[0]) == os.getpid():
                return None
            process_id = int(pid[0])
            api = self.atspi
            desktop = api.Registry.getDesktop(0)
            deadline = time.monotonic() + 0.25
            queue = []
            for index in range(desktop.childCount):
                app = desktop.getChildAtIndex(index)
                if app and app.get_process_id() == process_id:
                    queue.append(app)
            seen = 0
            while queue and seen < 2000 and time.monotonic() < deadline:
                item = queue.pop()
                seen += 1
                role = item.getRole()
                if role in (api.ROLE_PASSWORD_TEXT, api.ROLE_TERMINAL):
                    continue
                state = item.getState()
                if state.contains(api.STATE_FOCUSED):
                    if not all(state.contains(value) for value in (api.STATE_EDITABLE, api.STATE_ENABLED, api.STATE_SENSITIVE)):
                        return None
                    item.queryEditableText()
                    text = item.queryText()
                    caret = text.caretOffset
                    if caret < 0:
                        return None
                    selections = tuple(tuple(text.getSelection(n)) for n in range(text.getNSelections()))
                    return FocusTarget(window.id, input_id, process_id, item, caret, selections)
                for index in range(min(item.childCount, 2000 - seen)):
                    child = item.getChildAtIndex(index)
                    if child:
                        queue.append(child)
        except Exception:
            # A closed app, inaccessible control or changed focus always falls
            # back to the clipboard; it never asks another field to accept text.
            return None
        return None

    def _modifiers_down(self) -> bool:
        from Xlib import XK
        keys = self.display.query_keymap()
        for name in ("Control_L", "Control_R", "Alt_L", "Alt_R", "Shift_L", "Shift_R", "Super_L", "Super_R", "Meta_L", "Meta_R"):
            code = self.display.keysym_to_keycode(XK.string_to_keysym(name))
            if code and keys[code >> 3] & (1 << (code & 7)):
                return True
        return False

    def deliver(self, text: str, mode: str, original: FocusTarget | None) -> str:
        QApplication.clipboard().setText(text)
        if mode != "insert":
            return "Copied to clipboard."
        if not self.supports_insertion:
            return "Copied. Automatic paste needs X11 and desktop accessibility support."
        if original is None or not same_target(original, self.target()):
            return "Copied. The original editable field or cursor is no longer focused."
        try:
            from Xlib import X, XK
            from Xlib.ext import xtest
            QApplication.sync()
            if not QApplication.clipboard().ownsClipboard() or QApplication.clipboard().text() != text:
                return "Clipboard changed. Use Copy last dictation to retry."
            if self._modifiers_down():
                return "Copied. Release shortcut modifiers, then paste."
            control = self.display.keysym_to_keycode(XK.string_to_keysym("Control_L"))
            key = self.display.keysym_to_keycode(XK.string_to_keysym("v"))
            if not control or not key or not same_target(original, self.target()):
                return "Copied. The destination changed before paste."
            control_down = False
            try:
                xtest.fake_input(self.display, X.KeyPress, control)
                control_down = True
                xtest.fake_input(self.display, X.KeyPress, key)
                xtest.fake_input(self.display, X.KeyRelease, key)
            finally:
                if control_down:
                    xtest.fake_input(self.display, X.KeyRelease, control)
                self.display.sync()
            return "Paste sent to the original field; text is also on the clipboard."
        except Exception:
            return "Copied. This application did not accept automatic paste."

    def close(self):
        if self.display:
            self.display.close()
            self.display = None
