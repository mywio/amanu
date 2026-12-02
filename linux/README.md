# Amanu dictation for Linux

This companion provides microphone dictation on Linux: start with a shortcut or
button, speak, finish, and receive the transcription on the clipboard or in the
original editable field. It uses local Whisper models through faster-whisper.
The macOS and Windows applications have their own native dictation interfaces.

Microphone samples stay in a bounded memory buffer. No audio recording or
transcript history is written by this companion. Model files are downloaded and
cached separately. The most recent text remains in the running app and the
desktop clipboard; your desktop clipboard manager may keep its own history.

## Install

Use Python 3.10 or newer on Linux. A desktop session and a working microphone
through PortAudio/ALSA, PulseAudio, or PipeWire's compatibility layer are required.
The CPU path needs no GPU. The distribution and Python packages supply the native
runtime dependencies; this is an installable Python application, not an AppImage.

On Ubuntu/Debian, from the repository root:

```sh
sudo apt-get install python3-venv libportaudio2 libegl1 libopengl0 libxcb-cursor0 libxkbcommon-x11-0 python3-pyatspi
python3 -m venv --system-site-packages .venv-dictation
.venv-dictation/bin/python -m pip install ./linux/dictation
.venv-dictation/bin/amanu-dictation
```

`python3-pyatspi` is optional for clipboard mode. It supplies the accessibility
interfaces used to verify a field before automatic paste on X11. The
`--system-site-packages` option makes the distribution's GI/AT-SPI bindings visible
inside the environment. Use the distribution's Python for that environment;
bindings installed for a different Python version may not import. Other Linux
distributions provide equivalent PortAudio, Qt runtime and AT-SPI packages.

An artifact built by `Linux dictation` CI contains a wheel. You can install that
instead of the source directory:

```sh
.venv-dictation/bin/python -m pip install amanu_dictation-0.1.0-py3-none-any.whl
```

Run `amanu-dictation --version` or `python -m amanu_dictation --version` from the
environment to check installation. Keep the app running for its global shortcut
or compositor commands. Closing Settings hides the window if the desktop provides
a system tray; otherwise it exits after ongoing local model work finishes.

## First dictation

1. Enable dictation in Settings. Choose a model, language and microphone, then
   save. `auto` detects the language for each utterance. Explicit microphone
   selection fails visibly if that device disconnects; it does not silently
   switch to another microphone.
2. Use **Download / prepare selected model** before the first dictation. This
   downloads model weights when absent and loads them locally, with the microphone
   off. Starting dictation can perform the same preparation. Wait for **Listening**
   before speaking.
3. In clipboard mode, finish the utterance and paste into your destination. On
   X11, automatic paste can be selected when the target app exposes a supported
   editable field through desktop accessibility.

The default shortcut is **Ctrl+Alt+Space**; **Ctrl+Alt+Escape** cancels. In toggle
mode, press to start and press again to finish. In hold mode, keep the shortcut
held while speaking and release to finish. Releasing during model preparation
cancels before the microphone opens. Buttons work in either mode. Shortcuts,
cue sounds, cue volume, output mode and all capture/model/indicator settings can
be changed in the interface.

