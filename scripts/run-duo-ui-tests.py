#!/usr/bin/env python3
"""Run Clarity UI tests on one explicitly posed iPhone Duo simulator."""

import argparse
import json
import math
import os
import platform
import re
import signal
import subprocess
import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"


def run(*command, capture=False, check=True, timeout=None):
    print("+ " + " ".join(map(str, command)), flush=True)
    limit = timeout if timeout is not None else 120 if command[0] == "duoctl" else 1800 if command[0] == "xcodebuild" else 300
    # A private simulator helper can stall. Terminate its whole process group,
    # not just the CLI parent, so diagnostics and cleanup can still complete.
    with subprocess.Popen(command, cwd=ROOT, text=True, start_new_session=True,
                          stdout=subprocess.PIPE if capture else None) as process:
        try:
            stdout, _ = process.communicate(timeout=limit)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate()
            raise RuntimeError(f"Timed out after {limit}s: {' '.join(command)}")
        if check and process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command, output=stdout)
        return subprocess.CompletedProcess(command, process.returncode, stdout=stdout)


def read_json(*command):
    return json.loads(run(*command, capture=True).stdout)


def verify_state(state, udid, angle, orientation):
    if state.get("udid") != udid or state.get("orientation") != orientation:
        raise RuntimeError(f"Wrong device or orientation: {state}")
    actual = state.get("hingeAngle")
    # Upstream documents several degrees of drift for intermediate angles on 27.2.
    tolerance = 0.5 if angle in (0, 180) else 8
    if actual is None or not math.isfinite(actual) or abs(actual - angle) > tolerance:
        raise RuntimeError(f"Hinge did not reach {angle}° (±{tolerance}°): {state}")
    expected_screen = "cover" if angle <= 30 else "inner" if angle >= 120 else None
    if expected_screen and state.get("activeScreen") != expected_screen:
        raise RuntimeError(f"Expected {expected_screen} screen: {state}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="com.apple.CoreSimulator.SimRuntime.iOS-27-1",
                        help="exact installed runtime identifier (default: iOS 27.1)")
    parser.add_argument("--udid", help="reuse this Duo; otherwise create and delete a dedicated simulator")
    parser.add_argument("--posture", choices=("open", "close", "half"), default="open")
    parser.add_argument("--angle", type=float, help="custom hinge angle, overrides --posture")
    parser.add_argument("--orientation", default="portrait",
                        choices=("portrait", "landscape", "portrait-upside-down", "landscape-flipped"))
    parser.add_argument("--only-testing", action="append", default=[], metavar="TARGET/CLASS/METHOD",
                        help="repeatable XCTest filter; defaults to all ClarityUITests")
    parser.add_argument("--output", type=Path, default=ROOT / "build/duo-ui" / uuid.uuid4().hex,
                        help="new directory for state, screenshots and Tests.xcresult")
    parser.add_argument("--derived-data", type=Path,
                        help="reuse an Xcode build directory (default: DerivedData inside output)")
    args = parser.parse_args()
    angle = args.angle if args.angle is not None else {"open": 180, "close": 0, "half": 90}[args.posture]
    if not math.isfinite(angle) or not 0 <= angle <= 180:
        parser.error("--angle must be between 0 and 180")
    filters = args.only_testing or ["ClarityUITests"]
    if any(not re.fullmatch(r"ClarityUITests(?:/[A-Za-z_][A-Za-z0-9_]*(?:/[A-Za-z_][A-Za-z0-9_]*(?:\(\))?)?)?", f) for f in filters):
        parser.error("--only-testing must identify ClarityUITests, a UI test class, or a method")
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("duoctl's simulator helper requires an Apple Silicon Mac")
    version = run("duoctl", "--version", capture=True).stdout.strip()
    match = re.fullmatch(r"duoctl (\d+)\.(\d+)\.(\d+)", version)
    if not match or tuple(map(int, match.groups())) < (0, 2, 1):
        raise RuntimeError("Install duoctl >= 0.2.1: brew install skarol/tap/duoctl")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    (output / "toolchain.txt").write_text(version + "\n" + run("xcodebuild", "-version", capture=True).stdout)
    devices = read_json("xcrun", "simctl", "list", "devices", "available", "-j")["devices"]
    udid = args.udid
    owned = not udid
    if udid:
        matches = [d for d in devices.get(args.runtime, []) if d["udid"] == udid
                   and d.get("deviceTypeIdentifier") == DEVICE_TYPE and d.get("isAvailable")]
        if len(matches) != 1:
            raise RuntimeError("--udid must be an available iPhone Duo on the exact --runtime")
    try:
        if owned:
            udid = run("xcrun", "simctl", "create", "Clarity-Duo-" + uuid.uuid4().hex[:8],
                       DEVICE_TYPE, args.runtime, capture=True).stdout.strip()
        (output / "simulator.txt").write_text(f"{args.runtime}\n{udid}\n")
        print(f"Artifacts: {output}", flush=True)
        already_booted = any(d["udid"] == udid and d["state"] == "Booted"
                             for group in devices.values() for d in group)
        if not already_booted:
            run("xcrun", "simctl", "boot", udid)
        run("xcrun", "simctl", "bootstatus", udid, "-b")
        common = ["-project", "Clarity.xcodeproj", "-scheme", "Clarity", "-testPlan", "Clarity",
                  "-destination", f"platform=iOS Simulator,id={udid}",
                  "-derivedDataPath", str(args.derived_data.resolve() if args.derived_data else output / "DerivedData"),
                  "-parallel-testing-enabled", "NO", "-maximum-concurrent-test-simulator-destinations", "1"]
        selection = [f"-only-testing:{f}" for f in filters]
        run("xcodebuild", "build-for-testing", *common, *selection)
        # Pose after the build so the test starts with freshly verified state.
        if args.angle is None:
            run("duoctl", "-d", udid, args.posture)
        else:
            run("duoctl", "-d", udid, "hinge", str(angle))
        run("duoctl", "-d", udid, "rotate", args.orientation)
        state = read_json("duoctl", "-d", udid, "state")
        (output / "before.json").write_text(json.dumps(state, indent=2) + "\n")
        verify_state(state, udid, angle, args.orientation)
        run("duoctl", "-d", udid, "screenshot", str(output / "before.png"))
        run("xcodebuild", "test-without-building", *common, *selection,
            "-resultBundlePath", str(output / "Tests.xcresult"))
        summary = read_json("xcrun", "xcresulttool", "get", "test-results", "summary",
                            "--path", str(output / "Tests.xcresult"))
        (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        if summary.get("passedTests", 0) < 1 or summary.get("failedTests", 0) > 0:
            raise RuntimeError("No passing tests (or test failures) in result bundle; check the XCTest filter")
        state = read_json("duoctl", "-d", udid, "state")
        (output / "after.json").write_text(json.dumps(state, indent=2) + "\n")
        verify_state(state, udid, angle, args.orientation)
    finally:
        if udid:
            # Diagnostics must not hide the build/test failure or prevent cleanup.
            try:
                state = run("duoctl", "-d", udid, "state", capture=True, check=False, timeout=20)
                (output / "final.json").write_text(state.stdout)
                run("duoctl", "-d", udid, "screenshot", str(output / "final.png"), check=False, timeout=20)
            except (OSError, RuntimeError) as error:
                print(f"Could not capture diagnostics: {error}", file=sys.stderr)
            finally:
                if owned:
                    run("xcrun", "simctl", "shutdown", udid, check=False)
                    run("xcrun", "simctl", "delete", udid, check=False)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
