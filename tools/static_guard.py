#!/usr/bin/env python3
"""Config-driven static regression & determinism guard for Godot 4 projects.

Reads a JSON ruleset defining target paths, file extensions, regex patterns,
optional file whitelists, and quote-aware `#` inline comment stripping.
Exits 0 on zero hits, 1 on violations, 2 on invalid arguments/config.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from typing import Any

DEFAULT_SKIP_DIRS = {".godot", ".git", "__pycache__", "node_modules"}


def strip_inline_comment(line: str) -> str:
    """Return code slice before any `#` outside single/double quotes."""
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and (in_single or in_double):
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            return line[:idx]
    return line


def iter_target_files(
    base_dir: Path,
    targets: list[str],
    exts: set[str],
    include_filenames: set[str],
    skip_dirs: set[str],
) -> list[Path]:
    seen: set[Path] = set()
    out: list[Path] = []
    for raw_t in targets:
        target = (base_dir / raw_t).resolve()
        if not target.exists():
            continue
        if target.is_file():
            if target not in seen and (target.suffix in exts or target.name in include_filenames):
                seen.add(target)
                out.append(target)
            continue
        for root, dirs, files in os.walk(target):
            dirs[:] = sorted(d for d in dirs if d not in skip_dirs)
            for fn in sorted(files):
                fp = Path(root) / fn
                if fp not in seen and (fp.suffix in exts or fn in include_filenames):
                    seen.add(fp)
                    out.append(fp)
    return out


def run_rules(base_dir: Path, rules_cfg: dict[str, Any]) -> tuple[dict[str, list[str]], int]:
    skip_dirs = set(rules_cfg.get("skip_dirs", DEFAULT_SKIP_DIRS))
    rules = rules_cfg.get("rules", [])
    if not isinstance(rules, list):
        raise ValueError("'rules' must be a JSON array")

    hits_by_rule: dict[str, list[str]] = {}
    total_hits = 0

    for rule in rules:
        rid = str(rule.get("id", "")).strip()
        pattern_raw = str(rule.get("pattern", "")).strip()
        if not rid or not pattern_raw:
            raise ValueError(f"Invalid rule definition (missing id or pattern): {rule!r}")
        regex = re.compile(pattern_raw)
        targets = [str(t) for t in rule.get("targets", ["."])]
        exts = {str(e) for e in rule.get("scan_exts", [".gd"])}
        include_filenames = {str(f) for f in rule.get("include_filenames", [])}
        whitelist = {str(w) for w in rule.get("exclude_files", [])}
        strip_comments = bool(rule.get("strip_comments", True))

        files = iter_target_files(base_dir, targets, exts, include_filenames, skip_dirs)
        rule_hits: list[str] = []
        for fp in files:
            rel = fp.relative_to(base_dir.resolve()).as_posix()
            if fp.name in whitelist or rel in whitelist:
                continue
            text = fp.read_text(encoding="utf-8", errors="replace")
            for lineno, raw_line in enumerate(text.splitlines(), start=1):
                stripped = raw_line.strip()
                if not stripped:
                    continue
                if strip_comments and stripped.startswith("#"):
                    continue
                scan_text = strip_inline_comment(raw_line) if strip_comments else raw_line
                m = regex.search(scan_text)
                if m:
                    rule_hits.append(f"[{rid}] {rel}:{lineno} match='{m.group(0)}' | {stripped}")
        hits_by_rule[rid] = rule_hits
        total_hits += len(rule_hits)

    return hits_by_rule, total_hits


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Static blacklist and determinism guard for Godot projects.")
    parser.add_argument("--root", default=".", help="Project root directory to scan.")
    parser.add_argument("--rules", required=True, help="Path to JSON rules file.")
    args = parser.parse_args(argv)

    root_dir = Path(args.root).resolve()
    rules_path = Path(args.rules).resolve()
    if not root_dir.is_dir():
        print(f"STATIC_GUARD_ERR missing_root={root_dir}", file=sys.stderr)
        return 2
    if not rules_path.is_file():
        print(f"STATIC_GUARD_ERR missing_rules={rules_path}", file=sys.stderr)
        return 2

    try:
        cfg = json.loads(rules_path.read_text(encoding="utf-8"))
        hits_by_rule, total_hits = run_rules(root_dir, cfg)
    except (OSError, ValueError, re.error) as exc:
        print(f"STATIC_GUARD_ERR {exc}", file=sys.stderr)
        return 2

    summary = " ".join(f"{rid}={len(hits)}" for rid, hits in hits_by_rule.items())
    if total_hits > 0:
        for hits in hits_by_rule.values():
            for h in hits:
                print(h, file=sys.stderr)
        print(f"STATIC_GUARD_FAIL total={total_hits} {summary}", file=sys.stderr)
        return 1

    print(f"STATIC_GUARD_OK total=0 {summary}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
