"""Contract for the unsigned Decaid Lab macOS release step.

The lab release builds an unsigned DMG, mounts it, copies ``Decaid Lab.app``
into a runner temp directory and launches the copy with
``--check-native-dependencies --print-storage-paths``. The checks below run
the step's own ``run:`` block against a stubbed ``hdiutil`` and a fake
application bundle, so the step cannot drift away from what a release runs.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_release_macos_smoke import (  # noqa: E402
    FAKE_BINARY,
    RELEASE_WORKFLOW,
    SMOKE_ARGUMENTS,
    TAG,
    render,
    step_run_script,
)

LAB_STEP = "Verify DMG contents and launch"
APP_NAME = "Decaid Lab"
BUILT_FRAMEWORK = "flutter-libserialport.framework/flutter-libserialport"

HDIUTIL_STUB = '''#!/usr/bin/env bash
set -euo pipefail
printf 'hdiutil %s\\n' "$*" >> "$FAKE_CALLS"
if [ "${1:-}" = "attach" ]; then
  mount=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -mountpoint) mount="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  mkdir -p "$mount"
  cp -R "$FAKE_DMG_STAGE/Decaid Lab.app" "$mount/"
  ln -s /Applications "$mount/Applications"
fi
'''

PASS_THEN_FAIL_BINARY = """#!/usr/bin/env python3
import sys

print("Native dependency check passed: 0 serial port(s) enumerated")
sys.exit(3)
"""


def build_lab_app(directory, framework=BUILT_FRAMEWORK):
    app = Path(directory) / "{}.app".format(APP_NAME)
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    executable = macos / APP_NAME
    executable.write_text(FAKE_BINARY)
    executable.chmod(0o755)
    frameworks = app / "Contents" / "Frameworks"
    frameworks.mkdir(parents=True)
    if framework:
        library = frameworks / framework
        library.parent.mkdir(parents=True)
        library.write_text("fake bundled library")
    return app


class LabReleaseMacosStepTest(unittest.TestCase):
    def setUp(self):
        self.step = render(step_run_script(RELEASE_WORKFLOW.read_text(), LAB_STEP))

    def run_step(
        self, directory, mode="pass", framework=BUILT_FRAMEWORK, binary=None
    ):
        case = Path(directory)
        stage = case / "stage"
        app = build_lab_app(stage, framework=framework)
        if binary is not None:
            (app / "Contents" / "MacOS" / APP_NAME).write_text(binary)
        bin_dir = case / "bin"
        bin_dir.mkdir()
        hdiutil = bin_dir / "hdiutil"
        hdiutil.write_text(HDIUTIL_STUB)
        hdiutil.chmod(0o755)
        (case / "decaid-lab-macos-{}.dmg".format(TAG)).write_text("fake disk image")
        runner_temp = case / "runner-temp"
        runner_temp.mkdir()
        calls = case / "calls.txt"
        calls.touch()
        record = case / "app-record.json"
        env = dict(os.environ)
        env.pop("LIBSERIALPORT_PATH", None)
        env.update(
            {
                "PATH": "{}{}{}".format(bin_dir, os.pathsep, env.get("PATH", "")),
                "RUNNER_TEMP": str(runner_temp),
                "FAKE_CALLS": str(calls),
                "FAKE_DMG_STAGE": str(stage),
                "FAKE_APP_MODE": mode,
                "FAKE_APP_RECORD": str(record),
            }
        )
        result = subprocess.run(
            ["bash", "-e", "-c", self.step],
            capture_output=True,
            text=True,
            cwd=case,
            env=env,
        )
        return result, record, runner_temp, calls

    def test_passes_and_launches_the_copy_with_the_smoke_flags(self):
        with tempfile.TemporaryDirectory() as directory:
            result, record, runner_temp, calls = self.run_step(directory)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Native dependency check passed:", result.stdout)
            self.assertIn("support: /tmp/decaid/support", result.stdout)
            payload = json.loads(record.read_text())
            self.assertEqual(payload["argv"], SMOKE_ARGUMENTS)
            self.assertEqual(
                payload["executable"],
                str(
                    runner_temp
                    / "Applications"
                    / "{}.app".format(APP_NAME)
                    / "Contents"
                    / "MacOS"
                    / APP_NAME
                ),
            )
            self.assertIn("hdiutil detach", calls.read_text())

    def test_fails_without_launching_when_the_bundled_framework_is_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            result, record, _, calls = self.run_step(directory, framework=None)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertFalse(
                record.exists(),
                "a bundle without the bundled serial framework must not launch",
            )
            self.assertIn("missing bundled serial framework", result.stderr)
            self.assertIn("hdiutil detach", calls.read_text())

    def test_fails_when_the_success_line_is_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            result, record, _, _ = self.run_step(directory, mode="no-marker")
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertTrue(record.exists())
            self.assertIn("Decaid started", result.stdout)

    def test_fails_when_the_binary_reports_a_native_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            result, _, _, _ = self.run_step(directory, mode="fail")
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("Native dependency check failed", result.stdout)

    def test_fails_when_the_binary_exits_non_zero_after_the_success_line(self):
        with tempfile.TemporaryDirectory() as directory:
            result, _, _, _ = self.run_step(
                directory,
                binary=PASS_THEN_FAIL_BINARY,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("Native dependency check passed:", result.stdout)


if __name__ == "__main__":
    unittest.main()
