# iPhone Duo UI tests

Clarity's normal iOS workflow runs the full test plan on an available non-Duo
iPhone, excluding Duo so the full suite cannot accidentally use an unposed Duo.
The separate **iPhone Duo UI tests** workflow is manually dispatched, using the
same `xcode-27` runner label, with explicit test, posture, orientation and runtime
inputs. It runs only the selected UI tests. Provision that runner with an Apple
Silicon Mac, Xcode 27.1 or later, Homebrew and the exact Duo-compatible runtime.
The workflow does not download runtimes or choose the newest available one.
Select the intended Xcode with `DEVELOPER_DIR` before local execution (or in the
runner environment). Xcode and runtime versions are independent.

## Local usage

Install the actual CLI with the supported upstream Homebrew tap:

```sh
brew install skarol/tap/duoctl
duoctl --version
xcodebuild -version
xcrun simctl list runtimes
```

Require duoctl **0.2.1 or later**: this includes the short hinge sweep needed to
avoid breaking screen switching on iOS 27.1. If already installed, use
`brew update && brew upgrade skarol/tap/duoctl`. Installing an agent skill via
`npx skills add` is a separate supported distribution, but is unnecessary here.
AXe is optional for duoctl's accessibility interactions and is not needed by
this workflow. The first CLI action compiles and caches an arm64 simulator
helper using Xcode's clang; keep the selected toolchain consistent.

Run a single existing test with the inner display open, in portrait:

```sh
python3 scripts/run-duo-ui-tests.py \
  --posture open --orientation portrait \
  --only-testing ClarityUITests/TaskListUITests/testSeededTasksAppear
```

The default runtime is exactly `com.apple.CoreSimulator.SimRuntime.iOS-27-1`.
Use an identifier from `simctl list runtimes` for another installed Duo runtime,
including device-specific variants. For example:

```sh
python3 scripts/run-duo-ui-tests.py \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4 \
  --posture half --orientation landscape \
  --only-testing ClarityUITests/TaskListUITests
```

`--posture close`, `half`, and `open` request 0°, 90°, and 180° respectively.
`--angle 135` overrides the preset. Repeat `--only-testing` for several filters;
omit it to run all `ClarityUITests`. Use `--udid UUID --runtime IDENTIFIER` to
reuse one exact available Duo. That simulator's app data and posture will be
changed, and it is left booted; only simulators created by the script are shut
down and deleted. Do not run concurrent tests against a reused UDID.

The script creates a dedicated simulator by default, waits for boot completion,
builds for testing, and then applies the pose. Both duoctl's `-d UUID` and
xcodebuild's `-destination platform=iOS Simulator,id=UUID` use the same device.
Parallel testing is disabled so Xcode does not run the test on an unposed clone.
The script reads back the hinge, screen and interface orientation before and
after `test-without-building`, and fails if they disagree. Test failures remain
failures even if final diagnostics succeed. Results, state JSON, tool versions,
simulator identity and active-screen screenshots go under `build/duo-ui/` in a
unique directory, or a new path supplied with `--output`. CI also captures the
console log and uploads the result bundle and evidence, including on failure.
Use `--derived-data PATH` to reuse a previous Xcode build directory across
sequential runs; do not share that directory between concurrent invocations.
CLI calls have a 120-second limit (20 seconds for final diagnostics), simulator
commands five minutes, and each Xcode build/test command 30 minutes. On timeout,
the wrapper terminates the command's process group and attempts cleanup.

## Limits and interpretation

- duoctl uses private, undocumented simulator interfaces. Upstream has checked
  Xcode 27.1/27.2, but future toolchains may break it. It cannot fold real devices.
- Interface orientation is relative to the active display; the inner display
  is rotated relative to the cover. Use `duoctl rotate`, rather than assuming
  that `XCUIDevice.orientation` changes the Duo's displayed interface.
- Intermediate angles on iOS 27.2 drift by several degrees. The script allows
  ±8° for intermediate angles and ±0.5° at the endpoints. At 31–119° it records
  the active screen without asserting one: the handover is not a fixed public
  contract. `half` describes hinge angle, not a guaranteed tabletop layout.
- Before/after checks establish the starting and ending pose, not continuous
  monitoring. Tests should not change orientation or hinge state. For a pose
  matrix, run separate invocations (or dispatches) with different output paths.
- This prepares XCTest's environment; it does not replace XCTest's touch
  delivery with duoctl. Upstream documents inner-screen touch routing problems
  in other automation tools. If XCTest interactions fail on the inner screen,
  inspect the result bundle and screenshots; a valid pose alone is not evidence
  that an interaction worked. Clarity's existing UI tests also assume tab-bar
  navigation, which may need separate adaptation for a wider Duo layout.
- A test can match zero methods if its identifier is misspelled. The wrapper
  reads the result summary and requires at least one passing test, failing
  empty or entirely skipped selections. When selecting multiple methods,
  inspect the summary count to confirm every intended method ran.
- Device Hub's hinge slider and rotation indicator do not track CLI changes.
  Trust recorded device state and active-screen captures. A 27.1 simulator
  stuck by an older duoctl may need recreating.

Verified command syntax and installation against the
[upstream README](https://github.com/skarol/duoctl),
[v0.2.1 CLI source](https://github.com/skarol/duoctl/blob/v0.2.1/skills/duoctl/scripts/duoctl)
and [Homebrew formula](https://github.com/skarol/homebrew-tap/blob/main/Formula/duoctl.rb).

The wrapper's device targeting, posture checks, failure propagation and cleanup
can be checked without Xcode using
`python3 -m unittest discover -s scripts -p 'test_*.py'`.

## Validation on 8 November 2026

- Installed Homebrew duoctl 0.2.1 and checked its actual CLI help.
- Five wrapper tests passed, including termination of a stalled command.
- Both workflow YAML files parsed; the regular simulator selector ran against
  this Mac's installed inventory and selected a non-Duo iPhone. Its runtime
  parser now accepts device-specific suffixes such as `-iPhone19-4`.
- Xcode 27.2 (27B48) built Clarity successfully. On
  `com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4` (24B91014),
  `ClarityUITests/TaskListUITests/testSeededTasksAppear` passed: one test,
  zero failures and zero skips. The exact same UDID reported 180°, inner display,
  portrait before and after. The wrapper deleted its temporary simulator.
- The initial iOS 27.1 attempt built successfully but stalled in duoctl's
  hinge-angle helper; it was stopped and its temporary simulator removed.
  The wrapper now bounds such stalls. The 27.2 attempt reported a simulator
  data-migration warning and Xcode build-version parsing messages, but completed
  the selected test successfully. These results do not validate every runtime,
  pose, or touch-driven test. The default remains explicitly pinned to 27.1;
  use the runtime override above to reproduce the successful local run.
- `swift build` and `swift test` cannot run here because this repository has no
  `Package.swift`; Xcode build/test validation was used instead. Existing asset
  catalog and build-script warnings remain. GitHub Actions has not been run
  remotely; its runner still needs the documented prerequisites.

Local evidence is in `build/duo-validation-27-2/`: `summary.json`,
`before.json`, `after.json`, screenshots, `console.log` and `Tests.xcresult`.
