from __future__ import annotations

import argparse
import signal
import sys

from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QAction, QColor, QIcon, QPainter, QPen, QPixmap
from PySide6.QtWidgets import QApplication, QMenu, QSystemTrayIcon

from . import __version__
from .controller import DictationController
from .desktop import GlobalShortcuts
from .indicator import DictationIndicator
from .ipc import CommandServer, send_command
from .settings import Settings, SettingsStore
from .window import SettingsWindow


def app_icon() -> QIcon:
    pixmap = QPixmap(64, 64)
    pixmap.fill(Qt.GlobalColor.transparent)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    painter.setBrush(QColor("#1f6850"))
    painter.setPen(Qt.PenStyle.NoPen)
    painter.drawRoundedRect(2, 2, 60, 60, 16, 16)
    painter.setPen(QPen(QColor("#eefbf4"), 4, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
    for x, top, bottom in ((18, 27, 37), (27, 19, 45), (36, 23, 41), (45, 28, 36)):
        painter.drawLine(x, top, x, bottom)
    painter.end()
    return QIcon(pixmap)


class DictationApplication:
    def __init__(self, app: QApplication, *, store: SettingsStore | None = None):
        self.app = app
        self.store = store or SettingsStore()
        problem = None
        try:
            settings = self.store.read()
        except Exception as error:
            settings = Settings()
            problem = f"Settings could not be loaded. The original file was left intact: {error}"
        self.controller = DictationController(settings, self.store)
        self.window = SettingsWindow(self.controller)
        self.indicator = DictationIndicator()
        self.shortcuts = GlobalShortcuts()
        self.server = CommandServer()
        self.server.command.connect(self.command)
        self.server.start()
        self.indicator.stop_requested.connect(self.controller.stop)
        self.indicator.cancel_requested.connect(self._cancel_indicator)
        self.indicator.position_changed.connect(self.controller.save_position)
        self.window.preview_requested.connect(self._preview)
        self.window.quit_requested.connect(self.quit)
        self.shortcuts.pressed.connect(self.controller.shortcut_pressed)
        self.shortcuts.released.connect(self.controller.shortcut_released)
        self.shortcuts.cancelled.connect(self.controller.cancel)
        self.shortcuts.failure.connect(self._shortcut_error)
        self.controller.changed.connect(self.update)
        self.controller.settings_changed.connect(self.apply_settings)
        app.screenAdded.connect(lambda *_: self.indicator.place())
        app.screenRemoved.connect(lambda *_: self.indicator.place())
        self.shortcut_key = None
        self.closing = False
        self.tray = QSystemTrayIcon(app_icon(), self.window)
        self.tray.setToolTip("Amanu local dictation")
        self.menu = QMenu()
        self.start_action = self.menu.addAction("Start dictation", lambda: self.controller.start())
        self.stop_action = self.menu.addAction("Finish dictation", self.controller.stop)
        self.cancel_action = self.menu.addAction("Cancel dictation", self.controller.cancel)
        self.menu.addSeparator()
        self.menu.addAction("Settings", self.window.show_settings)
        self.quit_action = self.menu.addAction("Quit", self.quit)
        self.tray.setContextMenu(self.menu)
        self.tray.activated.connect(lambda reason: self.window.show_settings() if reason == QSystemTrayIcon.ActivationReason.Trigger else None)
        if QSystemTrayIcon.isSystemTrayAvailable():
            self.tray.show()
        self.apply_settings(settings)
        self.update()
        if problem:
            self.window.feedback.setText(problem)
        self.window.show()
        self.shutdown_timer = QTimer(self.window)
        self.shutdown_timer.setInterval(100)
        self.shutdown_timer.timeout.connect(self._finish_quit)
        # A short Qt timer keeps Python's signal handlers responsive while the
        # application waits in the native desktop event loop.
        self.signal_timer = QTimer(self.window)
        self.signal_timer.setInterval(250)
        self.quit_requested = False
        self.signal_timer.timeout.connect(lambda: self.quit() if self.quit_requested else None)
        self.signal_timer.start()

    def apply_settings(self, settings):
        self.indicator.apply_settings(settings)
        key = (settings.enabled, settings.shortcut, settings.cancel_shortcut, settings.shortcut_mode)
        if key != self.shortcut_key:
            self.shortcut_key = key
            self.window.shortcut_status.setText(self.shortcuts.configure(settings))

    def update(self):
        if self.closing:
            return
        current = self.controller
        self.start_action.setEnabled(current.settings.enabled and not current.busy)
        self.stop_action.setEnabled(current.phase == "listening")
        self.cancel_action.setEnabled(current.busy)
        if current.phase == "idle":
            self.indicator.hide()
        else:
            if self.indicator.settings != current.settings:
                self.indicator.apply_settings(current.settings)
            self.indicator.show_status(current.phase, current.message, current.elapsed, current.level)

    def _shortcut_error(self, message):
        self.window.shortcut_status.setText(message)
        if self.controller.from_hold:
            self.controller.cancel()

    def _preview(self, settings):
        self.indicator.apply_settings(settings)
        self.indicator.show_status("preview", "Drag to position. Close when you are finished.", 12, .54)

    def _cancel_indicator(self):
        if self.controller.busy:
            self.controller.cancel()
        else:
            self.controller.dismiss()
            self.indicator.hide()

    def command(self, action):
        if self.closing:
            return
        callbacks = {"settings": self.window.show_settings, "toggle": self.controller.toggle,
                     "start": self.controller.start, "stop": self.controller.stop,
                     "cancel": self.controller.cancel, "press": self.controller.shortcut_pressed,
                     "release": self.controller.shortcut_released}
        callback = callbacks.get(action)
        if callback:
            callback()

    def quit(self):
        if self.closing:
            return
        self.closing = True
        self.shortcuts.close()
        self.window.setEnabled(False)
        self.menu.setEnabled(False)
        self.shutdown_future = self.controller.shutdown()
        if self.shutdown_future.done():
            self._finish_quit()
        else:
            self.indicator.show_status("closing", "Waiting for the current local model operation to return. No text will be delivered.")
            self.shutdown_timer.start()

    def _finish_quit(self):
        if not self.shutdown_future.done():
            return
        self.shutdown_timer.stop()
        self.server.close()
        self.tray.hide()
        self.indicator.hide()
        self.window.allow_close = True
        self.window.close()
        self.app.quit()


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Local, fileless Linux dictation. Start without flags to open Settings.")
    parser.add_argument("--version", action="version", version=f"amanu-dictation {__version__}")
    group = parser.add_mutually_exclusive_group()
    for command in ("settings", "toggle", "start", "stop", "cancel", "press", "release"):
        group.add_argument(f"--{command}", dest="command", action="store_const", const=command)
    args = parser.parse_args(argv)
    if sys.platform != "linux":
        parser.error("This companion is for Linux. Use the native Amanu app on macOS or Windows.")
    try:
        if send_command(args.command or "settings"):
            return 0
    except Exception as error:
        print(f"Cannot contact dictation: {error}", file=sys.stderr)
        return 1
    if args.command and args.command != "settings":
        print("Start amanu-dictation once, enable dictation, and leave it running before using shortcut commands.", file=sys.stderr)
        return 1
    app = QApplication(sys.argv[:1])
    app.setStyle("Fusion")
    app.setApplicationName("Amanu Dictation")
    app.setOrganizationName("Amanu")
    app.setWindowIcon(app_icon())
    app.setQuitOnLastWindowClosed(False)
    try:
        desktop = DictationApplication(app)
    except Exception as error:
        print(f"Cannot start dictation: {error}", file=sys.stderr)
        return 1
    def request_quit(*_):
        desktop.quit_requested = True

    signal.signal(signal.SIGINT, request_quit)
    signal.signal(signal.SIGTERM, request_quit)
    return app.exec()
