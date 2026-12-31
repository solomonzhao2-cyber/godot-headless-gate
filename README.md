# godot-headless-gate

**Cross-platform headless CI gate, monotonic architecture ratchet guard, static determinism scanner, and `lsof`/`/proc`-safe sandbox manager for Godot 4 + AI-assisted game engineering.**

Extracted from an **AI-assisted Godot 4 3D RPG** governed by **197 registered headless regression suites**, built specifically to prevent silent script errors, hung headless runners, AI-accelerated code bloat, and broken architectural boundaries.

---

## Why This Exists (4 Pain Points Solved)

| Pain Point in Godot 4 + AI Coding | How `godot-headless-gate` Stops It |
|---|---|
| **Silent False-Green Exits**: `godot --headless` frequently exits `0` even when logs contain `SCRIPT ERROR`, `Parse Error`, or `Failed loading resource`. | `bin/gate.sh` fails on any runtime/parse error signature in `--import` or test batch output, regardless of exit code. |
| **Hung Headless Processes**: A forgotten `quit()` or infinite loop hangs CI forever. | Portable Python3 process-group timeout (`start_new_session=True` + `os.killpg`, zero Perl dependency) cleanly terminates the entire process tree and returns `124`. |
| **AI Code Bloat & Layer Erosion**: Agents turn scripts into 1,500-line God-files, call `_private` methods across modules, or mutate core singletons from UI. | `ArchGuard.gd` + `CheckArchBudget.gd` + `MakeArchBaseline.gd` enforce 600/60 effective-statement caps and a **monotonic ratchet baseline** (`arch_baseline.json`) that can shrink but never grow. |
| **Accidental `rm -rf` / Lost Logs / Clobbered Saves**: Running tests overwrites real player saves or wipes unarchived debug logs. | `bin/gate.sh` snapshots & SHA-256 verifies saves/baselines; `tools/sandbox_ctl.py` blocks deletion while live processes hold handles (`/proc` on Linux, `lsof` on macOS) and auto-archives unversioned files via `git hash-object` before atomic deletion. |

---

## Architecture Flow

```mermaid
flowchart LR
    A["1. static_guard.py\nJSON regex rules + comment strip"] --> B["2. godot --headless --import\nFalse-green error scan"]
    B --> C["3. CheckArchBudget.gd\nRead-only ratchet preflight"]
    C --> D["4. Test Batches (--batch=)\nPer-batch timeout + error scan"]
    D --> E["5. MakeArchBaseline.gd\nMonotonic zero-regression check"]
    E --> F["6. Restore & SHA-256 Verify\nBaseline + local save intact"]
```

---

## Repository Layout

```text
godot-headless-gate/
├── bin/gate.sh                                # Cross-platform (macOS + Linux) gate runner
├── tools/
│   ├── static_guard.py                        # Config-driven static blacklist / RNG guard
│   └── sandbox_ctl.py                         # Process-checked, git-diff archiving sandbox CLI
├── rules/static_rules.example.json            # Sample deterministic RNG & dead-switch rules
├── gate.config.env.example                    # Config template for your Godot project
├── example_project/                           # Minimal runnable Godot 4.3+ demo project
│   ├── addons/arch_guard/
│   │   ├── ArchGuard.gd                       # Configurable architecture metric & ratchet engine
│   │   ├── CheckArchBudget.gd                 # Fast read-only budget & regression inspector
│   │   ├── MakeArchBaseline.gd                # Monotonic baseline writer with --moved support
│   │   └── ArchGuardSelfTest.gd               # Self-contained unit test suite for ArchGuard
│   ├── arch_guard.config.json
│   └── arch_baseline.json
├── docs/MULTI_AGENT_QA_PROTOCOL.md            # Multi-agent blind-review & 3-tier gate playbook
├── tests/                                     # Zero-Godot Python unittest suite (runs on CI)
└── .github/workflows/ci.yml                   # Ubuntu + macOS GitHub Actions workflow
```

---

## Quick Start

### 1. Run the zero-Godot verification suite (macOS / Linux)

```bash
bash -n bin/gate.sh
python3 -m unittest discover -s tests -v
bash bin/gate.sh self-check
```

### 2. Run full headless verification against `example_project` (requires Godot 4.3+)

```bash
cp gate.config.env.example gate.config.env
bash bin/gate.sh verify \
  --batch='"$GODOT_BIN" --headless --path "$PROJECT_DIR" --script res://addons/arch_guard/ArchGuardSelfTest.gd' \
  --batch='"$GODOT_BIN" --headless --path "$PROJECT_DIR" --script res://scripts/tools/TestRunner.gd'
```

### 3. Check architecture slack for modified files

```bash
bash bin/gate.sh budget scripts/core/AppState.gd scripts/ui/ShopPanel.gd
bash bin/gate.sh budget --check
```

### 4. Use the safe test sandbox

```bash
BOX=$(python3 tools/sandbox_ctl.py new feature_check)
python3 tools/sandbox_ctl.py list
python3 tools/sandbox_ctl.py clean "$BOX"
python3 tools/sandbox_ctl.py gc
```

`tools/sandbox_ctl.py` is configured via environment variables (defaults target the repo's `example_project`):

| Variable | Default | Purpose |
|---|---|---|
| `SANDBOX_ROOT` | `<tempdir>/godot_gate_sandboxes` | Root directory where disposable sandbox folders are created and checked |
| `SANDBOX_REPO` | Repository root | Git repository used for working-tree & `git hash-object` blob deduplication |
| `SANDBOX_PROJECT_DIR` | `example_project` | Subdirectory inside `SANDBOX_REPO` compared during `clean` / `gc` archiving |
| `SANDBOX_ARCHIVE_DIR` | `<repo>/.sandbox_archives` | Output directory for `.tar.gz` archives of unversioned/modified files |
| `SANDBOX_TTL_DAYS` | `3` | Expiration threshold (days) used by `sandbox_ctl.py gc` |

---

## Adapting to Your Godot 4 Project

1. Copy `example_project/addons/arch_guard/` into your project's `addons/arch_guard/`.
2. Copy `example_project/arch_guard.config.json` to your project root and customize `singleton_names`, `known_subsystems`, `protected_fields`, and `forbidden_imports`.
3. Generate your initial baseline once:
   ```bash
   godot --headless --path <your_project> --script res://addons/arch_guard/MakeArchBaseline.gd -- --remeasure
   ```
4. Copy `gate.config.env.example` to `gate.config.env`, point `PROJECT_DIR` to your project, and run `bin/gate.sh verify`.

## License

MIT — see [LICENSE](LICENSE).
