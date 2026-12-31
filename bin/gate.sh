#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# godot-headless-gate — Cross-Platform Godot 4 Headless CI Gate (bin/gate.sh)
#
# Prevents silent false-green Godot headless runs, hung processes, architecture
# bloat regressions, and accidental player save overwrites across macOS & Linux.
#
# Usage:
#   bin/gate.sh [--config path/to/gate.config.env] verify [--batch="<cmd>" ...]
#   bin/gate.sh [--config path/to/gate.config.env] budget [--check | <file1> ...]
#   bin/gate.sh [--config path/to/gate.config.env] static
#   bin/gate.sh [--config path/to/gate.config.env] self-check
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_FILE="${GATE_CONFIG:-$GATE_ROOT/gate.config.env}"

# Optional leading --config flag
if [[ "${1:-}" == "--config" ]]; then
	if [[ "$#" -lt 2 ]]; then
		echo "GATE_ERR --config requires a file path" >&2
		exit 2
	fi
	CONFIG_FILE="$2"
	shift 2
elif [[ "${1:-}" == --config=* ]]; then
	CONFIG_FILE="${1#--config=}"
	shift
fi

if [[ -f "$CONFIG_FILE" ]]; then
	# shellcheck disable=SC1090
	source "$CONFIG_FILE"
fi

REPO_ROOT="${REPO_ROOT:-$GATE_ROOT}"
PROJECT_DIR="${PROJECT_DIR:-$REPO_ROOT/example_project}"
STATIC_RULES="${STATIC_RULES:-$GATE_ROOT/rules/static_rules.example.json}"
ARCH_CONFIG_RES="${ARCH_CONFIG_RES:-res://arch_guard.config.json}"
ARCH_BUDGET_SCRIPT="${ARCH_BUDGET_SCRIPT:-res://addons/arch_guard/CheckArchBudget.gd}"
ARCH_BASELINE_SCRIPT="${ARCH_BASELINE_SCRIPT:-res://addons/arch_guard/MakeArchBaseline.gd}"
BASELINE_FILE="${BASELINE_FILE:-$PROJECT_DIR/arch_baseline.json}"
TEST_CMD="${TEST_CMD:-}"
APP_USERDATA_NAME="${APP_USERDATA_NAME:-}"
SAVE_REL_PATH="${SAVE_REL_PATH:-save_game.json}"

TIMEOUT_IMPORT="${TIMEOUT_IMPORT:-90}"
TIMEOUT_BUDGET="${TIMEOUT_BUDGET:-60}"
TIMEOUT_BATCH="${TIMEOUT_BATCH:-180}"
RUNTIME_ERR_RE="${RUNTIME_ERR_RE:-SCRIPT ERROR|Parse Error|Invalid call|Invalid access|Invalid type|Cannot call method|Assertion failed|Failed loading resource}"

TMP_DIR=""
BACKUP_ACTIVE=0
SAVE_EXISTED=0
SHA_BEFORE=""
SAVE_FILE=""

detect_godot_bin() {
	if [[ -n "${GODOT_BIN:-}" && -x "$GODOT_BIN" ]]; then
		echo "$GODOT_BIN"
		return 0
	fi
	local cand
	for cand in godot godot4 /Applications/Godot.app/Contents/MacOS/Godot; do
		if command -v "$cand" >/dev/null 2>&1; then
			command -v "$cand"
			return 0
		elif [[ -x "$cand" ]]; then
			echo "$cand"
			return 0
		fi
	done
	return 1
}

resolve_save_file() {
	if [[ -n "${SAVE_FILE_OVERRIDE:-}" ]]; then
		echo "$SAVE_FILE_OVERRIDE"
		return 0
	fi
	if [[ -z "$APP_USERDATA_NAME" ]]; then
		echo ""
		return 0
	fi
	local os_name
	os_name="$(uname -s)"
	if [[ "$os_name" == "Darwin" ]]; then
		echo "$HOME/Library/Application Support/Godot/app_userdata/$APP_USERDATA_NAME/$SAVE_REL_PATH"
	else
		local xdg="${XDG_DATA_HOME:-$HOME/.local/share}"
		echo "$xdg/godot/app_userdata/$APP_USERDATA_NAME/$SAVE_REL_PATH"
	fi
}

calc_sha256() {
	local target="$1"
	if [[ -z "$target" || ! -f "$target" ]]; then
		echo "ABSENT"
		return 0
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$target" | awk '{print $1}'
	else
		shasum -a 256 "$target" | awk '{print $1}'
	fi
}

