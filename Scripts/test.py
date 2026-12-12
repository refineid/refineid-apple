#!/usr/bin/env python3
# Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
#
# Tiered test and quality gate runner for RefineID.
#
# Usage:
#   Scripts/test.py           # default: runs PR tier
#   Scripts/test.py commit    # fast pre-commit tier (whitespace check + lint)
#   Scripts/test.py pr        # PR / pre-push tier (lint, package tests, iOS build, unit tests, DSS)
#   Scripts/test.py nfc-signing # retained-field lifecycle and PACE regression tests
#   Scripts/test.py macos-mvp # localized local-card UI checks
#   Scripts/test.py repeat <suite> [filter] [max_repetitions] # RappEngine, PKCS11Bridge, or Xcode

from __future__ import annotations

import atexit
from datetime import UTC, datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
from typing import NoReturn

import RunAppleTests as apple_runner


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


derived_data = Path("build/DerivedData")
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
) -> None:
    if not deny_warnings:
        res = subprocess.run(cmd, env=env, check=False)
        if res.returncode != 0:
            fail(err_msg)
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
        fail(err_msg)
    if warning_detected.is_set():
        fail(f"{err_msg} (compiler warning detected)")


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

    if mode in {"commit", "pr"}:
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

    elif mode == "pr":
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

        step("1. Testing exact-tree lint receipts")
        run_command(
            [sys.executable, "-B", "Scripts/TestQualityReceipt.py"],
            "Quality receipt gate tests failed.",
        )

        step("2. Running lint and layout gate for HEAD")
        run_command(
            [sys.executable, "Scripts/QualityReceipt.py", "lint-head"],
            "Lint gate failed.",
        )

        hide_build_from_spotlight()

        step("3. Running CardCore package tests")
        run_command(
            [
                "swift",
                "build",
                "--package-path",
                "CardCore",
                "--scratch-path",
                "build/spm/CardCore",
                "--build-tests",
            ],
            "CardCore package build failed.",
            deny_warnings=True,
        )
        run_command(
            [
                "swift",
                "test",
                "--package-path",
                "CardCore",
                "--scratch-path",
                "build/spm/CardCore",
            ],
            "CardCore package tests failed.",
            deny_warnings=True,
        )

        step("4. Running PKCS11Bridge package tests")
        run_command(
            [
                "swift",
                "test",
                "--package-path",
                "PKCS11Bridge",
                "--scratch-path",
                "build/spm/PKCS11Bridge",
            ],
            "PKCS11Bridge package tests failed.",
            deny_warnings=True,
        )

        step("5. Verifying iOS compilation")
        run_command(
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
        )

        step("6. Running unit test suite (RefineIDTests on macOS)")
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
                "-only-testing:RefineIDTests",
                "-quiet",
            ],
            "Unit tests failed.",
        )

        step("7. Running unit test suite (RefineIDTests on the iOS simulator)")
        sim_destination = find_iphone_simulator_destination()
        run_command(
            [
                sys.executable,
                "Scripts/RunAppleTests.py",
                "-derivedDataPath",
                str(derived_data),
                "-scheme",
                "RefineID",
                "-destination",
                sim_destination,
                "-only-testing:RefineIDTests",
                "-quiet",
            ],
            "Unit tests failed on the iOS simulator.",
        )

        step("8. Running core test suite (CardCoreTests on macOS, without RAPP integration)")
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
                "-only-testing:CardCoreTests",
                "-skip-testing:CardCoreTests/RappIntegrationTests",
                "-quiet",
            ],
            "CardCore tests failed.",
        )

        step("9. Running RAPP integration tests (CardCoreTests/RappIntegrationTests on macOS)")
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
                "-only-testing:CardCoreTests/RappIntegrationTests",
                "-quiet",
            ],
            "RAPP integration tests failed.",
        )

        step("10. Running simulator-only engine tests on iOS (Bluetooth-gated, offer handoff)")
        run_command(
            [
                sys.executable,
                "Scripts/RunAppleTests.py",
                "-derivedDataPath",
                str(derived_data),
                "-scheme",
                "RefineID",
                "-destination",
                sim_destination,
                "-only-testing:CardCoreTests/RappBleAppearanceWatcherTests",
                "-only-testing:CardCoreTests/CardCanOfferTests",
                "-quiet",
            ],
            "Simulator-only engine tests failed.",
        )

        step("11. Judging the Swift signers' documents with EU DSS (Scripts/dss-gate.py)")
        run_command(
            [sys.executable, "Scripts/dss-gate.py"],
            "A Swift signer's document is below the release level in DSS.",
        )

        step("12. Running the direct-download DMG builder and release manager command-line tests")
        run_command(
            ["swift", "Scripts/TestMacosNotarizedDmgBuilder.swift"],
            "The direct-download DMG builder command-line tests failed.",
        )
        run_command(
            ["swift", "Scripts/TestAppleAppStoreConnectReleaseManager.swift"],
            "The App Store Connect release manager command-line tests failed.",
        )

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

        print(
            "\nPR gate passed: gate tests, lint, DMG builder tests, CardCore and PKCS11Bridge "
            "package tests, iOS build, RefineIDTests on macOS and iOS, CardCoreTests, "
            "RappIntegrationTests, simulator Bluetooth and offer-handoff tests, and the DSS gate."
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
            f"Usage: {sys.argv[0]} [commit|pr|nfc-signing|macos-mvp|repeat]",
            file=sys.stderr,
        )
        sys.exit(2)


if __name__ == "__main__":
    main()
