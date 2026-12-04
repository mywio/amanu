from __future__ import annotations

from dataclasses import asdict, fields

from PySide6.QtCore import Qt, Signal
from PySide6.QtWidgets import (QAbstractSpinBox, QApplication, QCheckBox, QComboBox, QDoubleSpinBox, QFormLayout,
                               QFrame, QHBoxLayout, QLabel, QLineEdit, QMainWindow, QPlainTextEdit,
                               QPushButton, QScrollArea, QSpinBox, QSystemTrayIcon, QTabWidget,
                               QVBoxLayout, QWidget)

from .audio import microphones
from .desktop import is_wayland
from .settings import COMPUTE_TYPES, CUES, MODELS, PLACEMENTS, Settings


class SettingsWindow(QMainWindow):
    preview_requested = Signal(object)
    quit_requested = Signal()

    def __init__(self, controller):
        super().__init__()
        self.controller = controller
        self.controls = {}
        self.dirty = False
        self.loading = False
        self.allow_close = False
        self.setWindowTitle("Amanu · Local dictation")
        self.resize(800, 800)
        self.setMinimumSize(640, 640)
        main = QWidget()
        self.setCentralWidget(main)
        layout = QVBoxLayout(main)
        layout.setContentsMargins(28, 24, 28, 22)
        layout.setSpacing(13)
        title = QLabel("Local dictation")
        title.setObjectName("pageTitle")
        layout.addWidget(title)
        subtitle = QLabel("Speak, finish, then paste. Audio stays in memory and transcription runs on this computer.")
        subtitle.setWordWrap(True)
        subtitle.setObjectName("subtitle")
        layout.addWidget(subtitle)
        card = QFrame()
        card.setObjectName("statusCard")
        status_layout = QVBoxLayout(card)
        status_layout.setContentsMargins(18, 14, 18, 14)
        self.status_title = QLabel("Ready to set up")
        self.status_title.setObjectName("statusTitle")
        self.status_message = QLabel()
        self.status_message.setWordWrap(True)
        status_layout.addWidget(self.status_title)
        status_layout.addWidget(self.status_message)
        actions = QHBoxLayout()
        self.start_button = QPushButton("Start dictation")
        self.start_button.setObjectName("primaryButton")
        self.stop_button = QPushButton("Finish")
        self.cancel_button = QPushButton("Cancel")
        actions.addWidget(self.start_button)
        actions.addWidget(self.stop_button)
        actions.addWidget(self.cancel_button)
        actions.addStretch()
        status_layout.addLayout(actions)
        self.start_button.clicked.connect(lambda: controller.start())
        self.stop_button.clicked.connect(controller.stop)
        self.cancel_button.clicked.connect(controller.cancel)
        layout.addWidget(card)

        tabs = QTabWidget()
        layout.addWidget(tabs, 1)
        self.tabs = tabs
        general = self._tab("Dictation")
        self._check(general, "enabled", "Enable dictation")
        self._combo(general, "output_mode", "After transcription", (("Copy to clipboard", "clipboard"), ("Paste into the original field", "insert")))
        self._note(general, "Automatic paste checks the original editable field and cursor on X11. Passwords, terminals, changed focus, and unsupported controls use the clipboard. It never presses Enter.")
        self._combo(general, "shortcut_mode", "Shortcut behavior", (("Press to start / press to finish", "toggle"), ("Hold to talk / release to finish", "hold")))
        self._line(general, "shortcut", "Dictation shortcut", "Ctrl+Alt+Space")
        self._line(general, "cancel_shortcut", "Cancel shortcut", "Ctrl+Alt+Escape")
        self.shortcut_status = QLabel()
        self.shortcut_status.setWordWrap(True)
        self.shortcut_status.setObjectName("helper")
        general.addRow(self.shortcut_status)
        if is_wayland():
            self._note(general, "Wayland: configure these commands in your desktop's shortcut settings.\nToggle: amanu-dictation --toggle\nCancel: amanu-dictation --cancel\nHold: bind key press to --press and key release to --release.\nShortcut fields here are used on X11; Wayland bindings belong to the compositor. Text is copied for you to paste.")
        self._number(general, "max_duration_seconds", "Maximum utterance (seconds)", 1, 3600)
        self._number(general, "max_buffer_mb", "Audio buffer limit (MB)", 1, 512)
        self._note(general, "Capture stops at the first limit. A 300-second utterance at 16 kHz uses 19.2 MB for mono Float32 samples. Model memory and temporary processing arrays are additional.")
        self._number(general, "model_idle_seconds", "Release idle model after (seconds)", 0, 3600)
        self._number(general, "result_display_seconds", "Show result status for (seconds)", .5, 30, decimals=1)

        model = self._tab("Model and microphone")
        self._combo(model, "model", "Local Whisper model", tuple((name.title(), name) for name in MODELS))
        self._note(model, "Smaller models need less memory and usually finish sooner. Turbo is the default. The first use downloads model files; subsequent transcription runs locally from the cache.")
        self._line(model, "language", "Speech language", "auto, en, de, fr …")
        self._combo(model, "device", "Compute device", (("CPU", "cpu"), ("NVIDIA CUDA", "cuda"), ("Automatic", "auto")))
        self._combo(model, "compute_type", "Compute precision", tuple((name, name) for name in COMPUTE_TYPES))
        self._number(model, "device_index", "CUDA device index", 0, 31, integer=True)
        self._number(model, "cpu_threads", "CPU threads", 1, 64, integer=True)
        self._number(model, "beam_size", "Beam size", 1, 10, integer=True)
        self._note(model, "Auto precision uses int8 on CPU and float16 on CUDA. Unsupported combinations report an error. CUDA requires the CTranslate2-compatible NVIDIA runtime.")
        self._line(model, "cache_directory", "Model cache folder", "Default: ~/.cache/amanu-dictation/models")
        prepare = QPushButton("Download / prepare selected model")
        prepare.clicked.connect(self._prepare)
        model.addRow(prepare)
        self.prepare_button = prepare
        self._combo(model, "microphone", "Microphone", (("System default input", ""),))
        refresh = QPushButton("Refresh microphones")
        refresh.clicked.connect(self.refresh_microphones)
        model.addRow(refresh)
        self.microphone_status = QLabel()
        self.microphone_status.setWordWrap(True)
        self.microphone_status.setObjectName("helper")
        model.addRow(self.microphone_status)
        self._note(model, "An explicitly selected microphone must be connected. The system default is resolved at each start. Dictation uses microphone audio only.")

        indicator = self._tab("Indicator")
        self._combo(indicator, "indicator_placement", "Position", tuple((name.replace("-", " ").title(), name) for name in PLACEMENTS))
        displays = [("Display under pointer", "")] + [(screen.name(), screen.name()) for screen in QApplication.screens()]
        self._combo(indicator, "indicator_display", "Display", displays)
        self._number(indicator, "indicator_x", "Custom horizontal position", 0, 1, decimals=2)
        self._number(indicator, "indicator_y", "Custom vertical position", 0, 1, decimals=2)
        self._number(indicator, "indicator_margin", "Edge margin (pixels)", 0, 200)
        self._number(indicator, "indicator_scale", "Scale", .75, 2, decimals=2)
        self._number(indicator, "indicator_opacity", "Opacity", .25, 1, decimals=2)
        self._check(indicator, "show_timer", "Show elapsed time")
        self._check(indicator, "show_meter", "Show microphone level")
        preview = QPushButton("Preview indicator")
        preview.clicked.connect(self._preview)
        indicator.addRow(preview)
        if is_wayland():
            self._note(indicator, "Wayland controls window placement and whether a window stays above others. Presets, display selection and saved coordinates cannot force a position here. Drag the indicator using the compositor's native move gesture; opacity may also depend on the compositor.")
            for name in ("indicator_placement", "indicator_display", "indicator_x", "indicator_y", "indicator_margin"):
                self.controls[name].setEnabled(False)
        else:
            self._note(indicator, "Drag the indicator to save a custom position. Presets and custom coordinates stay inside the display's usable area.")

        sound = self._tab("Sounds and result")
        self._check(sound, "audio_cues", "Play start and finish cues")
        self._number(sound, "cue_volume", "Cue volume", 0, 1, decimals=2)
        self._combo(sound, "start_cue", "Start sound", tuple((name.title(), name) for name in CUES))
        self._combo(sound, "stop_cue", "Finish sound", tuple((name.title(), name) for name in CUES))
        self._note(sound, "The start cue finishes before microphone capture begins. Cue sounds are generated in memory.")
        self.result = QPlainTextEdit()
        self.result.setPlaceholderText("The latest transcription appears here. It is not saved as a history.")
        self.result.setReadOnly(True)
        self.result.setMinimumHeight(130)
        sound.addRow("Latest result", self.result)
        self.copy_button = QPushButton("Copy latest result")
        self.copy_button.clicked.connect(controller.copy_last)
        sound.addRow(self.copy_button)

        self.feedback = QLabel("Changes take effect when you save.")
        self.feedback.setObjectName("helper")
        self.feedback.setWordWrap(True)
        layout.addWidget(self.feedback)
        bottom = QHBoxLayout()
        self.path_label = QLabel(f"Settings: {controller.store.path}")
        self.path_label.setObjectName("helper")
        self.path_label.setWordWrap(True)
        bottom.addWidget(self.path_label, 1)
        self.save_button = QPushButton("Save settings")
        self.save_button.setObjectName("primaryButton")
        self.save_button.clicked.connect(self.save)
        bottom.addWidget(self.save_button)
        layout.addLayout(bottom)
        self.setStyleSheet("""
            QMainWindow, QScrollArea, QScrollArea > QWidget > QWidget { background: #f6f8f7; }
            QWidget { color: #183630; font-size: 13px; }
            QLabel#pageTitle { font-size: 27px; font-weight: 600; }
            QLabel#subtitle, QLabel#helper { color: #5d706a; }
            QFrame#statusCard { background: #e5f1eb; border: 1px solid #c8dfd2; border-radius: 13px; }
            QLabel#statusTitle { font-weight: 600; font-size: 15px; background: transparent; }
            QFrame#statusCard QLabel { background: transparent; }
            QLineEdit, QComboBox, QSpinBox, QDoubleSpinBox, QPlainTextEdit { background: #ffffff; border: 1px solid #c8d3cd; border-radius: 6px; padding: 6px; selection-background-color: #badfcf; }
            QPushButton { background: #edf2ef; border: 1px solid #c8d3cd; border-radius: 7px; padding: 8px 13px; }
            QPushButton:hover { background: #dfece5; }
            QPushButton#primaryButton { background: #1f6850; color: #ffffff; border-color: #1f6850; font-weight: 600; }
            QPushButton#primaryButton:hover { background: #17553f; }
            QPushButton:disabled { color: #8d9a93; background: #e9eeeb; border-color: #d8dfda; }
            QTabWidget::pane { border: 1px solid #d3ddd6; border-radius: 8px; }
            QTabBar::tab { background: #e9efeb; padding: 10px 15px; margin-right: 3px; border-top-left-radius: 6px; border-top-right-radius: 6px; }
            QTabBar::tab:selected { background: #ffffff; color: #1f6850; }
            QCheckBox { spacing: 8px; }
        """)
        self.load_settings(controller.settings)
        self.refresh_microphones()
        controller.changed.connect(self.update_state)
        controller.settings_changed.connect(self.load_settings)
        self.update_state()

    def _tab(self, title):
        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.Shape.NoFrame)
        panel = QWidget()
        form = QFormLayout(panel)
        form.setContentsMargins(18, 20, 18, 20)
        form.setHorizontalSpacing(20)
        form.setVerticalSpacing(14)
        form.setFieldGrowthPolicy(QFormLayout.FieldGrowthPolicy.AllNonFixedFieldsGrow)
        form.setLabelAlignment(Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter)
        scroll.setWidget(panel)
        self.tabs.addTab(scroll, title)
        return form

    def _changed(self, *_):
        if not self.loading:
            self.dirty = True
            self.feedback.setText("Unsaved changes. Saving during dictation cancels the current utterance.")

    def _check(self, form, name, label):
        widget = QCheckBox(label)
        widget.toggled.connect(self._changed)
        self.controls[name] = widget
        form.addRow(widget)

    def _line(self, form, name, label, placeholder):
        widget = QLineEdit()
        widget.setPlaceholderText(placeholder)
        widget.textEdited.connect(self._changed)
        self.controls[name] = widget
        form.addRow(label, widget)

    def _combo(self, form, name, label, options):
        widget = QComboBox()
        for text, data in options:
            widget.addItem(text, data)
        widget.currentIndexChanged.connect(self._changed)
        self.controls[name] = widget
        form.addRow(label, widget)

    def _number(self, form, name, label, low, high, *, integer=False, decimals=0):
        widget = QSpinBox() if integer else QDoubleSpinBox()
        widget.setButtonSymbols(QAbstractSpinBox.ButtonSymbols.NoButtons)
        widget.setRange(low, high)
        if not integer:
            widget.setDecimals(decimals)
            widget.setSingleStep(.05 if decimals == 2 else .5 if decimals == 1 else 1)
        widget.valueChanged.connect(self._changed)
        self.controls[name] = widget
        row = QWidget()
        layout = QHBoxLayout(row)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(4)
        layout.addWidget(widget, 1)
        for symbol, action, direction in (("−", widget.stepDown, "Decrease"), ("+", widget.stepUp, "Increase")):
            button = QPushButton(symbol)
            button.setFixedSize(32, 32)
            button.setAutoRepeat(True)
            button.setAccessibleName(f"{direction} {label}")
            button.setToolTip(f"{direction} {label.lower()}")
            button.setStyleSheet("QPushButton { padding: 0; font-size: 17px; }")
            button.clicked.connect(action)
            layout.addWidget(button)
        form.addRow(label, row)

    def _note(self, form, text):
        label = QLabel(text)
        label.setWordWrap(True)
        label.setObjectName("helper")
        form.addRow(label)

    def load_settings(self, settings):
        self.loading = True
        values = asdict(settings)
        for name, value in values.items():
            if self.dirty and name not in ("indicator_display", "indicator_placement", "indicator_x", "indicator_y"):
                continue
            widget = self.controls[name]
            if isinstance(widget, QCheckBox):
                widget.setChecked(value)
            elif isinstance(widget, QComboBox):
                index = widget.findData(value)
                if index < 0:
                    widget.addItem(f"Unavailable: {value}", value)
                    index = widget.count() - 1
                widget.setCurrentIndex(index)
            elif isinstance(widget, QLineEdit):
                widget.setText(value)
            else:
                widget.setValue(value)
        self.loading = False

    def collect(self):
        values = {}
        for field in fields(Settings):
            widget = self.controls[field.name]
            if isinstance(widget, QCheckBox):
                value = widget.isChecked()
            elif isinstance(widget, QComboBox):
                value = widget.currentData()
            elif isinstance(widget, QLineEdit):
                value = widget.text()
            else:
                value = widget.value()
            values[field.name] = value
        return Settings(**values).validated()

    def save(self):
        try:
            settings = self.collect()
            self.dirty = False
            self.controller.save_settings(settings)
            self.feedback.setText("Settings saved.")
            return True
        except Exception as error:
            self.dirty = True
            self.feedback.setText(f"Settings were not saved: {error}")
            return False

    def _prepare(self):
        if self.save():
            self.controller.warmup()

    def _preview(self):
        if self.controller.busy:
            self.feedback.setText("Finish or cancel dictation before previewing the indicator.")
            return
        try:
            self.preview_requested.emit(self.collect())
        except ValueError as error:
            self.feedback.setText(str(error))

    def refresh_microphones(self):
        widget = self.controls["microphone"]
        selected = widget.currentData() or self.controller.settings.microphone
        self.loading = True
        widget.clear()
        widget.addItem("System default input", "")
        try:
            devices = microphones()
            for item in devices:
                widget.addItem(item.label, item.identity)
            self.microphone_status.setText(f"{len(devices)} input device(s) available." if devices else "No microphones found. Check the audio server and device permissions.")
        except Exception as error:
            self.microphone_status.setText(f"Cannot list microphones: {error}")
        index = widget.findData(selected)
        if selected and index < 0:
            widget.addItem(f"Disconnected: {selected}", selected)
            index = widget.count() - 1
        widget.setCurrentIndex(max(0, index))
        self.loading = False

    def update_state(self):
        controller = self.controller
        labels = {"idle": "Ready" if controller.settings.enabled else "Dictation is off",
                  "preparing": "Preparing local model", "listening": "Listening",
                  "processing": "Transcribing locally", "done": "Complete", "failed": "Needs attention"}
        self.status_title.setText(labels.get(controller.phase, controller.phase))
        self.status_message.setText(controller.message)
        self.start_button.setEnabled(not controller.busy and controller.settings.enabled)
        self.stop_button.setEnabled(controller.phase == "listening")
        self.cancel_button.setEnabled(controller.busy)
        self.prepare_button.setEnabled(not controller.busy)
        self.copy_button.setEnabled(bool(controller.last_text))
        if self.result.toPlainText() != controller.last_text:
            self.result.setPlainText(controller.last_text)

    def show_settings(self):
        self.show()
        self.raise_()
        self.activateWindow()

    def closeEvent(self, event):
        if not self.allow_close and QSystemTrayIcon.isSystemTrayAvailable():
            event.ignore()
            self.hide()
        else:
            if self.allow_close:
                event.accept()
            else:
                event.ignore()
                self.quit_requested.emit()
