#!/usr/bin/env python3
# Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
#
# Tiered test and quality gate runner for RefineID.
#
# Usage:
#   Scripts/test.py           # default: runs PR tier
#   Scripts/test.py commit    # fast pre-commit tier (whitespace check + lint)
#   Scripts/test.py pr        # fast per-push tier (lint, SPM, iOS build, macOS unit tests)
#   Scripts/test.py release   # full release matrix (pr + iOS simulator, DSS, DMG/ASC CLI)
#   Scripts/test.py nfc-signing # retained-field lifecycle and PACE regression tests
#   Scripts/test.py macos-mvp # localized local-card UI checks
#   Scripts/test.py repeat <suite> [filter] [max_repetitions] # RappEngine, PKCS11Bridge, or Xcode

from __future__ import annotations

import atexit
from collections.abc import Callable
from datetime import UTC, datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
from typing import NoReturn

import RunAppleTests as apple_runner

DEFAULT_CACHE_ROOT = Path(tempfile.gettempdir()) / f"refineid-apple-cache-{os.getuid()}"


class GateStepError(RuntimeError):
    """Raised when a single gate step fails under a StepCollector."""


class StepCollector:
    """Runs independent gate steps, collecting every failure for one summary."""

    def __init__(self, tier_name: str) -> None:
        self.tier_name = tier_name
        self.passed: list[str] = []
        self.failures: list[tuple[str, str]] = []

    def run(self, title: str, action: Callable[[], None]) -> bool:
        step(title)
        try:
            action()
        except GateStepError as err:
            self.failures.append((title, str(err)))
            print(f"STEP FAILED: {title}: {err}", file=sys.stderr)
            return False
        except SystemExit as err:
            detail = f"exited with status {err.code}"
            self.failures.append((title, detail))
            print(f"STEP FAILED: {title}: {detail}", file=sys.stderr)
            return False
        self.passed.append(title)
        return True

    def finish(self) -> None:
        if not self.failures:
            return
        total = len(self.passed) + len(self.failures)
        lines = [f"{self.tier_name} failed {len(self.failures)} of {total} steps:"]
        for title, detail in self.failures:
            lines.append(f"  - {title}: {detail}")
        fail("\n".join(lines))


def step(title: str) -> None:
    print(f"\n=== {title} ===")


def fail(message: str) -> NoReturn:
    print(f"\nTEST GATE FAILED: {message}", file=sys.stderr)
    sys.exit(1)


def select_iphone_simulator_destination(data: dict[str, object]) -> str:
    devices_by_runtime = data.get("devices")
    if not isinstance(devices_by_runtime, dict):
        fail("simctl returned unexpected device list format")

    stale_records: list[str] = []
    for runtime in devices_by_runtime.values():
        if not isinstance(runtime, list):
            continue
        for device in runtime:
            if not isinstance(device, dict):
                continue
            name = str(device.get("name", ""))
            if "iPhone" not in name:
                continue
            if device.get("isAvailable") is False:
                continue
            udid = str(device.get("udid", "")).strip()
            data_path_raw = device.get("dataPath")
            data_path = (
                Path(data_path_raw) if isinstance(data_path_raw, str) and data_path_raw else None
            )
            if data_path is None or not data_path.is_dir():
                stale_records.append(
                    f"{name} ({udid or 'no-udid'}): missing {data_path_raw or 'dataPath'}"
                )
                continue
            if udid:
                return f"platform=iOS Simulator,id={udid}"
            return f"platform=iOS Simulator,name={name}"

    if stale_records:
        details = "; ".join(stale_records)
        fail(
            "All available iPhone simulator records have missing data directories: "
            f"{details}. "
            "Repair CoreSimulator by removing stale devices (`xcrun simctl delete unavailable` "
            "or recreating broken simulators) and ensuring an iPhone simulator exists in "
            "Xcode Settings > Platforms or via `xcrun simctl create`."
        )

    fail(
        "No iPhone simulator is available to run RefineIDTests. "
        "Install one in Xcode's Settings > Platforms, or run this tier on a Mac that has one."
    )


