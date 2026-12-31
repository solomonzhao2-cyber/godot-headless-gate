#!/usr/bin/env python3
"""Cross-platform safety and boundary tests for tools/sandbox_ctl.py."""

from __future__ import annotations

import os
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT = REPO_ROOT / "tools" / "sandbox_ctl.py"


class TestSandboxCtl(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name).resolve()
        self.sandbox_root = self.base / "sb_root"
        self.fake_repo = self.base / "repo"
        self.archive_dir = self.base / "archives"
        (self.fake_repo / "game_proj").mkdir(parents=True)
        (self.fake_repo / "game_proj" / "tracked.gd").write_text("var x = 1\n", encoding="utf-8")
        # Initialize a minimal git repo so git hash-object dedup is exercised
        subprocess.run(["git", "init", "-q"], cwd=self.fake_repo, check=True)
        subprocess.run(["git", "config", "user.email", "ci@example.com"], cwd=self.fake_repo, check=True)
        subprocess.run(["git", "config", "user.name", "CI"], cwd=self.fake_repo, check=True)
        subprocess.run(["git", "add", "."], cwd=self.fake_repo, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=self.fake_repo, check=True)

        self.env = os.environ.copy()
        self.env.update({
            "SANDBOX_ROOT": str(self.sandbox_root),
            "SANDBOX_REPO": str(self.fake_repo),
            "SANDBOX_PROJECT_DIR": "game_proj",
            "SANDBOX_ARCHIVE_DIR": str(self.archive_dir),
            "SANDBOX_TTL_DAYS": "3",
        })

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_ctl(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            env=self.env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_create_list_archive_and_clean_flow(self) -> None:
        r_new = self.run_ctl("new", "ci_run")
        self.assertEqual(r_new.returncode, 0, r_new.stderr)
        box = Path(r_new.stdout.strip())
        self.assertTrue(box.is_dir())

        # Create a repo copy containing both unchanged tracked file and a brand-new log
        copy_dir = box / "c1"
        (copy_dir / "game_proj").mkdir(parents=True)
        (copy_dir / "game_proj" / "tracked.gd").write_text("var x = 1\n", encoding="utf-8")
        (box / "run.log").write_text("SIM_OK passed=42\n", encoding="utf-8")

        r_list = self.run_ctl("list")
        self.assertEqual(r_list.returncode, 0, r_list.stderr)
        self.assertIn(str(box), r_list.stdout)
        self.assertIn("state=IDLE", r_list.stdout)

        r_clean = self.run_ctl("clean", str(box))
        self.assertEqual(r_clean.returncode, 0, r_clean.stderr)
        self.assertFalse(box.exists())
        self.assertIn("ARCHIVE ", r_clean.stdout)

        archives = list(self.archive_dir.glob("*.tar.gz"))
        self.assertEqual(len(archives), 1)
        with tarfile.open(archives[0], "r:gz") as tar:
            names = tar.getnames()
        self.assertIn("run.log", names)
        self.assertNotIn("c1/game_proj/tracked.gd", names)

    def test_refuses_outside_path_and_invalid_tag(self) -> None:
        self.assertNotEqual(self.run_ctl("new", "../escape").returncode, 0)
        self.assertNotEqual(self.run_ctl("clean", str(self.fake_repo)).returncode, 0)
        self.assertNotEqual(self.run_ctl("clean", "/").returncode, 0)

    def test_refuses_live_process_in_sandbox(self) -> None:
        box = Path(self.run_ctl("new", "busy_box").stdout.strip())
        holder = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(15)"],
            cwd=str(box),
        )
        try:
            time.sleep(0.25)
            r_clean = self.run_ctl("clean", str(box))
            self.assertEqual(r_clean.returncode, 1)
            self.assertIn("still in use", r_clean.stderr)
            self.assertTrue(box.exists())
        finally:
            holder.terminate()
            holder.wait(timeout=5)
        r_after = self.run_ctl("clean", str(box))
        self.assertEqual(r_after.returncode, 0, r_after.stderr)

    def test_large_file_requires_drop_large_flag(self) -> None:
        box = Path(self.run_ctl("new", "big_box").stdout.strip())
        (box / "huge.log").write_bytes(b"x" * 5_100_000)
        r_refuse = self.run_ctl("clean", str(box))
        self.assertEqual(r_refuse.returncode, 1)
        self.assertIn("--drop-large", r_refuse.stderr)
        self.assertTrue(box.exists())

        r_drop = self.run_ctl("clean", str(box), "--drop-large")
        self.assertEqual(r_drop.returncode, 0, r_drop.stderr)
        self.assertFalse(box.exists())

    def test_blobs_in_git_dedups_when_working_tree_diverges(self) -> None:
        # Mutate the working-tree tracked file after commit so filecmp.cmp fails
        # and deduplication must rely on git hash-object / git cat-file blob lookup.
        (self.fake_repo / "game_proj" / "tracked.gd").write_text("var x = 2  # modified in working tree\n", encoding="utf-8")

        box = Path(self.run_ctl("new", "git_blob_dedup").stdout.strip())
        copy_dir = box / "c1" / "game_proj"
        copy_dir.mkdir(parents=True)
        # Matches committed HEAD blob (should be skipped via blobs_in_git)
        (copy_dir / "tracked.gd").write_text("var x = 1\n", encoding="utf-8")
        # Brand-new content never committed (must be archived)
        (copy_dir / "modified.gd").write_text("var y = 99\n", encoding="utf-8")

        r_clean = self.run_ctl("clean", str(box))
        self.assertEqual(r_clean.returncode, 0, r_clean.stderr)
        self.assertFalse(box.exists())

        archives = list(self.archive_dir.glob("*.tar.gz"))
        self.assertEqual(len(archives), 1)
        with tarfile.open(archives[0], "r:gz") as tar:
            names = tar.getnames()
        self.assertNotIn("c1/game_proj/tracked.gd", names)
        self.assertIn("c1/game_proj/modified.gd", names)

    def test_gc_cleans_expired_and_deleting_leftovers(self) -> None:
        box = Path(self.run_ctl("new", "old_box").stdout.strip())
        # Backdate mtime by 5 days
        old_ts = time.time() - 5 * 86400
        os.utime(box / ".gate_sandbox", (old_ts, old_ts))
        os.utime(box, (old_ts, old_ts))

        deleting = self.sandbox_root / ".deleting"
        deleting.mkdir(mode=0o700, exist_ok=True)
        leftover = deleting / "orphan.abcd1234"
        leftover.mkdir()
        (leftover / "junk.txt").write_text("leftover", encoding="utf-8")

        r_gc = self.run_ctl("gc")
        self.assertEqual(r_gc.returncode, 0, r_gc.stderr)
        self.assertIn("GC_DONE handled=2 failed=0", r_gc.stdout)
        self.assertFalse(box.exists())
        self.assertFalse(leftover.exists())


if __name__ == "__main__":
    unittest.main()