# Portable process-group timeout via Python3 (replaces macOS-centric /usr/bin/perl).
run_with_timeout() {
	local secs="$1"
	shift
	python3 - "$secs" "$@" <<'PY'
import os
import signal
import subprocess
import sys
import time

secs = float(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, start_new_session=True)
try:
    rc = proc.wait(timeout=secs)
    sys.exit(rc)
except subprocess.TimeoutExpired:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.wait(timeout=1.0)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        proc.wait()
    print(f"GATE_TIMEOUT seconds={int(secs)}", file=sys.stderr)
    sys.exit(124)
PY
}

restore_backups() {
	if [[ "$BACKUP_ACTIVE" -ne 1 ]]; then
		return 0
	fi
	if [[ -f "$TMP_DIR/arch_baseline.json.bak" && -n "$BASELINE_FILE" ]]; then
		cp "$TMP_DIR/arch_baseline.json.bak" "$BASELINE_FILE"
	fi
	if [[ -n "$SAVE_FILE" ]]; then
		if [[ "$SAVE_EXISTED" -eq 1 && -f "$TMP_DIR/save_game.bak" ]]; then
			mkdir -p "$(dirname "$SAVE_FILE")"
			cp "$TMP_DIR/save_game.bak" "$SAVE_FILE"
		elif [[ "$SAVE_EXISTED" -eq 0 && -f "$SAVE_FILE" ]]; then
			rm -f "$SAVE_FILE"
		fi
	fi
}

cleanup() {
	restore_backups
	if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
		rm -rf "$TMP_DIR"
	fi
}

setup_tmp_dir() {
	TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/godot_gate.XXXXXX")"
	trap cleanup EXIT INT TERM
}

setup_double_backup() {
	setup_tmp_dir
	SAVE_FILE="$(resolve_save_file)"
	if [[ -n "$BASELINE_FILE" && -f "$BASELINE_FILE" ]]; then
		cp "$BASELINE_FILE" "$TMP_DIR/arch_baseline.json.bak"
	fi
	if [[ -n "$SAVE_FILE" && -f "$SAVE_FILE" ]]; then
		SAVE_EXISTED=1
		cp "$SAVE_FILE" "$TMP_DIR/save_game.bak"
	else
		SAVE_EXISTED=0
	fi
	SHA_BEFORE="$(calc_sha256 "$SAVE_FILE")"
	BACKUP_ACTIVE=1
}

restore_and_verify_integrity() {
	restore_backups
	local sha_after
	sha_after="$(calc_sha256 "$SAVE_FILE")"
	local base_ok=1
	if [[ -n "$BASELINE_FILE" && -f "$TMP_DIR/arch_baseline.json.bak" ]]; then
		if ! cmp -s "$TMP_DIR/arch_baseline.json.bak" "$BASELINE_FILE"; then
			base_ok=0
		fi
	fi
	echo "GATE_INTEGRITY baseline_clean=$base_ok save_sha_before=$SHA_BEFORE save_sha_after=$sha_after"
	if [[ "$base_ok" -ne 1 ]]; then
		echo "GATE_ERR baseline_restore_mismatch" >&2
		return 1
	fi
	if [[ "$sha_after" != "$SHA_BEFORE" ]]; then
		echo "GATE_ERR save_sha_mismatch before=$SHA_BEFORE after=$sha_after" >&2
		return 1
	fi
	return 0
}

usage() {
	cat >&2 <<'EOF'
Usage:
  bin/gate.sh [--config <env>] verify [--batch="<shell-cmd>" ...]
  bin/gate.sh [--config <env>] budget [--check | <file1> ...]
  bin/gate.sh [--config <env>] static
  bin/gate.sh [--config <env>] self-check
  bin/gate.sh [--config <env>] run-timeout <seconds> <cmd...>
EOF
}

cmd_static() {
	if [[ ! -f "$STATIC_RULES" ]]; then
		echo "GATE_STATIC_SKIPPED no_rules_file=$STATIC_RULES"
		return 0
	fi
	python3 "$GATE_ROOT/tools/static_guard.py" --root "$PROJECT_DIR" --rules "$STATIC_RULES"
}

cmd_self_check() {
	setup_tmp_dir
	echo "GATE_SELF_CHECK_START gate_root=$GATE_ROOT project_dir=$PROJECT_DIR"
	if ! command -v python3 >/dev/null 2>&1; then
		echo "GATE_ERR missing python3" >&2
		exit 1
	fi
	if [[ ! -d "$PROJECT_DIR" ]]; then
		echo "GATE_ERR missing project_dir=$PROJECT_DIR" >&2
		exit 1
	fi
	cmd_static
	local godot_status="NOT_FOUND"
	if GODOT_BIN="$(detect_godot_bin)"; then
		godot_status="$GODOT_BIN"
	fi
	echo "GATE_SELF_CHECK_OK godot=$godot_status"
}

