#!/usr/bin/env python3
"""Unit tests for tools/static_guard.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT = REPO_ROOT / "tools" / "static_guard.py"
EXAMPLE_PROJECT = REPO_ROOT / "example_project"
EXAMPLE_RULES = REPO_ROOT / "rules" / "static_rules.example.json"


class TestStaticGuard(unittest.TestCase):
    def test_example_project_passes_default_rules(self) -> None:
        res = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(EXAMPLE_PROJECT), "--rules", str(EXAMPLE_RULES)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("STATIC_GUARD_OK", res.stdout)

    def test_comment_and_quote_stripping_plus_violation_catch(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            sim = root / "scripts" / "systems"
            sim.mkdir(parents=True)
            # Safe: randf only inside comment
            (sim / "safe.gd").write_text(
                'func ok() -> String:\n\t# randf() in comment is ignored\n\treturn "ok # not comment"\n',
                encoding="utf-8",
            )
            # Unsafe: real randf call
            (sim / "bad.gd").write_text(
                "func roll() -> float:\n\treturn randf() # comment\n",
                encoding="utf-8",
            )
            # Whitelisted file with randf should be ignored
            (sim / "fx_only.gd").write_text(
                "func jitter() -> float:\n\treturn randf()\n",
                encoding="utf-8",
            )
            rules_file = root / "rules.json"
            rules_file.write_text(
                json.dumps({
                    "rules": [
                        {
                            "id": "NO_GLOBAL_RNG",
                            "targets": ["scripts/systems"],
                            "scan_exts": [".gd"],
                            "exclude_files": ["fx_only.gd"],
                            "strip_comments": True,
                            "pattern": r"\brandf\b",
                        }
                    ]
                }),
                encoding="utf-8",
            )
            res = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(root), "--rules", str(rules_file)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 1)
            self.assertIn("bad.gd:2", res.stderr)
            self.assertNotIn("safe.gd", res.stderr)
            self.assertNotIn("fx_only.gd", res.stderr)


if __name__ == "__main__":
    unittest.main()
