# Local dictation

Local dictation turns a short microphone recording into text for your clipboard
or the field you are using. It is a preview feature on `feat/local-dictation`:
these instructions apply to builds and CI review artifacts from that branch.
The public download links in the main README refer to the released meeting app.

## Where it runs

| Platform | Interface and requirements |
| --- | --- |
| macOS | Dictation in the native Amanu app; macOS 14.2 or later. Parakeet models require Apple Silicon. |
| Windows | Dictation in the native Amanu app; Windows 11 24H2 or later, x64. |
| Linux | A separate desktop dictation companion, using Python 3.10 or later and a working audio input. See the [Linux installation guide](../linux/README.md). |

The Linux companion provides dictation; it does not provide Amanu's meeting
recorder or meeting library. Keep the relevant app running to use its shortcuts.

## First use

1. On macOS or Windows, open **Settings → Dictation**. On Linux, open the
   companion's Settings window. Enable dictation; it starts disabled.
2. Choose a local model, language and microphone. The initial model is Whisper
   turbo, the language is `auto`, and the microphone follows the default choice.
   Use a language code such as `en` if you want an explicit language. Save your
   changes on Windows and Linux; macOS saves valid edits as you make them.
3. Use the model preparation/download control before first use. Missing model
   files need an internet connection. On macOS, **Prepare model in background**
   also warms the selected model after launch or when enabled/changed; the
   microphone can begin listening while that model is still loading. Transcription
   then finishes preparing as needed after you stop speaking. On Windows and
   Linux, follow each app's preparation controls. Allow microphone access when
   the operating system requires it.
4. Focus your destination, press the dictation shortcut, and **wait for
   Listening before speaking**. Press the shortcut again to finish. The
   indicator changes to processing while recognition runs on your computer.
5. In the default clipboard mode, paste the result into your destination.
   Start with a short sentence to check the microphone, language and output.

## Shortcuts and cancellation

| Platform | Start / finish | Cancel |
| --- | --- | --- |
| macOS | Control+Option+Space (`⌃⌥Space`) | Control+Option+Escape |
| Windows | Ctrl+Alt+Space | Ctrl+Alt+Escape |
| Linux X11 | Ctrl+Alt+Space | Ctrl+Alt+Escape |

Both combinations are customizable. If a combination conflicts with another
application, choose a different one. The default behavior is **toggle**: press
once to start, then again to finish. With **hold to talk**, keep the shortcut
held while speaking and release it to finish. Releasing during preparation
cancels before listening starts. The on-screen controls also finish or cancel
an utterance.

Cancel discards the current utterance and prevents its unfinished result from
being delivered. On Linux, an ongoing model download or native recognition
operation may need to finish before another request or shutdown can complete.
Quitting shows a closing indicator while that work returns.

## Clipboard or automatic insertion

**Copy to clipboard** gives you control over where the text goes. Automatic
insertion is optional and checks that the original editable field and its
cursor or selection are still the intended destination. Changed focus,
protected fields and unsupported editors use clipboard fallback.

On macOS, automatic insertion also needs **Accessibility** permission; use
**Allow Accessibility** in Dictation settings. Clipboard mode does not need
that permission. A **Paste sent** result means the paste input was sent, not
that the destination application confirmed receiving it. Check the field;
the text is also copied for manual paste.

On macOS and Windows, **Copy last dictation** recovers the latest recognized
text while the app remains running, including after the clipboard is changed
during a call or an automatic clipboard write fails. Starting or cancelling a
new utterance keeps the previous result until a new transcription replaces it.
This recovery copy stays in memory; it does not create a transcript-history file.

## Make it yours

| Settings | What you can change |
| --- | --- |
| Speech | Local model, language and microphone. Available models differ by platform. |
| Shortcuts and output | Start/finish and cancel combinations, toggle or hold behavior, clipboard or guarded insertion. |
| Capture limits | **300 seconds** maximum and **64 MB** retained audio by default. The first limit reached stops capture and transcribes what was captured; earlier speech is never overwritten. |
| Model memory | On macOS, toggle **Prepare model in background** (on by default when dictation is enabled). Model release defaults to **120 seconds** of idle time. Set that to zero to unload after each transcription. |
| Indicator | Nine preset positions, display selection or a saved custom position; opacity, size, edge margin, timer and microphone meter. Defaults are top center, 95% opacity, normal size, timer/meter enabled and a 3-second result display. |
| Sounds | Enable/disable cues, choose start and stop sounds, and set volume; cues start enabled at 30%. |

Preview the indicator in Settings and drag it out of your way to save a custom
position. Desktop restrictions on Linux are described below.

macOS offers Whisper turbo, Parakeet v2/v3 and GigaAM; Windows offers Whisper
turbo, Parakeet v3 and GigaAM. Linux offers Whisper tiny, base, small, medium and
turbo. Windows exposes CPU thread count. Linux additionally exposes compute
device, precision, device index, beam size and model cache location. These
controls and model choices are not identical across platforms.

## Meetings, memory and disk space

On macOS and Windows, meeting recording takes priority: dictation cannot start
while Amanu is recording a meeting. If a meeting starts while you are speaking,
dictation releases the microphone and finishes transcribing the speech already
captured. The result goes to the clipboard so an incoming call cannot redirect
it into another field. A transcription already in progress also finishes to the
clipboard. No stop sound is played during this handoff, and dictation does not
resume automatically after the call. If the microphone has not yet started,
there are no samples to retain and the pending start is cancelled. On macOS,
model preparation may still be underway while a microphone utterance is being
captured; the retained speech is decoded once the model is ready. Explicitly
choosing Cancel still discards the current utterance.

Meeting audio recording waits only for microphone release. On Windows, optional
live meeting transcription may wait for the retained dictation to finish using
the shared speech-processing slot; the meeting audio continues recording.

Dictation creates no audio recording files or transcript history. Captured audio
lives in memory and is discarded after completion or cancellation. At 16 kHz,
five minutes of mono audio uses about **19.2 MB**; Linux devices requiring a
higher capture rate can reach the byte limit sooner. Models, resampling and
recognition use additional memory beyond the capture buffer cap.

Downloaded model files remain in the model cache on disk for reuse. Releasing an
idle model frees its working memory, not its cached download. Prepare the model
before you need offline dictation.

## Linux desktop differences

On **X11**, the app registers shortcuts and supports saved indicator positions.
Automatic paste additionally requires desktop accessibility support and a
verifiable editable field.

On **Wayland**, bind the companion's `--toggle` and `--cancel` commands in your
desktop's shortcut settings. Hold mode requires separate press/release bindings.
Output uses the clipboard; the compositor controls placement, stacking and
opacity, and saved placement controls are disabled. Native indicator dragging
works where the compositor allows it. If background clipboard access is
restricted, focus Settings and use **Copy latest result**. The
[Linux guide](../linux/README.md#x11-and-wayland) includes commands and setup details.
