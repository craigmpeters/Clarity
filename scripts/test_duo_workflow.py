"""Safety checks for simulator targeting and failure handling; no simulator needed."""

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("duo", Path(__file__).with_name("run-duo-ui-tests.py"))
duo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(duo)


class DuoWorkflowTests(unittest.TestCase):
    def test_stalled_command_times_out(self):
        with self.assertRaisesRegex(RuntimeError, "Timed out"):
            duo.run(sys.executable, "-c", "import time; time.sleep(60)", timeout=0.05)

    def test_pose_validation_rejects_wrong_device_screen_rotation_and_angle(self):
        state = dict(udid="chosen", orientation="portrait", hingeAngle=180, activeScreen="inner")
        duo.verify_state(state, "chosen", 180, "portrait")
        for key, value in (("udid", "other"), ("orientation", "landscape"),
                           ("hingeAngle", None), ("hingeAngle", 170), ("activeScreen", "cover")):
            with self.subTest(key=key, value=value), self.assertRaises(RuntimeError):
                duo.verify_state(dict(state, **{key: value}), "chosen", 180, "portrait")
        duo.verify_state(dict(state, hingeAngle=128), "chosen", 135, "portrait")

    def exercise(self, *, reused=False, fail_test=False, passed=1):
        calls = []
        state = dict(udid="chosen", orientation="portrait", hingeAngle=180, activeScreen="inner")

        def fake_run(*command, **kwargs):
            calls.append(command)
            output = ""
            if command == ("duoctl", "--version"):
                output = "duoctl 0.2.1"
            elif command[:4] == ("xcrun", "simctl", "list", "devices"):
                output = json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-1": [
                    dict(udid="chosen", deviceTypeIdentifier=duo.DEVICE_TYPE,
                         isAvailable=True, state="Booted")]}})
            elif command[:3] == ("xcrun", "simctl", "create"):
                output = "chosen"
            elif command == ("duoctl", "-d", "chosen", "state"):
                output = json.dumps(state)
            elif command[:4] == ("xcrun", "xcresulttool", "get", "test-results"):
                output = json.dumps(dict(passedTests=passed, failedTests=0))
            elif command[:2] == ("xcodebuild", "test-without-building") and fail_test:
                raise subprocess.CalledProcessError(65, command)
            return subprocess.CompletedProcess(command, 0, stdout=output)

        with tempfile.TemporaryDirectory() as tmp:
            argv = ["run-duo-ui-tests.py", "--output", str(Path(tmp) / "results"),
                    "--only-testing", "ClarityUITests/TaskListUITests/testSeededTasksAppear"]
            if reused:
                argv += ["--udid", "chosen"]
            with patch.object(duo.sys, "argv", argv), patch.object(duo, "run", fake_run), \
                 patch.object(duo.platform, "system", return_value="Darwin"), \
                 patch.object(duo.platform, "machine", return_value="arm64"):
                if fail_test:
                    with self.assertRaises(subprocess.CalledProcessError):
                        duo.main()
                elif not passed:
                    with self.assertRaises(RuntimeError):
                        duo.main()
                else:
                    duo.main()
        test = next(c for c in calls if c[:2] == ("xcodebuild", "test-without-building"))
        self.assertIn("platform=iOS Simulator,id=chosen", test)
        self.assertEqual(test[test.index("-parallel-testing-enabled") + 1], "NO")
        self.assertIn("-only-testing:ClarityUITests/TaskListUITests/testSeededTasksAppear", test)
        self.assertEqual(("xcrun", "simctl", "delete", "chosen") in calls, not reused)

    def test_failed_test_propagates_and_owned_simulator_is_deleted(self):
        self.exercise(fail_test=True)

    def test_reused_simulator_is_not_deleted(self):
        self.exercise(reused=True)

    def test_empty_selection_is_failure(self):
        self.exercise(passed=0)


if __name__ == "__main__":
    unittest.main()
