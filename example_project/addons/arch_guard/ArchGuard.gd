class_name ArchGuard
extends RefCounted

# ============================================================================
# Architecture Ratchet Guard (ArchGuard.gd)
# Static architecture boundary & code-budget checker for Godot 4 projects.
#
# Counts effective statements (ignoring blank lines and `#` comments, splitting
# `;`-separated statements outside strings/comments) and enforces:
#   1. File & function line caps (new code <= cap; legacy debt <= baseline + slack)
#   2. Monotonic ratchet baselines (debt can shrink, never grow without --remeasure)
#   3. Cross-object `_private` member access bans
#   4. Unidirectional dependency: UI/scene layers cannot mutate core singletons
#   5. Sibling subsystem isolation (no direct calls or local variable aliases)
#   6. Configurable `protected_fields` single-writer guard & `forbidden_imports`
# ============================================================================

const DEFAULT_CONFIG_PATH: String = "res://arch_guard.config.json"


static func default_config() -> Dictionary:
	return {
		"baseline_path": "res://arch_baseline.json",
		"scan_dirs": ["res://scripts", "res://config"],
		"file_line_cap": 600,
		"file_baseline_slack": 0,
		"func_line_cap": 60,
		"func_baseline_slack": 0,
		"data_table_prefixes": ["scripts/data/"],
		"data_table_exact": ["config/Balance.gd"],
		"data_table_suffixes": ["Data.gd"],
		"tools_prefixes": ["scripts/tools/", "addons/arch_guard/"],
		"systems_prefix": "scripts/systems/",
		"singleton_file": "scripts/core/AppState.gd",
		"singleton_names": ["AppState", "app_state"],
		"known_subsystems": ["inventory", "economy", "quests"],
		"protected_fields": [],
		"forbidden_imports": [],
	}


static func load_config(config_path: String = DEFAULT_CONFIG_PATH) -> Dictionary:
	var cfg: Dictionary = default_config()
	if config_path == "" or not FileAccess.file_exists(config_path):
		return cfg
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(config_path))
	if typeof(parsed) != TYPE_DICTIONARY:
		return cfg
	for k in (parsed as Dictionary).keys():
		cfg[k] = (parsed as Dictionary)[k]
	return cfg


static func collect_project_sources(cfg: Dictionary = {}) -> Dictionary:
	var eff_cfg: Dictionary = default_config() if cfg.is_empty() else cfg
	var paths: Array[String] = []
	for dir_v in (eff_cfg.get("scan_dirs", ["res://scripts"]) as Array):
		_walk_gd_files(str(dir_v), paths)
	paths.sort()
	var sources: Dictionary = {}
	for res_p in paths:
		sources[res_p.trim_prefix("res://")] = FileAccess.get_file_as_string(res_p)
	return sources


static func _walk_gd_files(dir_path: String, out: Array[String]) -> void:
	var d := DirAccess.open(dir_path)
	if d == null:
		return
	d.list_dir_begin()
	var fn: String = d.get_next()
	while fn != "":
		if not fn.begins_with("."):
			var full: String = dir_path.path_join(fn)
			if d.current_is_dir():
				_walk_gd_files(full, out)
			elif fn.ends_with(".gd"):
				out.append(full)
		fn = d.get_next()
	d.list_dir_end()


static func is_effective_line(line: String) -> bool:
	var s: String = line.strip_edges()
	return s != "" and not s.begins_with("#")


