"""Render actual Qt widgets offscreen; no microphone or model is opened."""
import os
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from dataclasses import replace
from pathlib import Path
import sys
import tempfile

from PySide6.QtWidgets import QApplication

from amanu_dictation.controller import DictationController
from amanu_dictation.indicator import DictationIndicator
from amanu_dictation.settings import Settings, SettingsStore
from amanu_dictation.window import SettingsWindow
import amanu_dictation.window as window_module


def main():
    output = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("artifacts")
    output.mkdir(parents=True, exist_ok=True)
    app = QApplication.instance() or QApplication([])
    app.setStyle("Fusion")
    window_module.microphones = lambda: []
    with tempfile.TemporaryDirectory(prefix="amanu-ui-") as temporary:
        settings = replace(Settings(), enabled=True)
        controller = DictationController(settings, SettingsStore(Path(temporary) / "settings.json"))
        window = SettingsWindow(controller)
        window.shortcut_status.setText("Global shortcut ready: Ctrl+Alt+Space.")
        window.show()
        app.processEvents()
        for index, name in enumerate(("dictation", "model", "indicator-settings", "sounds")):
            window.tabs.setCurrentIndex(index)
            app.processEvents()
            assert window.grab().save(str(output / f"linux-{name}.png"))
        indicator = DictationIndicator()
        indicator.apply_settings(settings)
        indicator.show_status("listening", "Speak naturally. Finish to transcribe, or cancel to discard.", 12, .57)
        app.processEvents()
        assert indicator.grab().save(str(output / "linux-indicator.png"))
        indicator.hide()
        window.allow_close = True
        window.close()
        controller.shutdown()
    print(f"Rendered five Qt surfaces to {output.resolve()}")


if __name__ == "__main__":
    main()