cmd_budget() {
	if [[ "$#" -eq 0 ]]; then
		echo "GATE_ERR budget requires --check or at least one script path" >&2
		exit 2
	fi
	GODOT_BIN="$(detect_godot_bin)" || { echo "GATE_ERR Godot binary not found (set GODOT_BIN)" >&2; exit 1; }
	setup_tmp_dir

	local extra_arg=""
	if [[ "$#" -eq 1 && "$1" == "--check" ]]; then
		extra_arg="--regress-only"
	else
		local joined=""
		local arg
		for arg in "$@"; do
			if [[ "$arg" == -* ]]; then
				echo "GATE_ERR unsupported budget option: $arg" >&2
				exit 2
			fi
			joined="${joined:+$joined,}$arg"
		done
		extra_arg="--files=$joined"
	fi

	local log="$TMP_DIR/budget.log"
	local rc=0
	set +e
	run_with_timeout "$TIMEOUT_BUDGET" "$GODOT_BIN" --headless --path "$PROJECT_DIR" \
		--script "$ARCH_BUDGET_SCRIPT" -- "--config=$ARCH_CONFIG_RES" "$extra_arg" >"$log" 2>&1
	rc=$?
	set -e
	grep -E "^(ARCH_BUDGET_)|(${RUNTIME_ERR_RE})" "$log" || true
	if [[ "$rc" -ne 0 ]] || grep -qE "ARCH_BUDGET_ERR|ARCH_BUDGET_REGRESSION |${RUNTIME_ERR_RE}" "$log"; then
		tail -n 20 "$log" >&2
		exit $(( rc != 0 ? rc : 1 ))
	fi
}