# Strips single/double/triple-quoted string literals and `#` comments.
# When `keep_strings` is false, string payloads are collapsed to `_` placeholders.
static func _strip_strings_and_comment(line: String, state: Dictionary, keep_strings: bool = false) -> String:
	var in_triple: String = str(state.get("in_triple", ""))
	var in_single: String = ""
	var out: String = ""
	var i: int = 0
	var n: int = line.length()
	while i < n:
		if in_triple != "":
			if i + 3 <= n and line.substr(i, 3) == in_triple:
				out += in_triple if keep_strings else "_"
				in_triple = ""
				i += 3
			else:
				if keep_strings:
					out += line[i]
				i += 1
		elif in_single != "":
			var ch_q: String = line[i]
			if ch_q == "\\":
				if keep_strings:
					out += line.substr(i, mini(2, n - i))
				i += 2
			elif ch_q == in_single:
				out += ch_q if keep_strings else "_"
				in_single = ""
				i += 1
			else:
				if keep_strings:
					out += ch_q
				i += 1
		else:
			if i + 3 <= n and (line.substr(i, 3) == "\"\"\"" or line.substr(i, 3) == "'''"):
				in_triple = line.substr(i, 3)
				out += in_triple if keep_strings else "_"
				i += 3
			elif line[i] == "\"" or line[i] == "'":
				in_single = line[i]
				if keep_strings:
					out += line[i]
				i += 1
			elif line[i] == "#":
				break
			else:
				out += line[i]
				i += 1
	state["in_triple"] = in_triple
	return out


static func count_line_statements(line: String, state: Dictionary = {}) -> int:
	var ln: String = line.trim_suffix("\r")
	var started_in_triple: bool = str(state.get("in_triple", "")) != ""
	var eff: bool = is_effective_line(ln)
	var cleaned: String = _strip_strings_and_comment(ln, state)
	var ended_in_triple: bool = str(state.get("in_triple", "")) != ""
	if not started_in_triple and not eff:
		return 0
	if started_in_triple and ended_in_triple:
		return 1 if eff else 0
	var non_empty: int = 0
	for part in cleaned.split(";"):
		if part.strip_edges() != "":
			non_empty += 1
	return maxi(1, non_empty) if (cleaned.strip_edges() != "" or eff) else 0


static func count_effective_lines(text: String) -> int:
	var cnt: int = 0
	var state: Dictionary = {"in_triple": ""}
	for ln in text.split("\n"):
		cnt += count_line_statements(ln, state)
	return cnt


static func _starts_with_any(s: String, prefixes: Array) -> bool:
	for p in prefixes:
		if s.begins_with(str(p)):
			return true
	return false


static func _ends_with_any(s: String, suffixes: Array) -> bool:
	for sf in suffixes:
		if s.ends_with(str(sf)):
			return true
	return false


static func is_data_table_file(rel_path: String, cfg: Dictionary) -> bool:
	if _starts_with_any(rel_path, cfg.get("data_table_prefixes", []) as Array):
		return true
	for exact in (cfg.get("data_table_exact", []) as Array):
		if rel_path == str(exact):
			return true
	return _ends_with_any(rel_path, cfg.get("data_table_suffixes", []) as Array)


static func is_tools_file(rel_path: String, cfg: Dictionary) -> bool:
	return _starts_with_any(rel_path, cfg.get("tools_prefixes", []) as Array)


static func is_ui_or_scene_file(rel_path: String, cfg: Dictionary) -> bool:
	if not rel_path.begins_with("scripts/"):
		return false
	var sys_prefix: String = str(cfg.get("systems_prefix", "scripts/systems/"))
	if rel_path.begins_with(sys_prefix) or is_data_table_file(rel_path, cfg) or is_tools_file(rel_path, cfg):
		return false
	if rel_path == str(cfg.get("singleton_file", "")):
		return false
	return true


