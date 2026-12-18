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
3. Takes the collection lock used by additions and removals. While the
   collection retains each set, it calls `endResidency`, `removeAllAllocations`
   and `commit` on supported systems.
4. Removes the collection's references. Each buffer owns its own reference.
5. Unlocks and releases the collection and lock. The host must drain outstanding
   work before the device destructor runs. Amanu waits for dictation model
   release through AppKit's deferred termination callback.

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

The native check requires macOS 15 or later on Apple Silicon with a
Metal device. It fails if residency is unavailable, the clean case leaves a
set registered in the log, or a rebuilt candidate fails to report a nonzero
set count in the leaked case. The pinned p1 app binary omits the debug count.
For that bundle the check verifies residency collection creation, enabled
residency, successful buffer allocation and normal exit in both modes.
It cannot confirm the number of sets drained by p1.
The helper also accepts a path to a bundled `whisper.framework`. It copies
the framework to a temporary directory before signing the test copy.

The source workflow builds a **p2 candidate** with the locked cleanup above.
It removes the stale upstream macOS debug symbols and sets the minimum
macOS version to 14.2. The workflow has read-only repository permissions.
The signed-app workflow tests the framework extracted from the app.

The current app dependency is the immutable
[p1 review release](https://github.com/mywio/amanu/releases/tag/whisper-b5130-metal-teardown-p1)
with SHA-256 `ce0a6695b429326af947d77e09744b7dae4d3f5c2e4d4152eb4c84041b5d6bd8`.
After validating and publishing p2, update the URL and checksum in
`Package.swift` and its pin regression test together. Re-run the signed-app
workflow against that revision.

## Validation on an Apple Silicon Mac

With the patched framework linked into the app:

1. Dictate with Whisper Turbo and confirm transcription reaches the clipboard.
2. Quit using the menu and using macOS Quit.
3. Inspect `~/Library/Logs/DiagnosticReports/Amanu-*.ips` for new reports.
4. Repeat with model idle release set to 0 and after multiple transcriptions.
5. Run the native intentionally leaked-buffer test **without** the workaround.
6. Confirm the packaged app's binary is universal and properly signed.

Do not merge the dependency upgrade solely because the unit tests are green:
the crash is a native process-exit behavior.

### Reviewing a p2 candidate

The candidate workflow checks SHA-256 and the SwiftPM checksum, runs the
native clean and leaked-buffer processes, then rechecks the archive before
upload. Keep the archive together with its checksums, source-revision.txt
and teardown.log. For pull requests the revision identifies the tested merge
commit. A runner without usable Metal fails the job before upload.

The bundled p1 check only establishes process exit. A p2 candidate also
needs a positive residency count in the leak case. Publishing the validated
archive and updating the dependency pin remain separate release steps.