cmd_verify() {
	local -a batches=()
	while [[ "$#" -gt 0 ]]; do
		case "$1" in
			--batch=*)
				local val="${1#--batch=}"
				if [[ -z "$val" ]]; then
					echo "GATE_ERR empty --batch argument" >&2
					exit 2
				fi
				batches+=("$val")
				;;
			*)
				echo "GATE_ERR unknown verify argument: $1" >&2
				usage
				exit 2
				;;
		esac
		shift
	done

	setup_double_backup

	# 1. Fail-fast static rule check before launching Godot
	if ! cmd_static; then
		restore_and_verify_integrity || true
		echo "GATE_VERIFY_FAIL step=static_guard"
		exit 1
	fi

	GODOT_BIN="$(detect_godot_bin)" || {
		restore_and_verify_integrity || true
		echo "GATE_ERR Godot binary not found (set GODOT_BIN)" >&2
		exit 1
	}

	# 2. Headless --import with false-green error scan
	local import_log="$TMP_DIR/import.log"
	local import_rc=0
	set +e
	run_with_timeout "$TIMEOUT_IMPORT" "$GODOT_BIN" --headless --path "$PROJECT_DIR" --import >"$import_log" 2>&1
	import_rc=$?
	set -e
	local import_errs=""
	import_errs="$(grep -E "${RUNTIME_ERR_RE}" "$import_log" || true)"
	echo "GATE_IMPORT rc=$import_rc err_hits=$(printf '%s' "$import_errs" | grep -c . || true)"
	if [[ "$import_rc" -ne 0 || -n "$import_errs" ]]; then
		tail -n 25 "$import_log" >&2
		restore_and_verify_integrity || true
		echo "GATE_VERIFY_FAIL step=import rc=$import_rc"
		exit $(( import_rc != 0 ? import_rc : 1 ))
	fi

	# 3. Read-only architecture ratchet preflight (if baseline exists)
	if [[ -n "$BASELINE_FILE" && -f "$BASELINE_FILE" ]]; then
		local pre_log="$TMP_DIR/arch_preflight.log"
		local pre_rc=0
		set +e
		run_with_timeout "$TIMEOUT_BUDGET" "$GODOT_BIN" --headless --path "$PROJECT_DIR" \
			--script "$ARCH_BUDGET_SCRIPT" -- "--config=$ARCH_CONFIG_RES" --regress-only >"$pre_log" 2>&1
		pre_rc=$?
		set -e
		grep -E "^(ARCH_BUDGET_)|(${RUNTIME_ERR_RE})" "$pre_log" || true
		if [[ "$pre_rc" -ne 0 ]] || grep -qE "ARCH_BUDGET_ERR|ARCH_BUDGET_REGRESSION |${RUNTIME_ERR_RE}" "$pre_log"; then
			tail -n 20 "$pre_log" >&2
			restore_and_verify_integrity || true
			echo "GATE_VERIFY_FAIL step=arch_preflight rc=$pre_rc"
			exit $(( pre_rc != 0 ? pre_rc : 1 ))
		fi
	fi

	# 4. Run test batches (or default TEST_CMD)
	if [[ "${#batches[@]}" -eq 0 && -n "$TEST_CMD" ]]; then
		batches+=("$TEST_CMD")
	fi

	local total_batches="${#batches[@]}"
	local passed_batches=0
	local failed_batches=0
	local -a summary_lines=()
	local bi=0
	while [[ "$bi" -lt "$total_batches" ]]; do
		local b_num=$((bi + 1))
		local b_cmd="${batches[$bi]}"
		local b_log="$TMP_DIR/batch_${b_num}.log"
		local b_rc=0
		local b_t0 b_t1 b_elapsed
		echo "GATE_BATCH_START idx=${b_num}/${total_batches} cmd=${b_cmd}"
		b_t0="$(date +%s)"
		set +e
		GODOT_BIN="$GODOT_BIN" PROJECT_DIR="$PROJECT_DIR" \
			run_with_timeout "$TIMEOUT_BATCH" bash -c "$b_cmd" >"$b_log" 2>&1
		b_rc=$?
		set -e
		b_t1="$(date +%s)"
		b_elapsed="$((b_t1 - b_t0))"

		local b_status="OK"
		if [[ "$b_rc" -eq 124 ]]; then
			b_status="TIMEOUT"
		elif [[ "$b_rc" -ne 0 ]] || grep -qE "${RUNTIME_ERR_RE}|\[FAIL\]" "$b_log"; then
			b_status="FAIL"
		fi
		grep -E "^(\[PASS\]|\[FAIL\]|GATE_TIMEOUT|TEST_SUMMARY|ARCH_GUARD_)|(${RUNTIME_ERR_RE})" "$b_log" || true
		if [[ "$b_status" == "OK" ]]; then
			passed_batches=$((passed_batches + 1))
		else
			failed_batches=$((failed_batches + 1))
			tail -n 25 "$b_log" >&2
		fi
		echo "GATE_BATCH_END idx=${b_num}/${total_batches} status=${b_status} rc=${b_rc} elapsed=${b_elapsed}s"
		summary_lines+=("  [${b_num}/${total_batches}] $(printf '%-7s' "$b_status") $(printf '%3ss' "$b_elapsed")  ${b_cmd}")
		bi=$((bi + 1))
	done

	# 5. Monotonic baseline ratchet check (no --remeasure)
	local arch_ok=1
	if [[ -n "$BASELINE_FILE" && -f "$BASELINE_FILE" ]]; then
		local arch_log="$TMP_DIR/arch_ratchet.log"
		local arch_rc=0
		set +e
		run_with_timeout "$TIMEOUT_BUDGET" "$GODOT_BIN" --headless --path "$PROJECT_DIR" \
			--script "$ARCH_BASELINE_SCRIPT" -- "--config=$ARCH_CONFIG_RES" >"$arch_log" 2>&1
		arch_rc=$?
		set -e
		grep -E "(ARCH_BASELINE_|MakeArchBaseline REJECTED|${RUNTIME_ERR_RE})" "$arch_log" || true
		if [[ "$arch_rc" -ne 0 ]] || grep -qE "MakeArchBaseline REJECTED|${RUNTIME_ERR_RE}" "$arch_log"; then
			tail -n 20 "$arch_log" >&2
			arch_ok=0
		fi
	fi

	# 6. Restore double backup and verify SHA-256 integrity
	local integrity_ok=1
	if ! restore_and_verify_integrity; then
		integrity_ok=0
	fi

	if [[ "$total_batches" -gt 0 ]]; then
		echo "GATE_BATCH_SUMMARY total=${total_batches} passed=${passed_batches} failed=${failed_batches}"
		local sline
		for sline in "${summary_lines[@]}"; do
			echo "$sline"
		done
	fi

	if [[ "$failed_batches" -ne 0 || "$arch_ok" -ne 1 || "$integrity_ok" -ne 1 ]]; then
		echo "GATE_VERIFY_FAIL failed_batches=${failed_batches} arch_ok=${arch_ok} integrity_ok=${integrity_ok}"
		exit 1
	fi
	echo "GATE_VERIFY_OK batches=${total_batches}"
}

if [[ "$#" -lt 1 ]]; then
	usage
	exit 2
fi

SUBCMD="$1"
shift
case "$SUBCMD" in
	verify) cmd_verify "$@" ;;
	budget) cmd_budget "$@" ;;
	static) cmd_static ;;
	self-check) cmd_self_check ;;
	run-timeout)
		if [[ "$#" -lt 2 ]]; then
			echo "GATE_ERR run-timeout requires <seconds> <cmd...>" >&2
			exit 2
		fi
		run_with_timeout "$@"
		;;
	*)
		echo "GATE_ERR unknown subcommand: $SUBCMD" >&2
		usage
		exit 2
		;;
esac