static func extract_functions(text: String) -> Dictionary:
	var re_start := RegEx.new()
	re_start.compile("^(?:static\\s+)?func\\s+([A-Za-z_]\\w*)\\s*\\(")
	var re_end := RegEx.new()
	re_end.compile("^(?:func|static\\s+func|var|const|class|signal)\\b")
	var funcs: Dictionary = {}
	var cur_name: String = ""
	var cur_cnt: int = 0
	var state: Dictionary = {"in_triple": ""}
	for raw_ln in text.split("\n"):
		var ln: String = raw_ln.trim_suffix("\r")
		var started_in_triple: bool = str(state.get("in_triple", "")) != ""
		var stmt_cnt: int = count_line_statements(ln, state)
		if not started_in_triple:
			var m_start: RegExMatch = re_start.search(ln)
			if m_start != null:
				if cur_name != "":
					funcs[cur_name] = cur_cnt
				cur_name = m_start.get_string(1)
				cur_cnt = maxi(1, stmt_cnt)
				continue
		if cur_name != "":
			if not started_in_triple and re_end.search(ln) != null:
				funcs[cur_name] = cur_cnt
				cur_name = ""
				cur_cnt = 0
			else:
				cur_cnt += stmt_cnt
	if cur_name != "":
		funcs[cur_name] = cur_cnt
	return funcs


static func _resolve_subsystems(sources: Dictionary, cfg: Dictionary) -> Dictionary:
	var subs: Dictionary = {}
	for s in (cfg.get("known_subsystems", []) as Array):
		subs[str(s)] = true
	var sfile: String = str(cfg.get("singleton_file", ""))
	if sfile != "" and sources.has(sfile):
		var re_sub := RegEx.new()
		re_sub.compile("^var\\s+([A-Za-z_]\\w*)\\s*:\\s*([A-Z]\\w*)\\s*$")
		var native_skip: Array[String] = ["String", "Dictionary", "Array", "Vector2", "Vector3", "Node", "Color"]
		for raw_ln in str(sources[sfile]).split("\n"):
			var m: RegExMatch = re_sub.search(raw_ln.trim_suffix("\r"))
			if m != null and not (m.get_string(2) in native_skip):
				subs[m.get_string(1)] = true
	return subs


static func _owner_subsystem(rel_path: String, subs: Dictionary) -> String:
	var stem: String = rel_path.get_file().get_basename()
	if subs.has(stem):
		return stem
	for s in subs.keys():
		if stem.begins_with(str(s) + "_"):
			return str(s)
	var dir_nm: String = rel_path.get_base_dir().get_file()
	return dir_nm if subs.has(dir_nm) else stem


static func _compile_scan_regexes(cfg: Dictionary) -> Dictionary:
	var s_names: Array = cfg.get("singleton_names", ["AppState"]) as Array
	var escaped_names: PackedStringArray = PackedStringArray()
	for sn in s_names:
		var t: String = str(sn).strip_edges()
		if t != "":
			escaped_names.append(t)
	var s_alt: String = "|".join(escaped_names) if not escaped_names.is_empty() else "AppState"

	var re_sub_call := RegEx.new()
	re_sub_call.compile("\\b(?:" + s_alt + ")\\.([A-Za-z_]\\w*)\\.")
	var re_sub_alias := RegEx.new()
	re_sub_alias.compile("(?:\\b(?:var|const)\\s+[A-Za-z_]\\w*(?:\\s*:\\s*[A-Za-z_]\\w*)?\\s*:?=|(?<![=!<>+\\-*/\\w.])[A-Za-z_]\\w*\\s*:?=)(?!=)\\s*(?:" + s_alt + ")\\.([A-Za-z_]\\w*)\\b(?!\\s*[.\\(\\[])")
	var re_ui_write := RegEx.new()
	re_ui_write.compile("\\b(?:" + s_alt + ")\\.[A-Za-z_][\\w.\\[\\]\"']*\\s*[+\\-*/]?=(?!=)")
	var re_priv_access := RegEx.new()
	re_priv_access.compile("(?:(?<![A-Za-z0-9_])([A-Za-z_]\\w*)|[\\)\\]\\}])\\s*\\.\\s*_[A-Za-z0-9_]+")

	var pf_rules: Array[Dictionary] = []
	for pf_v in (cfg.get("protected_fields", []) as Array):
		var pf: Dictionary = pf_v as Dictionary
		var field: String = str(pf.get("field", "")).strip_edges()
		if field == "":
			continue
		var r_w := RegEx.new()
		r_w.compile("\\b" + field + "\\s*[+\\-*/]?=(?!=)")
		var r_p := RegEx.new()
		r_p.compile("\\b_" + field + "\\b")
		pf_rules.append({
			"field": field,
			"allowed": pf.get("allowed_files", []) as Array,
			"re_write": r_w,
			"re_priv": r_p,
		})

	var fi_rules: Array[Dictionary] = []
	for fi_v in (cfg.get("forbidden_imports", []) as Array):
		var fi: Dictionary = fi_v as Dictionary
		var pat: String = str(fi.get("pattern", "")).strip_edges()
		if pat == "":
			continue
		var r_fi := RegEx.new()
		r_fi.compile(pat)
		fi_rules.append({
			"id": str(fi.get("id", pat)),
			"dir_prefix": str(fi.get("dir_prefix", "")),
			"regex": r_fi,
		})

	return {
		"sub_call": re_sub_call,
		"sub_alias": re_sub_alias,
		"ui_write": re_ui_write,
		"priv_access": re_priv_access,
		"protected_fields": pf_rules,
		"forbidden_imports": fi_rules,
	}


