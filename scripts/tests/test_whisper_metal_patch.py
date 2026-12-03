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
            + "\n\nstatic enum ggml_metal_device_id ggml_metal_device_id_parse("
            + "const char * name) {\n    return 0;\n}\n"
        )

    def test_patches_only_target_function(self):
        patched = module.patch_source(self.source)
        self.assertIn(module.NEW, patched)
        self.assertNotIn("GGML_ASSERT([rsets->data count] == 0)", patched)
        self.assertTrue(patched.startswith("// earlier source\n"))
        self.assertTrue(patched.endswith("return 0;\n}\n"))

    def test_shutdown_order_prevents_race(self):
        text = module.patch_source(self.source)
        function = text.split("void ggml_metal_rsets_free", 1)[1].split(
            "static enum ggml_metal_device_id", 1
        )[0]
        stop = function.index("atomic_store_explicit(&rsets->d_stop")
        wait = function.index("dispatch_group_wait")
        end = function.index("[rset endResidency]")
        clear = function.index("[rset removeAllAllocations]")
        release_collection = function.index("[rsets->data release]")
        self.assertLess(stop, wait)
        self.assertLess(wait, end)
        self.assertLess(end, clear)
        self.assertLess(clear, release_collection)

    def test_does_not_release_buffers_which_device_does_not_own(self):
        function = module.NEW
        self.assertNotIn("[rset release]", function)
        self.assertIn("[rsets->data release]", function)
        self.assertIn("#if defined(GGML_METAL_HAS_RESIDENCY_SETS)", function)
        self.assertIn("@available(macOS 15.0", function)

    def test_idempotent(self):
        once = module.patch_source(self.source)
        self.assertEqual(module.patch_source(once), once)

    def test_conflicting_or_missing_implementation_fails_closed(self):
        with self.assertRaises(ValueError):
            module.patch_source(self.source.replace("GGML_ASSERT(", "GGML_VERIFY("))
        with self.assertRaises(ValueError):
            module.patch_source("no Metal function")
        with self.assertRaises(ValueError):
            module.patch_source(self.source + self.source)


if __name__ == "__main__":
    unittest.main()
