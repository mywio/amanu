from __future__ import annotations

from dataclasses import asdict, dataclass, fields
import json
import math
import os
from pathlib import Path
import re
import tempfile


MODELS = ("tiny", "base", "small", "medium", "turbo")
PLACEMENTS = (
    "top-left", "top-center", "top-right",
    "middle-left", "center", "middle-right",
    "bottom-left", "bottom-center", "bottom-right", "custom",
)
CUES = ("soft", "bright", "low", "none")
COMPUTE_TYPES = ("auto", "int8", "int8_float32", "float32", "float16", "int8_float16")


def config_path() -> Path:
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "amanu-dictation" / "settings.json"


def model_cache() -> Path:
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "amanu-dictation" / "models"


def normalize_shortcut(value: str) -> str:
    if not isinstance(value, str):
        raise ValueError("A shortcut must be text, such as Ctrl+Alt+Space.")
    pieces = [part.strip() for part in value.split("+")]
    if len(pieces) < 2 or not all(pieces):
        raise ValueError("Choose a key with Ctrl, Alt or Super.")
    names = {"ctrl": "Ctrl", "control": "Ctrl", "alt": "Alt", "super": "Super", "shift": "Shift"}
    modifiers = [names.get(part.lower()) for part in pieces[:-1]]
    if None in modifiers or len(set(modifiers)) != len(modifiers):
        raise ValueError("Use each modifier once: Ctrl, Alt, Shift or Super.")
    if not {"Ctrl", "Alt", "Super"}.intersection(modifiers):
        raise ValueError("A global shortcut needs Ctrl, Alt or Super.")
    key = pieces[-1]
    aliases = {"space": "Space", "escape": "Escape", "esc": "Escape", "return": "Return",
               "enter": "Return", "tab": "Tab", "backspace": "BackSpace", "delete": "Delete",
               "home": "Home", "end": "End", "pageup": "Page_Up", "pagedown": "Page_Down",
               "left": "Left", "right": "Right", "up": "Up", "down": "Down"}
    key = aliases.get(key.lower(), key.upper() if len(key) == 1 or re.fullmatch(r"f\d{1,2}", key, re.I) else key)
    if not (re.fullmatch(r"[A-Z0-9]", key) or re.fullmatch(r"F(?:[1-9]|1[0-9]|2[0-4])", key)
            or key in aliases.values()):
        raise ValueError("Choose a letter, number, function key, Space, Escape or navigation key.")
    return "+".join([name for name in ("Ctrl", "Alt", "Shift", "Super") if name in modifiers] + [key])


@dataclass(frozen=True)
class Settings:
    enabled: bool = False
    model: str = "turbo"
    language: str = "auto"
    device: str = "cpu"
    compute_type: str = "auto"
    device_index: int = 0
    cpu_threads: int = 4
    beam_size: int = 5
    cache_directory: str = ""
    microphone: str = ""
    output_mode: str = "clipboard"
    shortcut: str = "Ctrl+Alt+Space"
    cancel_shortcut: str = "Ctrl+Alt+Escape"
    shortcut_mode: str = "toggle"
    max_duration_seconds: float = 300.0
    max_buffer_mb: float = 64.0
    model_idle_seconds: float = 120.0
    result_display_seconds: float = 3.0
    indicator_placement: str = "top-center"
    indicator_display: str = ""
    indicator_x: float = 0.5
    indicator_y: float = 0.1
    indicator_margin: float = 24.0
    indicator_opacity: float = 0.95
    indicator_scale: float = 1.0
    show_timer: bool = True
    show_meter: bool = True
    audio_cues: bool = True
    cue_volume: float = 0.3
    start_cue: str = "soft"
    stop_cue: str = "low"

    def validated(self) -> Settings:
        for name in ("enabled", "show_timer", "show_meter", "audio_cues"):
            if type(getattr(self, name)) is not bool:
                raise ValueError(f"{name} must be true or false.")
        choices = {
            "model": MODELS, "device": ("cpu", "cuda", "auto"), "compute_type": COMPUTE_TYPES,
            "output_mode": ("clipboard", "insert"), "shortcut_mode": ("toggle", "hold"),
            "indicator_placement": PLACEMENTS, "start_cue": CUES, "stop_cue": CUES,
        }
        for name, allowed in choices.items():
            if getattr(self, name) not in allowed:
                raise ValueError(f"Unsupported {name}: {getattr(self, name)!r}.")
        ranges = {
            "max_duration_seconds": (1, 3600), "max_buffer_mb": (1, 512),
            "model_idle_seconds": (0, 3600), "result_display_seconds": (0.5, 30),
            "indicator_x": (0, 1), "indicator_y": (0, 1), "indicator_margin": (0, 200),
            "indicator_opacity": (0.25, 1), "indicator_scale": (0.75, 2), "cue_volume": (0, 1),
            "cpu_threads": (1, 64), "beam_size": (1, 10), "device_index": (0, 31),
        }
        for name, (low, high) in ranges.items():
            value = getattr(self, name)
            if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not low <= value <= high:
                raise ValueError(f"{name} must be between {low} and {high}.")
        for name in ("cpu_threads", "beam_size", "device_index"):
            if type(getattr(self, name)) is not int:
                raise ValueError(f"{name} must be a whole number.")
        for name in ("language", "microphone", "indicator_display", "cache_directory"):
            if not isinstance(getattr(self, name), str) or len(getattr(self, name)) > 4096:
                raise ValueError(f"{name} must be text.")
        language = self.language.strip().lower() or "auto"
        if language != "auto" and not re.fullmatch(r"[a-z]{2,3}", language):
            raise ValueError("Use auto or a language code such as en, de or fr.")
        start, cancel = normalize_shortcut(self.shortcut), normalize_shortcut(self.cancel_shortcut)
        if start == cancel:
            raise ValueError("Dictation and cancel shortcuts must be different.")
        values = asdict(self)
        values.update(language=language, shortcut=start, cancel_shortcut=cancel)
        return Settings(**values)

    @property
    def cache_path(self) -> Path:
        return Path(self.cache_directory).expanduser() if self.cache_directory else model_cache()

    @property
    def model_key(self) -> tuple:
        return (self.model, self.device, self.compute_type, self.device_index, self.cpu_threads, str(self.cache_path))

    def sample_limit(self, sample_rate: float) -> int:
        self.validated()
        if not math.isfinite(sample_rate) or not 8000 <= sample_rate <= 384000:
            raise ValueError("The microphone sample rate is unsupported.")
        return int(min(self.max_duration_seconds * sample_rate, self.max_buffer_mb * 1_000_000 / 4))


class SettingsStore:
    def __init__(self, path: Path | None = None):
        self.path = path or config_path()

    def read(self) -> Settings:
        if not self.path.exists():
            return Settings()
        with self.path.open(encoding="utf-8") as source:
            value = json.load(source)
        if not isinstance(value, dict):
            raise ValueError("Dictation settings must be a JSON object.")
        known = {field.name for field in fields(Settings)}
        return Settings(**{name: value for name, value in value.items() if name in known}).validated()

    def save(self, settings: Settings) -> Settings:
        settings = settings.validated()
        previous = {}
        if self.path.exists():
            self.read()  # An invalid file stays intact for repair.
            previous = json.loads(self.path.read_text(encoding="utf-8"))
        previous.update(asdict(settings))
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        descriptor, temporary = tempfile.mkstemp(prefix=".settings-", suffix=".json", dir=self.path.parent)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as output:
                json.dump(previous, output, indent=2, sort_keys=True, allow_nan=False)
                output.write("\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(temporary, self.path)
            directory = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        return settings
