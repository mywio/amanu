#!/usr/bin/env python3
"""Fail closed when the pinned Whisper Metal teardown backport is weakened."""
import importlib.util
import pathlib
import unittest

PATCHER = pathlib.Path(__file__).resolve().parents[1] / "patch-whisper-metal.py"
spec = importlib.util.spec_from_file_location("metal_patch", PATCHER)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class MetalTeardownPatchTests(unittest.TestCase):
    def setUp(self):
        self.source = (
            "// earlier source\n"
            + module.OLD
            + "\n\nstatic const struct { int placeholder; };\n"
        )

    def test_patches_only_target_function(self):
        patched = module.patch_source(self.source)
        self.assertIn(module.NEW, patched)
        self.assertNotIn("GGML_ASSERT([rsets->data count] == 0)", patched)
        self.assertTrue(patched.startswith("// earlier source\n"))
        self.assertTrue(patched.endswith("static const struct { int placeholder; };\n"))

    def test_shutdown_order_prevents_race(self):
        text = module.patch_source(self.source)
        function = text.split("void ggml_metal_rsets_free", 1)[1].split(
            "static const struct {", 1
        )[0]
        stop = function.index("atomic_store_explicit(&rsets->d_stop")
        wait = function.index("dispatch_group_wait")
        end = function.index("[rset endResidency]")
        clear = function.index("[rset removeAllAllocations]")
        release_collection = function.index("[rsets->data release]")
        self.assertLess(stop, wait)
        lock = function.index("[rsets->lock lock]")
        commit = function.index("[rset commit]")
        unlock = function.index("[rsets->lock unlock]")
        self.assertLess(wait, lock)
        self.assertLess(lock, end)
        self.assertLess(clear, commit)
        self.assertLess(commit, unlock)
        self.assertLess(unlock, release_collection)
        self.assertLess(end, clear)
        self.assertLess(clear, release_collection)

    def test_does_not_release_buffers_which_device_does_not_own(self):
        function = module.NEW
        self.assertNotIn("[rset release]", function)
        self.assertIn("[rsets->data release]", function)
        self.assertIn("#if defined(GGML_METAL_HAS_RESIDENCY_SETS)", function)
        self.assertIn("@available(macOS 15.0", function)

    def test_native_candidate_evidence_precedes_upload(self):
        root = pathlib.Path(__file__).resolve().parents[2]
        workflow = (root / ".github/workflows/patched-whisper-metal.yml").read_text()
        native = workflow.index("bash \"$GITHUB_WORKSPACE/scripts/test-whisper-metal-teardown.sh")
        upload = workflow.index("uses: actions/upload-artifact")
        self.assertLess(workflow.index("set -euo pipefail"), native)
        self.assertLess(workflow.index("swift package compute-checksum"), native)
        self.assertIn("shasum -a 256 -c SHA256SUMS", workflow[native:upload])
        self.assertIn("tee teardown.log", workflow[native:upload])
        self.assertIn("source-revision.txt", workflow[native:upload])
        self.assertNotIn("continue-on-error", workflow)
        self.assertNotIn("if: always()", workflow)
        harness = (root / "scripts/tests/whisper_metal_teardown.c").read_text()
        self.assertIn("__arm64__", harness)
        self.assertIn("__builtin_available(macOS 15.0", harness)

    def test_idempotent(self):
        once = module.patch_source(self.source)
        self.assertEqual(module.patch_source(once), once)

    def test_app_pins_corrected_binary_and_uses_normal_metal_path(self):
        repo = pathlib.Path(__file__).resolve().parents[2]
        manifest = (repo / "Package.swift").read_text()
        source = (repo / "Sources/amanu/Transcription/WhisperEngine.swift").read_text()
        app = (repo / "Sources/amanu/Amanu.swift").read_text()
        self.assertIn(
            "https://github.com/mywio/amanu/releases/download/"
            "whisper-b5130-metal-teardown-p1/"
            "whisper-b5130-metal-teardown-p1-xcframework.zip",
            manifest,
        )
        self.assertIn(
            "ce0a6695b429326af947d77e09744b7dae4d3f5c2e4d4152eb4c84041b5d6bd8",
            manifest,
        )
        # Otherwise an app could still silently avoid the affected Metal
        # code path while pretending the rebuilt native dependency is safe.
        self.assertIn("await dictation.waitForShutdown()", app)
        self.assertIn("params.use_gpu = true", source)
        self.assertNotIn("WhisperMetalCompatibility.configureBeforeInitialization", source + app)
        self.assertNotIn('setenv("GGML_METAL_NO_RESIDENCY"', source + app)

    def test_conflicting_or_missing_implementation_fails_closed(self):
        with self.assertRaises(ValueError):
            module.patch_source(self.source.replace("GGML_ASSERT(", "GGML_VERIFY("))
        with self.assertRaises(ValueError):
            module.patch_source("no Metal function")
        with self.assertRaises(ValueError):
            module.patch_source(self.source + self.source)


if __name__ == "__main__":
    unittest.main()