static func _scan_single_file(
	rel: String,
	txt: String,
	cfg: Dictionary,
	subs: Dictionary,
	rx: Dictionary,
	call_map: Dictionary,
	alias_uses: Array[String],
	protected_errs: Array[String],
	import_errs: Array[String]
) -> Dictionary:
	var sys_prefix: String = str(cfg.get("systems_prefix", "scripts/systems/"))
	var is_sys: bool = rel.begins_with(sys_prefix)
	var self_sub: String = _owner_subsystem(rel, subs) if is_sys else ""
	var is_ui: bool = is_ui_or_scene_file(rel, cfg)
	var check_non_tool: bool = not is_tools_file(rel, cfg)
	var ui_cnt: int = 0
	var priv_cnt: int = 0
	var line_no: int = 0
	var state: Dictionary = {"in_triple": ""}
	for raw_ln in txt.split("\n"):
		line_no += 1
		var clean_raw: String = raw_ln.trim_suffix("\r")
		var started_in_triple: bool = str(state.get("in_triple", "")) != ""
		var code: String = _strip_strings_and_comment(clean_raw, state, false)
		if started_in_triple and str(state.get("in_triple", "")) != "":
			continue
		if not is_effective_line(raw_ln) and not started_in_triple:
			continue
		if is_sys:
			for m in (rx["sub_call"] as RegEx).search_all(code):
				var target: String = m.get_string(1)
				if subs.has(target) and target != self_sub and not call_map.has("%s -> %s" % [self_sub, target]):
					call_map["%s -> %s" % [self_sub, target]] = "%s:%d" % [rel, line_no]
		if check_non_tool:
			for ma in (rx["sub_alias"] as RegEx).search_all(code):
				var aliased_sub: String = ma.get_string(1)
				if subs.has(aliased_sub):
					alias_uses.append("%s:%d (%s)" % [rel, line_no, raw_ln.strip_edges()])
			for mp in (rx["priv_access"] as RegEx).search_all(code):
				var lhs: String = mp.get_string(1)
				if lhs != "self" and lhs != "super":
					priv_cnt += 1
		if is_ui:
			ui_cnt += (rx["ui_write"] as RegEx).search_all(code).size()
		for pf_rule in (rx["protected_fields"] as Array):
			var allowed: Array = pf_rule["allowed"] as Array
			if not (rel in allowed):
				if (pf_rule["re_write"] as RegEx).search(code) != null or (pf_rule["re_priv"] as RegEx).search(code) != null:
					protected_errs.append("%s:%d [field=%s] (%s)" % [rel, line_no, str(pf_rule["field"]), code.strip_edges()])
		for fi_rule in (rx["forbidden_imports"] as Array):
			var prefix: String = str(fi_rule["dir_prefix"])
			if prefix == "" or rel.begins_with(prefix):
				if (fi_rule["regex"] as RegEx).search(code) != null:
					import_errs.append("%s:%d [rule=%s]" % [rel, line_no, str(fi_rule["id"])])
	return {"ui_cnt": ui_cnt, "priv_cnt": priv_cnt}


