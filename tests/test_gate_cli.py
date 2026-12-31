#!/usr/bin/env python3
"""Tests for bin/gate.sh syntax, static fail-fast, self-check, and timeout kill."""

from __future__ import annotations

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
GATE_SH = REPO_ROOT / "bin" / "gate.sh"


class TestGateCli(unittest.TestCase):
    @staticmethod
    def _isolated_env(**extra: str) -> dict[str, str]:
        env = os.environ.copy()
        env.pop("PROJECT_DIR", None)
        env.pop("STATIC_RULES", None)
        env["GATE_CONFIG"] = "/dev/null"
        env.update(extra)
        return env

    def test_bash_syntax_is_valid(self) -> None:
        res = subprocess.run(["bash", "-n", str(GATE_SH)], capture_output=True, text=True, check=False)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_self_check_and_static_pass_on_example_project(self) -> None:
        res = subprocess.run(
            ["bash", str(GATE_SH), "self-check"],
            env=self._isolated_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("STATIC_GUARD_OK", res.stdout)
        self.assertIn("GATE_SELF_CHECK_OK", res.stdout)

    def test_verify_fails_fast_on_static_violation_before_godot(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            proj = Path(td) / "proj"
            (proj / "scripts" / "systems").mkdir(parents=True)
            (proj / "scripts" / "systems" / "bad.gd").write_text("func f(): return randf()\n", encoding="utf-8")
            env = self._isolated_env(PROJECT_DIR=str(proj), GODOT_BIN="/nonexistent/godot")
            res = subprocess.run(["bash", str(GATE_SH), "verify"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 1)
            self.assertIn("GATE_VERIFY_FAIL step=static_guard", res.stdout)

    def test_process_group_timeout_kills_hung_command(self) -> None:
        t0 = time.monotonic()
        res = subprocess.run(
            ["bash", str(GATE_SH), "run-timeout", "1", "bash", "-c", "sleep 25 & wait"],
            env=self._isolated_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        elapsed = time.monotonic() - t0
        self.assertEqual(res.returncode, 124, res.stderr + res.stdout)
        self.assertIn("GATE_TIMEOUT seconds=1", res.stderr)
        self.assertLess(elapsed, 6.0)


if __name__ == "__main__":
    unittest.main()