Models are `tiny`, `base`, `small`, `medium`, and `turbo`, with `turbo` selected
initially. On a busy or modest CPU, start with `base` or `small` and compare the
results for your speech. CPU uses `int8` when compute precision is `auto`;
CUDA uses `float16`. Unsupported device/precision combinations produce an error.
NVIDIA acceleration requires the CUDA/cuDNN runtime compatible with the installed
[CTranslate2 version](https://opennmt.net/CTranslate2/installation.html).
CPU thread count, device index, precision and beam size are editable. No latency
or model-memory guarantee is implied by choosing a model.

## X11 and Wayland

| Capability | X11 | Wayland |
| --- | --- | --- |
| Local microphone capture and transcription | Supported | Supported through the available audio server |
| Clipboard output | Supported | Supported; the compositor may require the dictation window to be focused before copying |
| Global shortcut registration | App registers the configured shortcut and reports conflicts | Bind commands in the compositor or desktop settings |
| Automatic paste | Same accessible field/caret must remain focused; otherwise clipboard | Clipboard fallback |
| Nine position presets and saved custom position | Supported within the usable display area | Compositor controls placement; these controls are disabled |
| Drag indicator | App saves a custom position | Uses the compositor's native move operation where allowed |
| Above other windows / opacity | Window-manager dependent | Compositor dependent |

The app detects Wayland even when `DISPLAY` is also present for XWayland. It does
not try to bypass Wayland's restrictions with synthetic input or unrestricted
keyboard listeners. There is no GlobalShortcuts portal integration in this
version. Use your desktop's keyboard shortcut UI to bind the absolute path to
the installed executable:

```sh
/absolute/path/to/.venv-dictation/bin/amanu-dictation --toggle
/absolute/path/to/.venv-dictation/bin/amanu-dictation --cancel
```

Hold mode requires a compositor that supports separate press/release bindings:
bind `--press` when the key goes down and `--release` when it goes up. Configure
the matching hold behavior in the app. If your desktop only supports press
bindings, use toggle mode. `--start`, `--stop`, and `--settings` are also available.
Commands require an already running app in the same user/desktop session.

These commands send only an allowlisted action over a private filesystem socket.
The socket is owner-only, checks peer user IDs, is scoped to the desktop session,
and accepts no audio or transcription text. No network listener is opened.

### Paste safeguards

Automatic paste is deliberately conditional. At start, the app remembers the
active X11 window, the focused accessible editable object, its caret and selection.
At delivery it checks those again, rejects terminals/password controls and
remaining keyboard modifiers, then sends Ctrl+V. It never sends Enter. If the app
cannot verify the original field or that field changed, the text stays on the
clipboard. Apps with incomplete AT-SPI accessibility may always take this path.

The app cannot verify that a third-party program actually consumed the paste.
The result says **Paste sent** and retains a copy on the clipboard. Browser
process boundaries, embedded editors and terminal panels are reasons to prefer
clipboard mode when you want direct control of the destination.

Wayland clipboard access also depends on compositor policy. If clipboard output
does not appear after background dictation, open Settings → **Sounds and result**
and press **Copy latest result** while the window is focused. The latest text
remains available there for the current app session.

## Memory, disk and cancellation

Defaults are a maximum utterance of **300 seconds**, a **64 MB** audio buffer cap,
model release after **120 seconds** idle and status display for **3 seconds**.
Capture stops at the earlier duration or byte limit. At 16 kHz, mono Float32
samples use `16,000 × 4 × 300 = 19,200,000` bytes for five minutes. If the microphone
requires its native higher sample rate, the same byte cap may limit the duration
more tightly; resampling to 16 kHz happens after capture on the worker.

The cap bounds the retained capture buffer, not the entire process. Recognition
models, resampling and inference use additional memory. Audio buffers are released
after completion/cancellation and are not deliberately persisted; ordinary OS
swap or crash handling is outside the app's control.

Model preparation, transcription and release use one worker. Cancellation closes
the microphone and invalidates the request immediately so a late result cannot
reach the clipboard or a field. A native decode operation or an in-progress model
download may still need to return before its worker and model can be released.
Starting again waits behind that operation. Quitting displays a closing indicator
while waiting for that work; it does not leave an invisible active recorder.

Settings live in `$XDG_CONFIG_HOME/amanu-dictation/settings.json`, or
`~/.config/amanu-dictation/settings.json`. Model weights live in
`$XDG_CACHE_HOME/amanu-dictation/models`, or `~/.cache/amanu-dictation/models`, unless
you select another cache folder. Settings writes are atomic with owner-only
permissions. Invalid existing settings are left intact for repair. This config
is independent of Amanu's meeting recording and cloud transcription policies.

## Development and verification

```sh
python -m pip install -e 'linux/dictation[test,build]'
QT_QPA_PLATFORM=offscreen python -m pytest linux/dictation/tests -q
QT_QPA_PLATFORM=offscreen python linux/dictation/tests/render_ui.py linux/dictation/artifacts
python -m build linux/dictation --outdir linux/dictation/dist
```

The suite exercises buffer bounds and stereo downmixing, device-error cleanup,
settings persistence and invalid inputs, cancellation/late-result guards, hold
behavior, local recognizer arrays, screen geometry, socket permissions and actual
Qt settings construction. UI screenshots render the real Qt widgets offscreen.
CI builds an installable wheel and source distribution and uploads the renders.

Headless tests do not prove microphone routing, compositor shortcuts, real
accessibility/paste behavior, GPU compatibility or recognition accuracy on a
user's hardware. Test an ordinary editable field, a changed-focus fallback, a
terminal fallback, cancellation, microphone disconnect and the compositor's
shortcut/placement behavior in the desktop session before relying on it.

Implementation references:

- [faster-whisper, local inference and NumPy input](https://github.com/SYSTRAN/faster-whisper)
- [sounddevice input stream API](https://python-sounddevice.readthedocs.io/en/latest/api/streams.html)
- [Qt local server access permissions](https://doc.qt.io/qt-6/qlocalserver.html)
- [Qt native window move operation](https://doc.qt.io/qt-6/qwindow.html#startSystemMove)
- [GNOME AT-SPI Python bindings](https://github.com/GNOME/pyatspi2)