static func scan_metrics(sources: Dictionary, cfg: Dictionary = {}) -> Dictionary:
	var eff_cfg: Dictionary = default_config() if cfg.is_empty() else cfg
	var subs: Dictionary = _resolve_subsystems(sources, eff_cfg)
	var rx: Dictionary = _compile_scan_regexes(eff_cfg)
	var file_lines: Dictionary = {}
	var func_lines: Dictionary = {}
	var call_map: Dictionary = {}
	var alias_uses: Array[String] = []
	var ui_writes: Dictionary = {}
	var private_access: Dictionary = {}
	var protected_errs: Array[String] = []
	var import_errs: Array[String] = []
	var paths: Array = sources.keys()
	paths.sort()
	for p_var in paths:
		var rel: String = str(p_var)
		var txt: String = str(sources[rel])
		if not is_data_table_file(rel, eff_cfg):
			file_lines[rel] = count_effective_lines(txt)
		if not is_tools_file(rel, eff_cfg):
			var fns: Dictionary = extract_functions(txt)
			for fn_k in fns.keys():
				func_lines["%s::%s" % [rel, str(fn_k)]] = int(fns[fn_k])
		var sc_res: Dictionary = _scan_single_file(rel, txt, eff_cfg, subs, rx, call_map, alias_uses, protected_errs, import_errs)
		if is_ui_or_scene_file(rel, eff_cfg):
			ui_writes[rel] = int(sc_res["ui_cnt"])
		if not is_tools_file(rel, eff_cfg):
			private_access[rel] = int(sc_res["priv_cnt"])
	return {
		"file_lines": file_lines,
		"func_lines": func_lines,
		"call_map": call_map,
		"alias_uses": alias_uses,
		"ui_writes": ui_writes,
		"private_access": private_access,
		"protected_errs": protected_errs,
		"import_errs": import_errs,
	}


static func build_baseline(sources: Dictionary, cfg: Dictionary = {}) -> Dictionary:
	var eff_cfg: Dictionary = default_config() if cfg.is_empty() else cfg
	var file_cap: int = int(eff_cfg.get("file_line_cap", 600))
	var func_cap: int = int(eff_cfg.get("func_line_cap", 60))
	var m: Dictionary = scan_metrics(sources, eff_cfg)
	var files_over: Dictionary = {}
	for k in (m["file_lines"] as Dictionary).keys():
		if int(m["file_lines"][k]) > file_cap:
			files_over[k] = int(m["file_lines"][k])
	var funcs_over: Dictionary = {}
	for k in (m["func_lines"] as Dictionary).keys():
		if int(m["func_lines"][k]) > func_cap:
			funcs_over[k] = int(m["func_lines"][k])
	var calls: Array = (m["call_map"] as Dictionary).keys()
	calls.sort()
	var ui_over: Dictionary = {}
	for k in (m["ui_writes"] as Dictionary).keys():
		if int(m["ui_writes"][k]) > 0:
			ui_over[k] = int(m["ui_writes"][k])
	var priv_over: Dictionary = {}
	for k in (m["private_access"] as Dictionary).keys():
		if int(m["private_access"][k]) > 0:
			priv_over[k] = int(m["private_access"][k])
	return {
		"files_over_cap": files_over,
		"functions_over_cap": funcs_over,
		"private_access": priv_over,
		"subsystem_calls": calls,
		"ui_singleton_writes": ui_over,
	}