def find_iphone_simulator_destination() -> str:
    try:
        res = subprocess.run(
            ["xcrun", "simctl", "list", "devices", "available", "-j"],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            fail(f"simctl failed with exit code {res.returncode}")
        data = json.loads(res.stdout)
    except Exception as e:
        fail(f"failed to query simulator devices: {e}")

    return select_iphone_simulator_destination(data)


derived_data = Path(
    os.environ.get("REFINEID_APPLE_DERIVED_DATA", str(DEFAULT_CACHE_ROOT / "DerivedData"))
)
spm_cache_root = Path(os.environ.get("REFINEID_APPLE_SPM_CACHE", str(DEFAULT_CACHE_ROOT / "spm")))
lsregister = Path(
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
)


def hide_build_from_spotlight() -> None:
    build_dir = derived_data.parent
    build_dir.mkdir(parents=True, exist_ok=True)
    (build_dir / ".metadata_never_index").touch(exist_ok=True)


def unregister_gate_builds() -> None:
    products = derived_data / "Build" / "Products"
    if not products.is_dir():
        return
    for root, dirs, _ in os.walk(products):
        rel_depth = len(Path(root).relative_to(products).parts)
        if rel_depth >= 2:
            dirs.clear()
            continue
        for d in list(dirs):
            if d.endswith(".app"):
                app_path = Path(root) / d
                if lsregister.is_file():
                    subprocess.run(
                        [str(lsregister), "-u", str(app_path)],
                        capture_output=True,
                        check=False,
                    )
                shutil.rmtree(app_path, ignore_errors=True)
                dirs.remove(d)


atexit.register(unregister_gate_builds)


def run_command(
    cmd: list[str],
    err_msg: str,
    env: dict[str, str] | None = None,
    *,
    deny_warnings: bool = False,
    raise_on_error: bool = False,
) -> None:
    def report_failure(message: str) -> NoReturn:
        if raise_on_error:
            raise GateStepError(message)
        fail(message)

    if not deny_warnings:
        res = subprocess.run(cmd, env=env, check=False)
        if res.returncode != 0:
            report_failure(err_msg)
        return

    warning_detected = threading.Event()
    process = subprocess.Popen(
        cmd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    threads: list[threading.Thread] = []
    if process.stdout is not None:
        out_thread = threading.Thread(
            target=apple_runner.forward_and_scan,
            args=(process.stdout, sys.stdout.buffer, warning_detected),
            daemon=True,
        )
        out_thread.start()
        threads.append(out_thread)
    if process.stderr is not None:
        err_thread = threading.Thread(
            target=apple_runner.forward_and_scan,
            args=(process.stderr, sys.stderr.buffer, warning_detected),
            daemon=True,
        )
        err_thread.start()
        threads.append(err_thread)
    returncode = process.wait()
    for thread in threads:
        thread.join(timeout=apple_runner.TERMINATION_GRACE_SECONDS)
    if returncode != 0:
        report_failure(err_msg)
    if warning_detected.is_set():
        report_failure(f"{err_msg} (compiler warning detected)")


def check_testing_tools() -> None:
    for script in (
        "TestRunAppleTests.py",
        "TestCheckTestFrameworks.py",
        "TestTartUITests.py",
        "TestTestGate.py",
    ):
        run_command(
            [sys.executable, "-B", f"Scripts/{script}"], "Testing-tool regression checks failed."
        )
    run_command(
        [sys.executable, "-B", "Scripts/CheckTestFrameworks.py"], "Test framework policy failed."
    )


def main() -> None:
    repo_root = Path(__file__).resolve().parent.parent
    os.chdir(repo_root)

    mode = sys.argv[1] if len(sys.argv) > 1 else "pr"

    if mode in {"commit", "pr", "release"}:
        check_testing_tools()

    if mode == "commit":
        run_command(
            [sys.executable, "-B", "Scripts/TestDocumentationGate.py"],
            "Documentation gate tests failed.",
        )

        diff_res = subprocess.run(
            [
                "git",
                "diff",
                "--cached",
                "--quiet",
                "--",
                "Scripts/QualityReceipt.py",
                "Scripts/TestQualityReceipt.py",
            ],
            check=False,
        )
        if diff_res.returncode != 0:
            step("Checking quality receipt gate behavior")
            run_command(
                [sys.executable, "-B", "Scripts/TestQualityReceipt.py"],
                "Quality receipt gate tests failed.",
            )

        step("Checking for whitespace errors in staged changes")
        run_command(
            ["git", "diff", "--cached", "--check"],
            "Staged changes contain trailing whitespace or whitespace errors.",
        )

        step("Running lint and layout gate (Scripts/lint.py)")
        run_command(
            [sys.executable, "Scripts/QualityReceipt.py", "lint-index"],
            "Lint gate failed.",
        )
        print("Commit gate passed.")

    elif mode in {"pr", "release"}:
        is_release = mode == "release"
        tier_label = "Release gate" if is_release else "PR gate"

        run_command(
            [sys.executable, "-B", "Scripts/TestDocumentationGate.py"],
            "Documentation gate tests failed.",
        )

        run_command(
            [sys.executable, "Scripts/QualityReceipt.py", "verify-clean-head"],
            "Push checks require a clean checkout.",
        )

        head_res = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            check=False,
        )
        if head_res.returncode != 0:
            fail("failed to resolve HEAD")
        checked_head = head_res.stdout.strip()

        tree_res = subprocess.run(
            ["git", "rev-parse", "HEAD^{tree}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if tree_res.returncode != 0:
            fail("failed to resolve HEAD tree")
        checked_tree = tree_res.stdout.strip()

        hide_build_from_spotlight()
        spm_cache_root.mkdir(parents=True, exist_ok=True)
        cardcore_scratch = str(spm_cache_root / "CardCore")
        pkcs11_scratch = str(spm_cache_root / "PKCS11Bridge")

        collector = StepCollector(tier_label)

        collector.run(
            "1. Testing exact-tree lint receipts",
            lambda: run_command(
                [sys.executable, "-B", "Scripts/TestQualityReceipt.py"],
                "Quality receipt gate tests failed.",
                raise_on_error=True,
            ),
        )

        collector.run(
            "2. Running lint and layout gate for HEAD",
            lambda: run_command(
                [sys.executable, "Scripts/QualityReceipt.py", "lint-head"],
                "Lint gate failed.",
                raise_on_error=True,
            ),
        )

        def run_cardcore_spm() -> None:
            run_command(
                [
                    "swift",
                    "build",
                    "--package-path",
                    "CardCore",
                    "--scratch-path",
                    cardcore_scratch,
                    "--build-tests",
                ],
                "CardCore package build failed.",
                deny_warnings=True,
                raise_on_error=True,
            )
            run_command(
                [
                    "swift",
                    "test",
                    "--package-path",
                    "CardCore",
                    "--scratch-path",
                    cardcore_scratch,
                ],
                "CardCore package tests failed.",
                deny_warnings=True,
                raise_on_error=True,
            )

        collector.run("3. Running CardCore package tests", run_cardcore_spm)

        collector.run(
            "4. Running PKCS11Bridge package tests",
            lambda: run_command(
                [
                    "swift",
                    "test",
                    "--package-path",
                    "PKCS11Bridge",
                    "--scratch-path",
                    pkcs11_scratch,
                ],
                "PKCS11Bridge package tests failed.",
                deny_warnings=True,
                raise_on_error=True,
            ),
        )

        collector.run(
            "5. Verifying iOS compilation",
            lambda: run_command(
                [
                    "xcodebuild",
                    "-derivedDataPath",
                    str(derived_data),
                    "-scheme",
                    "RefineID",
                    "-destination",
                    "generic/platform=iOS",
                    "-quiet",
                    "build",
                    "CODE_SIGNING_ALLOWED=NO",
                ],
                "iOS build failed. Check for platform-conditional compilation issues.",
                deny_warnings=True,
                raise_on_error=True,
            ),
        )

        collector.run(
            "6. Running unit test suite (RefineIDTests on macOS)",
            lambda: run_command(
                [
                    sys.executable,
                    "Scripts/RunAppleTests.py",
                    "-derivedDataPath",
                    str(derived_data),
                    "-scheme",
                    "RefineID",
                    "-destination",
                    "platform=macOS",
                    "-only-testing:RefineIDTests",
                    "-quiet",
                ],
                "Unit tests failed.",
                raise_on_error=True,
            ),
        )

        if is_release:
            sim_destination_box: list[str] = []

            def resolve_and_run_ios_unit_tests() -> None:
                sim_dest = find_iphone_simulator_destination()
                sim_destination_box.append(sim_dest)
                run_command(
                    [
                        sys.executable,
                        "Scripts/RunAppleTests.py",
                        "-derivedDataPath",
                        str(derived_data),
                        "-scheme",
                        "RefineID",
                        "-destination",
                        sim_dest,
                        "-only-testing:RefineIDTests",
                        "-quiet",
                    ],
                    "Unit tests failed on the iOS simulator.",
                    raise_on_error=True,
                )

            collector.run(
                "7. Running unit test suite (RefineIDTests on the iOS simulator)",
                resolve_and_run_ios_unit_tests,
            )

            collector.run(
                "8. Running core test suite (CardCoreTests on macOS, without RAPP integration)",
                lambda: run_command(
                    [
                        sys.executable,
                        "Scripts/RunAppleTests.py",
                        "-derivedDataPath",
                        str(derived_data),
                        "-scheme",
                        "RefineID",
                        "-destination",
                        "platform=macOS",
                        "-only-testing:CardCoreTests",
                        "-skip-testing:CardCoreTests/RappIntegrationTests",
                        "-quiet",
                    ],
                    "CardCore tests failed.",
                    raise_on_error=True,
                ),
            )

            collector.run(
                "9. Running RAPP integration tests (CardCoreTests/RappIntegrationTests on macOS)",
                lambda: run_command(
                    [
                        sys.executable,
                        "Scripts/RunAppleTests.py",
                        "-derivedDataPath",
                        str(derived_data),
                        "-scheme",
                        "RefineID",
                        "-destination",
                        "platform=macOS",
                        "-only-testing:CardCoreTests/RappIntegrationTests",
                        "-quiet",
                    ],
                    "RAPP integration tests failed.",
                    raise_on_error=True,
                ),
            )

            def run_ios_engine_tests() -> None:
                sim_dest = (
                    sim_destination_box[0]
                    if sim_destination_box
                    else find_iphone_simulator_destination()
                )
                run_command(
                    [
                        sys.executable,
                        "Scripts/RunAppleTests.py",
                        "-derivedDataPath",
                        str(derived_data),
                        "-scheme",
                        "RefineID",
                        "-destination",
                        sim_dest,
                        "-only-testing:CardCoreTests/RappBleAppearanceWatcherTests",
                        "-only-testing:CardCoreTests/CardCanOfferTests",
                        "-quiet",
                    ],
                    "Simulator-only engine tests failed.",
                    raise_on_error=True,
                )

            collector.run(
                "10. Running simulator-only engine tests on iOS (Bluetooth-gated, offer handoff)",
                run_ios_engine_tests,
            )

            collector.run(
                "11. Judging the Swift signers' documents with EU DSS (Scripts/dss-gate.py)",
                lambda: run_command(
                    [sys.executable, "Scripts/dss-gate.py"],
                    "A Swift signer's document is below the release level in DSS.",
                    raise_on_error=True,
                ),
            )

            def run_release_cli_tests() -> None:
                run_command(
                    ["swift", "Scripts/TestMacosNotarizedDmgBuilder.swift"],
                    "The direct-download DMG builder command-line tests failed.",
                    raise_on_error=True,
                )
                run_command(
                    ["swift", "Scripts/TestAppleAppStoreConnectReleaseManager.swift"],
                    "The App Store Connect release manager command-line tests failed.",
                    raise_on_error=True,
                )

            collector.run(
                "12. Running the direct-download DMG builder and release manager CLI tests",
                run_release_cli_tests,
            )

        collector.finish()

        run_command(
            [
                sys.executable,
                "Scripts/QualityReceipt.py",
                "verify-head",
                checked_head,
                checked_tree,
            ],
            "The checked-out commit changed during push checks.",
        )

        if is_release:
            print(
                "\nRelease gate passed: gate tests, lint, CardCore and PKCS11Bridge "
                "package tests, iOS build, RefineIDTests on macOS and iOS, CardCoreTests, "
                "RappIntegrationTests, simulator Bluetooth and offer-handoff tests, "
                "the DSS gate, and DMG/ASC CLI tests."
            )
        else:
            print(
                "\nPR gate passed: gate tests, lint, CardCore and PKCS11Bridge package tests, "
                "iOS build, and macOS RefineIDTests "
                "(run `Scripts/test.py release` before App Store / DMG release cuts)."
            )

    elif mode == "nfc-signing":
        hide_build_from_spotlight()
        step("Testing retained NFC field lifecycle and PACE")
        run_command(
            [
                sys.executable,
                "Scripts/RunAppleTests.py",
                "-derivedDataPath",
                str(derived_data),
                "-scheme",
                "RefineID",
                "-destination",
                "platform=macOS",
                "-only-testing:CardCoreTests/HeldCardSessionTests",
                "-only-testing:CardCoreTests/PaceEstablishmentTests",
                "-only-testing:CardCoreTests/CommandApduTests",
                "-only-testing:CardCoreTests/CardExchangeTraceTests",
                "-only-testing:CardCoreTests/CardExchangeProgressTests",
                "-only-testing:CardCoreTests/OnDemandPinExperimentTests",
                "-only-testing:CardCoreTests/OnDemandPinPublicationTests",
                "-only-testing:CardCoreTests/SecureMessagingChannelTests",
                "-only-testing:RefineIDTests/SmartCardTransmitTests",
                "-quiet",
            ],
            "NFC signing regression tests failed.",
        )

    elif mode == "macos-mvp":
        if os.environ.get("REFINEID_UI_TEST_GUEST") != "tart":
            run_command(
                [sys.executable, "Scripts/test-ui-tart.py", "macos-ci", "macos-mvp"],
                "Headless macOS MVP UI checks failed.",
            )
            return
        hide_build_from_spotlight()
        step("Checking the macOS MVP user interface")
        timestamp = datetime.now(UTC).isoformat(timespec="seconds")
        result_path = f"build/macos-mvp-ui-{timestamp}.xcresult"
        run_command(
            [
                sys.executable,
                "Scripts/RunAppleTests.py",
                "-derivedDataPath",
                str(derived_data),
                "-scheme",
                "RefineID",
                "-testPlan",
                "RefineIDUITests",
                "-destination",
                "platform=macOS",
                "-only-testing:RefineIDUITests/MacMvpUITests",
                "-resultBundlePath",
                result_path,
                "-quiet",
            ],
            "macOS MVP UI checks failed.",
        )

    elif mode == "repeat":
        suite_target = sys.argv[2] if len(sys.argv) > 2 else ""
        spm_packages = {"RappEngine": "CardCore", "PKCS11Bridge": "PKCS11Bridge"}
        xcode_bundles = {"CardCoreTests", "RefineIDTests"}
        if suite_target not in spm_packages and suite_target not in xcode_bundles:
            print(
                f"Usage: {sys.argv[0]} repeat "
                "<RappEngine|PKCS11Bridge|CardCoreTests|RefineIDTests> "
                "[filter] [max_repetitions]",
                file=sys.stderr,
            )
            sys.exit(2)
        test_filter = sys.argv[3] if len(sys.argv) > 3 else None
        raw_repetitions = sys.argv[4] if len(sys.argv) > 4 else "25"
        if not (raw_repetitions.isascii() and raw_repetitions.isdigit()):
            fail(f"max_repetitions must be an ASCII positive integer, got: {raw_repetitions}")
        repetitions = int(raw_repetitions)
        if repetitions < 1:
            fail(f"max_repetitions must be at least 1, got: {raw_repetitions}")
        max_repetitions = str(repetitions)
        hide_build_from_spotlight()
        step(f"Repeating {suite_target} until failure (max {max_repetitions})")
        if suite_target in spm_packages:
            package = spm_packages[suite_target]
            repeat_cmd = [
                "swift",
                "test",
                "--package-path",
                package,
                "--scratch-path",
                f"build/spm/{package}",
                "--repeat-until",
                "fail",
                "--maximum-repetitions",
                max_repetitions,
            ]
            if test_filter:
                repeat_cmd.extend(["--filter", test_filter])
            run_command(
                repeat_cmd,
                f"{suite_target} repeated test run failed.",
                deny_warnings=True,
            )
        else:
            only_testing = (
                f"-only-testing:{suite_target}/{test_filter}"
                if test_filter
                else f"-only-testing:{suite_target}"
            )
            run_command(
                [
                    sys.executable,
                    "Scripts/RunAppleTests.py",
                    "-derivedDataPath",
                    str(derived_data),
                    "-scheme",
                    "RefineID",
                    "-destination",
                    "platform=macOS",
                    only_testing,
                    "-test-iterations",
                    max_repetitions,
                    "-run-tests-until-failure",
                    "-quiet",
                ],
                f"{suite_target} repeated test run failed.",
            )

    else:
        print(
            f"Usage: {sys.argv[0]} [commit|pr|release|nfc-signing|macos-mvp|repeat]",
            file=sys.stderr,
        )
        sys.exit(2)


if __name__ == "__main__":
    main()
