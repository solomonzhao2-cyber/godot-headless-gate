extends SceneTree

# ============================================================================
# Monotonic Ratchet Baseline Generator (MakeArchBaseline.gd)
# Usage:
#   godot --headless --path <project> --script res://addons/arch_guard/MakeArchBaseline.gd
#   godot --headless --path <project> --script res://addons/arch_guard/MakeArchBaseline.gd -- --moved=old.gd::fn->new.gd::fn
#   godot --headless --path <project> --script res://addons/arch_guard/MakeArchBaseline.gd -- --remeasure
#
# Refuses to write if any tracked debt metric increased unless `--remeasure`
# is passed explicitly for an intentional rule change.
# ============================================================================

const ArchGuardScript := preload("res://addons/arch_guard/ArchGuard.gd")


func _collect_all_args() -> Array[String]:
	var seen: Dictionary = {}
	var out: Array[String] = []
	for arr in [OS.get_cmdline_user_args(), OS.get_cmdline_args()]:
		for a in arr:
			var s: String = str(a)
			if not seen.has(s):
				seen[s] = true
				out.append(s)
	return out


func _initialize() -> void:
	var args: Array[String] = _collect_all_args()
	var config_path: String = ArchGuardScript.DEFAULT_CONFIG_PATH
	var allow_remeasure: bool = false
	var moved_specs: Array[String] = []
	for a in args:
		if a == "--remeasure":
			allow_remeasure = true
		elif a.begins_with("--config="):
			config_path = a.trim_prefix("--config=").strip_edges()
		elif a.begins_with("--moved="):
			moved_specs.append(a.trim_prefix("--moved="))

	var moved_parsed: Dictionary = ArchGuardScript.parse_moved_args(moved_specs)
	if not bool(moved_parsed.get("ok", false)):
		for e in (moved_parsed.get("errors", []) as Array):
			printerr("[MakeArchBaseline REJECTED] %s" % str(e))
		quit(1)
		return

	var cfg: Dictionary = ArchGuardScript.load_config(config_path)
	var out_path: String = str(cfg.get("baseline_path", "res://arch_baseline.json"))
	var sources: Dictionary = ArchGuardScript.collect_project_sources(cfg)
	var baseline: Dictionary = ArchGuardScript.build_baseline(sources, cfg)
	var moved_map: Dictionary = moved_parsed["map"]
	var res: Dictionary = ArchGuardScript.try_write_baseline(out_path, baseline, allow_remeasure, Callable(), moved_map)
	if not bool(res.get("ok", false)):
		var regs: Array = res.get("regressions", [])
		for r in regs:
			printerr("[MakeArchBaseline REJECTED] %s" % str(r))
		printerr("ARCH_BASELINE_REJECTED regressions=%d (baseline must not grow)" % regs.size())
		quit(1)
		return

	var files_over: Dictionary = baseline["files_over_cap"]
	var funcs_over: Dictionary = baseline["functions_over_cap"]
	var priv_over: Dictionary = baseline["private_access"]
	var calls: Array = baseline["subsystem_calls"]
	var ui_writes: Dictionary = baseline["ui_singleton_writes"]
	var ui_total: int = 0
	for k in ui_writes.keys():
		ui_total += int(ui_writes[k])
	var priv_total: int = 0
	for k in priv_over.keys():
		priv_total += int(priv_over[k])
	print("ARCH_BASELINE_WRITTEN files=%d funcs=%d priv_files=%d priv_total=%d calls=%d ui_files=%d ui_writes=%d moved=%d remeasure=%s" % [
		files_over.size(), funcs_over.size(), priv_over.size(), priv_total, calls.size(),
		ui_writes.size(), ui_total, moved_map.size(), str(allow_remeasure)
	])
	quit(0)