static func parse_moved_args(raw_specs: Array) -> Dictionary:
	var moved_map: Dictionary = {}
	var seen_targets: Dictionary = {}
	var errs: Array[String] = []
	for spec_v in raw_specs:
		for item_raw in str(spec_v).split(","):
			var item: String = item_raw.strip_edges()
			if item == "":
				continue
			var arrow: int = item.find("->")
			if arrow <= 0 or item.find("->", arrow + 2) >= 0:
				errs.append("Invalid --moved mapping syntax: %s" % item)
				continue
			var old_k: String = item.substr(0, arrow).strip_edges()
			var new_k: String = item.substr(arrow + 2).strip_edges()
			if old_k == "" or new_k == "" or old_k == new_k:
				errs.append("Invalid --moved key pair: %s" % item)
			elif moved_map.has(old_k) or seen_targets.has(new_k):
				errs.append("Duplicate --moved key: %s" % item)
			else:
				moved_map[old_k] = new_k
				seen_targets[new_k] = true
	return {"ok": errs.is_empty(), "map": moved_map, "errors": errs}


static func find_baseline_regressions(old_base: Dictionary, new_base: Dictionary, moved_map: Dictionary = {}, file_slack: int = 0, func_slack: int = 0) -> Array[String]:
	var regs: Array[String] = []
	var old_funcs: Dictionary = old_base.get("functions_over_cap", {})
	var new_funcs: Dictionary = new_base.get("functions_over_cap", {})
	var allowed_moved_targets: Dictionary = {}
	var moved_old_keys: Array = moved_map.keys()
	moved_old_keys.sort()
	for old_k_v in moved_old_keys:
		var old_k: String = str(old_k_v)
		var new_k: String = str(moved_map[old_k])
		if not old_funcs.has(old_k):
			regs.append("Migration source not in baseline functions_over_cap: %s" % old_k)
			continue
		if new_funcs.has(old_k):
			regs.append("Migration source still present in functions_over_cap: %s (%d)" % [old_k, int(new_funcs[old_k])])
		var old_v: int = int(old_funcs[old_k])
		if new_funcs.has(new_k) and int(new_funcs[new_k]) > old_v + func_slack:
			regs.append("Migrated function grew beyond baseline: %s (%d) -> %s (%d)" % [old_k, old_v, new_k, int(new_funcs[new_k])])
		else:
			allowed_moved_targets[new_k] = old_v

	for section in [
		["files_over_cap", "New oversized file", "Oversized file grew", file_slack],
		["functions_over_cap", "New oversized function", "Oversized function grew", func_slack],
		["private_access", "New cross-object private access file", "Private access count grew", 0],
		["ui_singleton_writes", "New UI singleton mutation file", "UI singleton mutation count grew", 0],
	]:
		var old_d: Dictionary = old_base.get(section[0], {})
		var new_d: Dictionary = new_base.get(section[0], {})
		var slack: int = int(section[3])
		var keys: Array = new_d.keys()
		keys.sort()
		for k in keys:
			var nv: int = int(new_d[k])
			if not old_d.has(k):
				if section[0] == "functions_over_cap" and allowed_moved_targets.has(str(k)):
					continue
				regs.append("%s: %s (%d)" % [section[1], str(k), nv])
			elif nv > int(old_d[k]) + slack:
				regs.append("%s: %s (%d -> %d)" % [section[2], str(k), int(old_d[k]), nv])

	var old_calls: Dictionary = {}
	for c in (old_base.get("subsystem_calls", []) as Array):
		old_calls[str(c)] = true
	for c in (new_base.get("subsystem_calls", []) as Array):
		if not old_calls.has(str(c)):
			regs.append("New sibling subsystem direct call: %s" % str(c))
	return regs


