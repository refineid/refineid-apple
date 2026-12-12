#!/usr/bin/env python3
# Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0 (https://www.apache.org/licenses/LICENSE-2.0).
"""Usage: python3 -B Scripts/TestTestGate.py. Uses synthetic simulator records only."""

from contextlib import redirect_stderr
import io
from pathlib import Path
import tempfile
import unittest

import test as test_gate

SYNTHETIC_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-99-0"
STALE_UDID = "00000000-0000-0000-0000-000000000001"
HEALTHY_UDID = "00000000-0000-0000-0000-000000000002"
SECOND_STALE_UDID = "00000000-0000-0000-0000-000000000003"
EXPECTED_FAILURE_CODE = 1


class SimulatorSelectionTests(unittest.TestCase):
    def test_selects_healthy_simulator_by_udid_when_stale_precedes_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stale_data = root / "stale-device" / "data"
            healthy_data = root / "healthy-device" / "data"
            healthy_data.mkdir(parents=True)

            payload: dict[str, object] = {
                "devices": {
                    SYNTHETIC_RUNTIME: [
                        {
                            "name": "iPhone Synthetic",
                            "udid": STALE_UDID,
                            "isAvailable": True,
                            "dataPath": str(stale_data),
                        },
                        {
                            "name": "iPhone Synthetic",
                            "udid": HEALTHY_UDID,
                            "isAvailable": True,
                            "dataPath": str(healthy_data),
                        },
                    ]
                }
            }

            destination = test_gate.select_iphone_simulator_destination(payload)
            self.assertEqual(destination, f"platform=iOS Simulator,id={HEALTHY_UDID}")

    def test_fails_with_recovery_steps_when_only_stale_simulators_exist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stale_one = root / "missing-one" / "data"
            stale_two = root / "missing-two" / "data"

            payload: dict[str, object] = {
                "devices": {
                    SYNTHETIC_RUNTIME: [
                        {
                            "name": "iPhone Stale A",
                            "udid": STALE_UDID,
                            "isAvailable": True,
                            "dataPath": str(stale_one),
                        },
                        {
                            "name": "iPhone Stale B",
                            "udid": SECOND_STALE_UDID,
                            "isAvailable": True,
                            "dataPath": str(stale_two),
                        },
                    ]
                }
            }

            stderr_buf = io.StringIO()
            with redirect_stderr(stderr_buf), self.assertRaises(SystemExit) as ctx:
                test_gate.select_iphone_simulator_destination(payload)

            self.assertEqual(ctx.exception.code, EXPECTED_FAILURE_CODE)
            err = stderr_buf.getvalue()
            self.assertIn("missing data directories", err)
            self.assertIn(STALE_UDID, err)
            self.assertIn("xcrun simctl", err)

    def test_fails_when_no_iphone_simulator_exists(self) -> None:
        payload: dict[str, object] = {
            "devices": {
                SYNTHETIC_RUNTIME: [
                    {
                        "name": "iPad Synthetic",
                        "udid": HEALTHY_UDID,
                        "isAvailable": True,
                        "dataPath": "/nonexistent/ipad",
                    }
                ]
            }
        }

        stderr_buf = io.StringIO()
        with redirect_stderr(stderr_buf), self.assertRaises(SystemExit) as ctx:
            test_gate.select_iphone_simulator_destination(payload)

        self.assertEqual(ctx.exception.code, EXPECTED_FAILURE_CODE)
        self.assertIn("No iPhone simulator is available", stderr_buf.getvalue())


if __name__ == "__main__":
    unittest.main()
