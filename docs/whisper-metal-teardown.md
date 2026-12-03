# Whisper Metal teardown backport

## Why this exists

Amanu 0.6.5 builds 499 and 506 crashed on normal Quit with
`SIGABRT → ggml_abort → ggml_metal_rsets_free → ggml_metal_device_free`.
The crash is in C++ static teardown, not microphone capture or insertion.

The official pinned `whisper.cpp` b5130 XCFramework corresponds to commit
`927cfce34f31707e17f2bff35c349632fb9e2c3a`. Its Metal device
still asserts that all residency sets have been removed. We also inspected the
official later b5907 XCFramework's source revision
`5eaee0cc9024eb9e9a99469199920c8b7f5cb9ec`, which retains the
same assertion. Do not upgrade blindly and claim this crash fixed.

This branch backports the defensive source implementation in
[upstream change 4d3ed9d](https://github.com/ggml-org/whisper.cpp/commit/4d3ed9d8c93b0afc268b0d65dd8681a8b17e3fb0).
That commit diverged from the release branch; its teardown correction is not
in b5130 or b5907.

## Source fix

`scripts/patch-whisper-metal.py` replaces **only** the exact
`ggml_metal_rsets_free()` from the pinned source. On teardown, it:

1. Stops the residency-set keep-alive worker.
2. Waits for that worker to finish.
3. Calls `endResidency` and `removeAllAllocations` for orphaned registered
   sets, with availability guards.
4. Does **not** release residency sets themselves, because their owner is
   the original Metal buffer.
5. Releases the device-owned collection and lock and returns normally.

Unknown upstream changes cause the backport to fail, rather than bypass the
assertion without the corrective cleanup.

## Packaging and tests

`scripts/build-patched-whisper-xcframework.sh` uses full Xcode on CI to
fetch the **exact upstream commit**, apply the reviewed change and compile a
universal `arm64 + x86_64` macOS binary. The rest of the XCFramework comes
from the original archive after checksum verification; no public C API or
module name is altered.

`python3 -m unittest discover -s scripts/tests -p 'test_whisper_metal_patch.py'`
runs fast source-level safety checks without macOS.

`scripts/test-whisper-metal-teardown.sh <review-xcframework-zip>`
compiles a standalone process against the **new** framework. It runs with
`GGML_METAL_NO_RESIDENCY` explicitly **unset**, verifying both:

- A normally freed Metal buffer and backend exit successfully.
- An intentionally leaked Metal buffer can remain registered during process
  exit without the old fatal assertion.

It returns a clearly identified skip when the hosted Mac does not offer Metal
GPU acceleration. **A skip is not a pass:** repeat on an Apple Silicon Mac with
Metal available. Do not fake this test by setting the old workaround.

The GitHub Actions workflow packages an immutable review prerelease asset after
both classes of tests. The final app must switch its binary target to that
asset's exact SHA-256, run Swift/AppKit regression tests, and check quit with
Whisper loaded before removing the old runtime workaround. Until that happens,
the existing workaround continues to protect users.

## Validation on an Apple Silicon Mac

After the patched framework has been linked into the app:

1. Dictate with Whisper Turbo and confirm transcription reaches the clipboard.
2. Quit using the menu and using macOS Quit.
3. Inspect `~/Library/Logs/DiagnosticReports/Amanu-*.ips` for new reports.
4. Repeat with model idle release set to 0 and after multiple transcriptions.
5. Run the native intentionally leaked-buffer test **without** the workaround.
6. Confirm the packaged app's binary is universal and properly signed.

Do not merge the dependency upgrade solely because the unit tests are green:
the crash is a native process-exit behavior.