static func try_write_baseline(out_path: String, new_base: Dictionary, allow_remeasure: bool, write_fn: Callable = Callable(), moved_map: Dictionary = {}) -> Dictionary:
	var regressions: Array[String] = []
	if FileAccess.file_exists(out_path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(out_path))
		if typeof(parsed) != TYPE_DICTIONARY:
			regressions.append("Failed to parse existing baseline: %s" % out_path)
		else:
			regressions = find_baseline_regressions(parsed as Dictionary, new_base, moved_map)
	if not regressions.is_empty() and not allow_remeasure:
		return {"ok": false, "regressions": regressions}
	var payload: String = JSON.stringify(new_base, "\t", true) + "\n"
	if write_fn.is_valid():
		write_fn.call(out_path, payload)
	else:
		var f := FileAccess.open(out_path, FileAccess.WRITE)
		if f == null:
			return {"ok": false, "regressions": ["Cannot open baseline path for write: %s" % out_path]}
		f.store_string(payload)
		f.close()
	return {"ok": true, "regressions": regressions}


static func evaluate(sources: Dictionary, baseline: Dictionary, cfg: Dictionary = {}) -> Dictionary:
	var eff_cfg: Dictionary = default_config() if cfg.is_empty() else cfg
	var file_cap: int = int(eff_cfg.get("file_line_cap", 600))
	var file_slack: int = int(eff_cfg.get("file_baseline_slack", 0))
	var func_cap: int = int(eff_cfg.get("func_line_cap", 60))
	var func_slack: int = int(eff_cfg.get("func_baseline_slack", 0))
	var m: Dictionary = scan_metrics(sources, eff_cfg)

	var base_files: Dictionary = baseline.get("files_over_cap", {})
	var base_funcs: Dictionary = baseline.get("functions_over_cap", {})
	var base_priv: Dictionary = baseline.get("private_access", {})
	var base_ui: Dictionary = baseline.get("ui_singleton_writes", {})
	var base_calls: Dictionary = {}
	for c in (baseline.get("subsystem_calls", []) as Array):
		base_calls[str(c)] = true

	var file_errs: Array[String] = []
	for rel in (m["file_lines"] as Dictionary).keys():
		var lines: int = int(m["file_lines"][rel])
		var cap: int = (int(base_files[rel]) + file_slack) if base_files.has(rel) else file_cap
		if lines > cap:
			file_errs.append("%s (%d > cap %d)" % [str(rel), lines, cap])

	var func_errs: Array[String] = []
	for fk in (m["func_lines"] as Dictionary).keys():
		var flines: int = int(m["func_lines"][fk])
		var fcap: int = (int(base_funcs[fk]) + func_slack) if base_funcs.has(fk) else func_cap
		if flines > fcap:
			func_errs.append("%s (%d > cap %d)" % [str(fk), flines, fcap])

	var call_errs: Array[String] = []
	for ck in (m["call_map"] as Dictionary).keys():
		if not base_calls.has(str(ck)):
			call_errs.append("%s @ %s" % [str(ck), str(m["call_map"][ck])])

	var ui_errs: Array[String] = []
	for uk in (m["ui_writes"] as Dictionary).keys():
		var ucnt: int = int(m["ui_writes"][uk])
		var ucap: int = int(base_ui.get(uk, 0))
		if ucnt > ucap:
			ui_errs.append("%s (%d > baseline %d)" % [str(uk), ucnt, ucap])

	var priv_errs: Array[String] = []
	for pk in (m["private_access"] as Dictionary).keys():
		var pcnt: int = int(m["private_access"][pk])
		var pcap: int = int(base_priv.get(pk, 0))
		if pcnt > pcap:
			priv_errs.append("%s (%d > baseline %d)" % [str(pk), pcnt, pcap])

	return {
		"file_errs": file_errs,
		"func_errs": func_errs,
		"call_errs": call_errs,
		"alias_errs": m["alias_uses"],
		"ui_errs": ui_errs,
		"priv_errs": priv_errs,
		"protected_errs": m["protected_errs"],
		"import_errs": m["import_errs"],
	}
