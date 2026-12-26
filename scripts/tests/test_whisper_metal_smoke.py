"""Exercise the real verification script with simulated native process output."""
import os
import pathlib
import subprocess
import tempfile
import unittest


class MetalSmokeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        self.script = pathlib.Path(__file__).resolve().parents[1] / "test-whisper-metal-teardown.sh"
        self.tool("uname", "echo arm64")
        self.tool("sw_vers", "echo 15.0")
        self.tool("codesign", "exit 0")
        self.tool("unzip", '''
fw="$4/macos-arm64_x86_64/whisper.framework/Versions/A"
mkdir -p "$fw"
echo binary > "$fw/whisper"
''')
        self.tool("xcrun", '''
while [[ "$1" != -o ]]; do shift; done
cp "$FAKE" "$2"
''')
        self.tool("native", '''
device="${DEVICE:-Apple Paravirtual device}"
echo "METAL_PROBE device=$device"
if [[ "$1" != "$OMIT" ]]; then
    echo "METAL_PROBE residency_set=${RESULT:-nil}"
fi
echo "ggml_metal_init: picking default device: $device"
if [[ "$1" != "$DISABLED" ]]; then echo 'use residency sets    = true'; fi
if [[ "$1" != "$MISSING" ]]; then echo 'creating a residency set collection'; fi
if [[ "$1" == --clean ]]; then
    echo 'clean Metal buffer shutdown'
else
    echo 'unreleased Metal buffer shutdown'
fi
if [[ "$1" == "$COUNT" ]]; then echo '1 residency set(s) still registered at teardown'; fi
if [[ "$1" == "$CRASH" ]]; then exit 77; fi
''')

    def tool(self, name, source):
        path = self.root / name
        path.write_text("#!/bin/bash\nset -e\n" + source + "\n")
        path.chmod(0o755)

    def check_run(self, ok, flag=True, **options):
        result = subprocess.run(
            ["bash", str(self.script)] + (["--allow-paravirtual-smoke"] if flag else []) + ["p2.zip"],
            env=dict(PATH=f"{self.root}:{os.environ['PATH']}", FAKE=str(self.root / "native"),
                     TMPDIR=str(self.root), **options),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode == 0, ok, result.stdout)
        return result.stdout

    def test_paravirtual_nil_requires_opt_in(self):
        self.assertIn("nil MTLResidencySet", self.check_run(False, flag=False))
        self.assertIn("PARAVIRTUAL SMOKE ONLY", self.check_run(True))

    def test_physical_and_capable_devices_require_positive_count(self):
        for flag in (False, True):
            for device in ("Apple M4", "Apple Paravirtual device"):
                self.check_run(False, flag, DEVICE=device, RESULT="created")
                self.assertIn("positive residency count", self.check_run(
                    True, flag, DEVICE=device, RESULT="created", COUNT="--leak"))
            self.check_run(False, flag, DEVICE="Apple M4", RESULT="nil")

    def test_both_modes_must_have_full_smoke_evidence(self):
        for mode in ("--clean", "--leak"):
            for fault in ("OMIT", "DISABLED", "MISSING", "CRASH"):
                with self.subTest(mode=mode, fault=fault):
                    self.check_run(False, **{fault: mode})
        self.check_run(False, COUNT="--clean")
