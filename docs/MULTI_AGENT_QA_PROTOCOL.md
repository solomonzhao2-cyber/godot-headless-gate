# Multi-Agent Blind-Review & Independent Verification Protocol

This protocol is distilled from governing an **AI-assisted Godot 4 3D RPG** across **197 registered headless suites** without architectural collapse or silent regressions.

---

## Core Principle: Separate Planning, Execution, and Verification

AI coding agents degrade when one long-running session writes specs, edits 40 files, writes tests that match its own bugs, and grades its own homework. Split the loop into three strict roles:

1. **Planner / Reviewer Session (Read-Only on Production Code)**
   - Audits existing code, defines module boundaries & forbidden touches in a short plan (`PLAN.md`), and writes explicit "player-visible failure criteria."
   - Never shares its rationalizations with the blind reviewer.
2. **Implementation Session (One Commit = One Clean Session)**
   - Works strictly inside the approved boundaries.
   - Must reproduce every bug with a **red test before fixing**, then pass the **identical test after fixing** (no moving goalposts without re-running red on unpatched code).
   - Runs `bin/gate.sh verify` before committing.
3. **Independent Verification (Isolated Copy)**
   - Clones the repo into a disposable sandbox (`sandbox_ctl.py new <tag>`), sets an isolated `HOME` so real player saves are untouched, and runs an **independently written probe** covering edge cases omitted from the implementation tests.

---

## Three-Tier Gate Policy (Keep Iteration Under 40 Seconds)

Running a full 20-minute suite on every micro-edit wastes agent context and developer time. Classify gates into three tiers:

| Tier | Trigger | Command Pattern | Target Budget |
|---|---|---|---|
| **Commit Gate (Default)** | 90% of incremental commits | `bin/gate.sh static` + `budget --check` + targeted `--batch` for touched modules + smoke | `< 45s` |
| **Milestone Gate** | End of feature slice | Single `bin/gate.sh verify` with 2–3 `--batch=` groups (one `--import` + preflight shared across all batches) | `1–3 min` |
| **Full Regression** | Whitelisted only: (1) save schema bump, (2) major dead-code purge, (3) pre-playtest freeze | Full batch matrix | `5–15 min` |

---

## Five Hard Rules That Prevent AI Code Rot

1. **Ratchet Architecture Baselines (`ArchGuard`)**: New files cap at `600` effective statements and functions at `60`. Legacy entries default to `0` slack (strict monotonic ratchet across both `budget` and `verify`): debt may shrink, never grow without an explicit `--remeasure`. Setting non-zero `*_baseline_slack` in config loosens only read-only `CheckArchBudget` / `evaluate`, while `MakeArchBaseline.gd` (`verify` Step 5) intentionally enforces strict `0`-slack monotonicity.
2. **Catch False-Green Exits (`gate.sh`)**: Never trust Godot's exit code alone. Fail whenever stdout/stderr contains `SCRIPT ERROR`, `Parse Error`, `Failed loading resource`, or `[FAIL]`.
3. **Ban Global RNG in Deterministic Core (`static_guard.py`)**: Enforce seeded RNG in simulation/combat directories so replay hashes remain bit-identical across refactors.
4. **Never Delete Unchecked Directories (`sandbox_ctl.py`)**: Replace raw `rm -rf` with a process-checked, git-diff-archiving sandbox cleaner so logs and ad-hoc probes are never lost.
5. **Kill Hung Headless Processes by Process Group**: Wrap every headless Godot command with a process-group timeout (`start_new_session=True` + `os.killpg`) so broken test scenes never hang CI indefinitely.
