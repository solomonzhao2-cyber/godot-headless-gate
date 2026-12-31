extends SceneTree

# ============================================================================
# Read-Only Architecture Budget Checker (CheckArchBudget.gd)
# Usage:
#   godot --headless --path <project> --script res://addons/arch_guard/CheckArchBudget.gd -- --regress-only
#   godot --headless --path <project> --script res://addons/arch_guard/CheckArchBudget.gd -- --files=scripts/a.gd,scripts/b.gd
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


func _normalize_rel_path(raw: String) -> String:
	var s: String = raw.strip_edges().replace("\\", "/")
	while s.begins_with("./"):
		s = s.trim_prefix("./")
	if s.begins_with("res://"):
		return s.trim_prefix("res://")
	var proj_root: String = ProjectSettings.globalize_path("res://").replace("\\", "/")
	if not proj_root.ends_with("/"):
		proj_root += "/"
	if s.begins_with(proj_root):
		return s.trim_prefix(proj_root)
	var proj_name: String = proj_root.trim_suffix("/").get_file()
	var marker: String = "/" + proj_name + "/"
	var idx: int = s.find(marker)
	if idx >= 0:
		return s.substr(idx + marker.length())
	if s.begins_with(proj_name + "/"):
		return s.trim_prefix(proj_name + "/")
	return s


func _parse_args(args: Array[String]) -> Dictionary:
	var config_path: String = ArchGuardScript.DEFAULT_CONFIG_PATH
	var found_flag: bool = false
	var regress_only: bool = false
	var files: Array[String] = []
	for a in args:
		if a == "--regress-only":
			regress_only = true
		elif a.begins_with("--config="):
			config_path = a.trim_prefix("--config=").strip_edges()
		elif a.begins_with("--files="):
			found_flag = true
			for item in a.trim_prefix("--files=").split(","):
				var norm: String = _normalize_rel_path(item)
				if norm != "" and not files.has(norm):
					files.append(norm)
	if found_flag and files.is_empty():
		return {"ok": false, "err": "empty_files_arg"}
	if not regress_only and not found_flag:
		return {"ok": false, "err": "missing_files_or_regress_only"}
	return {"ok": true, "config_path": config_path, "files": files, "regress_only": regress_only}


func _sum_dict_vals(d: Dictionary) -> int:
	var total: int = 0
	for k in d.keys():
		total += int(d[k])
	return total


func _format_top_funcs(src_text: String, limit: int = 3) -> String:
	var fns: Dictionary = ArchGuardScript.extract_functions(src_text)
	if fns.is_empty():
		return "none"
	var items: Array[Dictionary] = []
	for fn_name in fns.keys():
		items.append({"name": str(fn_name), "lines": int(fns[fn_name])})
	items.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var la: int = int(a["lines"])
		var lb: int = int(b["lines"])
		if la != lb:
			return la > lb
		return str(a["name"]) < str(b["name"])
	)
	var parts: Array[String] = []
	for i in range(mini(limit, items.size())):
		parts.append("%s(%d)" % [str(items[i]["name"]), int(items[i]["lines"])])
	return ",".join(parts)


func _format_file_line(rel: String, src_text: String, base_files_over: Dictionary, cfg: Dictionary) -> String:
	var eff_lines: int = ArchGuardScript.count_effective_lines(src_text)
	var top_str: String = _format_top_funcs(src_text, 3)
	if ArchGuardScript.is_data_table_file(rel, cfg):
		return "ARCH_BUDGET_FILE path=%s lines=%d cap=data_table slack=data_table top_funcs=%s" % [rel, eff_lines, top_str]
	if base_files_over.has(rel):
		var base_v: int = int(base_files_over[rel])
		var cap: int = base_v + int(cfg.get("file_baseline_slack", 0))
		return "ARCH_BUDGET_FILE path=%s lines=%d base=%d delta=%+d cap=%d slack=%d top_funcs=%s" % [
			rel, eff_lines, base_v, eff_lines - base_v, cap, cap - eff_lines, top_str
		]
	var cap_std: int = int(cfg.get("file_line_cap", 600))
	return "ARCH_BUDGET_FILE path=%s lines=%d cap=%d slack=%d top_funcs=%s" % [
		rel, eff_lines, cap_std, cap_std - eff_lines, top_str
	]


func _initialize() -> void:
	var parsed: Dictionary = _parse_args(_collect_all_args())
	if not bool(parsed.get("ok", false)):
		printerr("ARCH_BUDGET_ERR reason=%s" % str(parsed.get("err", "invalid_args")))
		quit(1)
		return
	var cfg: Dictionary = ArchGuardScript.load_config(str(parsed["config_path"]))
	var base_path: String = str(cfg.get("baseline_path", "res://arch_baseline.json"))
	if not FileAccess.file_exists(base_path):
		printerr("ARCH_BUDGET_ERR missing_baseline=%s" % base_path)
		quit(1)
		return
	var base_parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(base_path))
	if typeof(base_parsed) != TYPE_DICTIONARY:
		printerr("ARCH_BUDGET_ERR invalid_baseline=%s" % base_path)
		quit(1)
		return
	var base_dict: Dictionary = base_parsed as Dictionary
	var sources: Dictionary = ArchGuardScript.collect_project_sources(cfg)
	var targets: Array[String] = []
	targets.assign(parsed["files"])
	for rel in targets:
		if not sources.has(rel):
			printerr("ARCH_BUDGET_ERR missing=%s" % rel)
			quit(1)
			return

	var cur: Dictionary = ArchGuardScript.build_baseline(sources, cfg)
	print("ARCH_BUDGET_SUMMARY files=%d/%d funcs=%d/%d priv=%d/%d calls=%d/%d ui_writes=%d/%d" % [
		(cur["files_over_cap"] as Dictionary).size(), (base_dict.get("files_over_cap", {}) as Dictionary).size(),
		(cur["functions_over_cap"] as Dictionary).size(), (base_dict.get("functions_over_cap", {}) as Dictionary).size(),
		_sum_dict_vals(cur["private_access"] as Dictionary), _sum_dict_vals(base_dict.get("private_access", {}) as Dictionary),
		(cur["subsystem_calls"] as Array).size(), (base_dict.get("subsystem_calls", []) as Array).size(),
		_sum_dict_vals(cur["ui_singleton_writes"] as Dictionary), _sum_dict_vals(base_dict.get("ui_singleton_writes", {}) as Dictionary),
	])
	var base_files_over: Dictionary = base_dict.get("files_over_cap", {}) as Dictionary
	for rel in targets:
		print(_format_file_line(rel, str(sources[rel]), base_files_over, cfg))

	var file_slack: int = int(cfg.get("file_baseline_slack", 0))
	var func_slack: int = int(cfg.get("func_baseline_slack", 0))
	var regs: Array[String] = ArchGuardScript.find_baseline_regressions(base_dict, cur, {}, file_slack, func_slack)
	var eval_res: Dictionary = ArchGuardScript.evaluate(sources, base_dict, cfg)
	for err_key in ["alias_errs", "protected_errs", "import_errs"]:
		for e in (eval_res[err_key] as Array):
			regs.append("%s: %s" % [err_key, str(e)])
	for r in regs:
		print("ARCH_BUDGET_REGRESSION %s" % str(r))
	print("ARCH_BUDGET_REGRESSIONS count=%d" % regs.size())
	quit(0 if regs.is_empty() else 1)
