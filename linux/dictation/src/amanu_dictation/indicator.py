from __future__ import annotations

from PySide6.QtCore import QPoint, QRect, QSize, Qt, Signal
from PySide6.QtGui import QCursor, QFont
from PySide6.QtWidgets import QFrame, QHBoxLayout, QLabel, QProgressBar, QPushButton, QVBoxLayout, QWidget

from .desktop import is_wayland
from .settings import Settings


def indicator_geometry(area: QRect, desired: QSize, placement: str, margin: float,
                       x: float = 0.5, y: float = 0.1) -> QRect:
    """Use available screen coordinates, including monitors left of the primary."""
    width = max(1, min(desired.width(), area.width()))
    height = max(1, min(desired.height(), area.height()))
    horizontal = min(max(0, round(margin)), max(0, (area.width() - width) // 2))
    vertical = min(max(0, round(margin)), max(0, (area.height() - height) // 2))
    left, top = area.x() + horizontal, area.y() + vertical
    span_x = max(0, area.width() - width - 2 * horizontal)
    span_y = max(0, area.height() - height - 2 * vertical)
    positions = {
        "top-left": (0, 0), "top-center": (.5, 0), "top-right": (1, 0),
        "middle-left": (0, .5), "center": (.5, .5), "middle-right": (1, .5),
        "bottom-left": (0, 1), "bottom-center": (.5, 1), "bottom-right": (1, 1),
    }
    fractions = positions.get(placement, (min(1, max(0, x)), min(1, max(0, y))))
    return QRect(left + round(span_x * fractions[0]), top + round(span_y * fractions[1]), width, height)


def custom_fractions(area: QRect, frame: QRect, margin: float) -> tuple[float, float]:
    low = indicator_geometry(area, frame.size(), "top-left", margin)
    high = indicator_geometry(area, frame.size(), "bottom-right", margin)
    return (min(1, max(0, (frame.x() - low.x()) / max(1, high.x() - low.x()))),
            min(1, max(0, (frame.y() - low.y()) / max(1, high.y() - low.y()))))


class DictationIndicator(QWidget):
    stop_requested = Signal()
    cancel_requested = Signal()
    position_changed = Signal(str, float, float)

    def __init__(self):
        super().__init__(None, Qt.WindowType.Tool | Qt.WindowType.FramelessWindowHint
                         | Qt.WindowType.WindowStaysOnTopHint | Qt.WindowType.WindowDoesNotAcceptFocus)
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setWindowTitle("Amanu dictation indicator")
        self.settings = Settings()
        self.drag_offset = None
        self.screen_name = ""
        self.phase = "idle"
        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        self.card = QFrame()
        self.card.setObjectName("indicatorCard")
        outer.addWidget(self.card)
        layout = QVBoxLayout(self.card)
        layout.setContentsMargins(18, 13, 18, 12)
        layout.setSpacing(6)
        row = QHBoxLayout()
        row.setSpacing(8)
        self.dot = QLabel("●")
        self.dot.setObjectName("indicatorDot")
        self.title = QLabel("Ready to dictate")
        self.title.setObjectName("indicatorTitle")
        self.timer = QLabel("0:00")
        self.timer.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        row.addWidget(self.dot)
        row.addWidget(self.title, 1)
        row.addWidget(self.timer)
        layout.addLayout(row)
        self.message = QLabel("Your audio stays in memory.")
        self.message.setWordWrap(True)
        self.message.setObjectName("indicatorMessage")
        layout.addWidget(self.message)
        footer = QHBoxLayout()
        self.meter = QProgressBar()
        self.meter.setRange(0, 1000)
        self.meter.setTextVisible(False)
        self.meter.setFixedHeight(6)
        footer.addWidget(self.meter, 1)
        self.stop_button = QPushButton("Finish")
        self.cancel_button = QPushButton("Cancel")
        for button in (self.stop_button, self.cancel_button):
            button.setFocusPolicy(Qt.FocusPolicy.NoFocus)
            button.setCursor(Qt.CursorShape.PointingHandCursor)
            footer.addWidget(button)
        self.stop_button.clicked.connect(self.stop_requested)
        self.cancel_button.clicked.connect(self.cancel_requested)
        layout.addLayout(footer)
        # Child labels should behave as part of the draggable surface.
        for widget in (self.card, self.dot, self.title, self.timer, self.message, self.meter):
            widget.installEventFilter(self)

    def apply_settings(self, settings: Settings):
        self.settings = settings
        scale = settings.indicator_scale
        self.setFixedSize(round(380 * scale), round(128 * scale))
        self.setWindowOpacity(settings.indicator_opacity)
        font = QFont()
        font.setPointSizeF(10 * scale)
        self.setFont(font)
        self.setStyleSheet(f"""
            QFrame#indicatorCard {{ background: #132c2b; border: 1px solid #31524f; border-radius: {round(17*scale)}px; }}
            QLabel {{ color: #f3faf8; background: transparent; border: none; }}
            QLabel#indicatorTitle {{ font-weight: 600; }}
            QLabel#indicatorDot {{ color: #68ddbd; }}
            QLabel#indicatorMessage {{ color: #c4d5d1; font-size: {round(11*scale)}px; }}
            QPushButton {{ background: #25433f; color: #effaf6; border: none; border-radius: 7px; padding: 4px 9px; }}
            QPushButton:hover {{ background: #365f58; }}
            QProgressBar {{ background: #2b4945; border: none; border-radius: 3px; }}
            QProgressBar::chunk {{ background: #68ddbd; border-radius: 3px; }}
        """)
        self.timer.setVisible(settings.show_timer)
        self.meter.setVisible(settings.show_meter)
        if self.isVisible() and not is_wayland():
            self.place()

    def _screen(self):
        from PySide6.QtWidgets import QApplication
        screens = QApplication.screens()
        name = self.settings.indicator_display or self.screen_name
        return next((screen for screen in screens if screen.name() == name), None) or QApplication.screenAt(QCursor.pos()) or QApplication.primaryScreen()

    def place(self):
        if is_wayland():
            return
        screen = self._screen()
        if screen is None:
            return
        self.screen_name = screen.name()
        desired = QSize(round(380 * self.settings.indicator_scale), round(128 * self.settings.indicator_scale))
        geometry = indicator_geometry(screen.availableGeometry(), desired, self.settings.indicator_placement,
                                      self.settings.indicator_margin, self.settings.indicator_x, self.settings.indicator_y)
        self.setFixedSize(geometry.size())
        self.move(geometry.topLeft())

    def show_status(self, phase: str, message: str, elapsed: float = 0, level: float = 0):
        self.phase = phase
        names = {"preparing": "Preparing local model", "listening": "Listening", "processing": "Transcribing",
                 "done": "Dictation complete", "failed": "Dictation needs attention", "preview": "Indicator preview",
                 "closing": "Closing dictation"}
        self.title.setText(names.get(phase, "Ready to dictate"))
        self.message.setText(message)
        self.timer.setText(f"{int(elapsed)//60}:{int(elapsed)%60:02d}")
        self.meter.setValue(round(min(1, max(0, level)) * 1000))
        self.stop_button.setVisible(phase == "listening")
        self.cancel_button.setText("Close" if phase in ("done", "failed", "preview") else "Cancel")
        self.cancel_button.setVisible(phase != "closing")
        self.dot.setStyleSheet("color: #f3bf89" if phase == "failed" else "color: #68ddbd")
        if not self.isVisible():
            self.screen_name = self.settings.indicator_display
            self.place()
            self.show()

    def eventFilter(self, watched, event):
        from PySide6.QtCore import QEvent
        if event.type() == QEvent.Type.MouseButtonPress and event.button() == Qt.MouseButton.LeftButton:
            self._begin_drag(event)
            return True
        if event.type() == QEvent.Type.MouseMove and self.drag_offset is not None:
            self._drag(event)
            return True
        if event.type() == QEvent.Type.MouseButtonRelease and self.drag_offset is not None:
            self._end_drag()
            return True
        return super().eventFilter(watched, event)

    def mousePressEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton:
            self._begin_drag(event)

    def mouseMoveEvent(self, event):
        self._drag(event)

    def mouseReleaseEvent(self, event):
        self._end_drag()

    def _begin_drag(self, event):
        if is_wayland():
            if self.windowHandle():
                self.windowHandle().startSystemMove()
            return
        self.drag_origin = self.pos()
        self.drag_offset = event.globalPosition().toPoint() - self.pos()

    def _drag(self, event):
        if self.drag_offset is not None and not is_wayland():
            self.move(event.globalPosition().toPoint() - self.drag_offset)

    def _end_drag(self):
        if self.drag_offset is None:
            return
        self.drag_offset = None
        from PySide6.QtWidgets import QApplication
        if (self.pos() - self.drag_origin).manhattanLength() < QApplication.startDragDistance():
            return
        screen = QApplication.screenAt(self.frameGeometry().center()) or self._screen()
        if screen:
            x, y = custom_fractions(screen.availableGeometry(), self.frameGeometry(), self.settings.indicator_margin)
            self.position_changed.emit(screen.name(), x, y)
