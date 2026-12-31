extends SceneTree

# ============================================================================
# Generic Self-Test Suite for ArchGuard (ArchGuardSelfTest.gd)
# Verifies effective-statement counting, semicolon packing, ratchet baselines,
# private access bans, protected fields, forbidden imports, and --moved rules.
# ============================================================================

const ArchGuardScript := preload("res://addons/arch_guard/ArchGuard.gd")

var _passed: int = 0
var _failed: int = 0


func _check(cond: bool, label: String) -> void:
	if cond:
		_passed += 1
		print("[PASS] %s" % label)
	else:
		_failed += 1
		printerr("[FAIL] %s" % label)


func _initialize() -> void:
	var cfg: Dictionary = ArchGuardScript.default_config()
	cfg["protected_fields"] = [{"field": "credits", "allowed_files": ["scripts/core/AppState.gd"]}]
	cfg["forbidden_imports"] = [
		{"id": "no_upward_hud_ref", "dir_prefix": "scripts/ui/panels/", "pattern": "\\bMainHUD\\b|\\bget_parent\\s*\\(|\\bowner\\b"}
	]

	# 1. Effective statement count ignores comments & blank lines; enforces 60/61 cap
	var body_60: PackedStringArray = PackedStringArray(["func fn_ok() -> void:"])
	for i in range(59):
		body_60.append("\t# Comment and blank lines do not count")
		body_60.append("")
		body_60.append("\tvar v_%d: int = %d" % [i, i])
	var src_60: String = "\n".join(body_60)
	var src_61: String = src_60 + "\n\tvar v_extra: int = 999\n"
	_check((ArchGuardScript.evaluate({"scripts/systems/inventory/a.gd": src_60}, {}, cfg)["func_errs"] as Array).is_empty(), "60 effective statements with comments/blanks passes")
	_check((ArchGuardScript.evaluate({"scripts/systems/inventory/b.gd": src_61}, {}, cfg)["func_errs"] as Array).size() == 1, "61 effective statements triggers function cap failure")

	# 2. Semicolons inside strings/comments are not split; real semicolons are split
	var ln_str: int = ArchGuardScript.count_effective_lines("var msg := \"not enough; credits\" ; var esc := 'a\\'; b'")
	var ln_cmt: int = ArchGuardScript.count_effective_lines("x = 1 # a; b; c")
	_check(ln_str == 2 and ln_cmt == 1, "String and comment semicolons ignored; real statements counted")

	var semi_lines: PackedStringArray = PackedStringArray(["func packed_fn() -> void:"])
	for i in range(35):
		semi_lines.append("\tvar a_%d: int = %d; var b_%d: int = %d" % [i, i, i, i + 1])
	_check((ArchGuardScript.evaluate({"scripts/systems/inventory/semi.gd": "\n".join(semi_lines)}, {}, cfg)["func_errs"] as Array).size() == 1, "Semicolon-packed 36-line function (>60 statements) fails cap")

	# 3. Sibling subsystem direct call & local alias bans
	var src_call: String = "func bad(app_state) -> void:\n\tapp_state.economy.charge(10)\n"
	_check((ArchGuardScript.evaluate({"scripts/systems/inventory/c.gd": src_call}, {}, cfg)["call_errs"] as Array).size() == 1, "Sibling subsystem direct call inventory -> economy fails")

	var src_alias: String = "func alias_fn(app_state) -> void:\n\tvar a = app_state.economy\n\tvar b := AppState.quests\n"
	_check((ArchGuardScript.evaluate({"scripts/systems/inventory/d.gd": src_alias}, {}, cfg)["alias_errs"] as Array).size() == 2, "Local variable aliasing of subsystems fails")

	# 4. UI singleton direct write ban (primary name and configured alias)
	var src_ui: String = "func on_click() -> void:\n\tAppState.flag = true\n"
	_check((ArchGuardScript.evaluate({"scripts/ui/ShopPanel.gd": src_ui}, {}, cfg)["ui_errs"] as Array).size() == 1, "UI direct mutation of AppState fails")
	var src_ui_alias: String = "func on_click() -> void:\n\tapp_state.flag = true\n"
	_check((ArchGuardScript.evaluate({"scripts/ui/ShopPanel.gd": src_ui_alias}, {}, cfg)["ui_errs"] as Array).size() == 1, "UI direct mutation of singleton alias app_state fails")

	# 5. Cross-object private member access vs self/local/string/comment
	var src_priv_bad: String = "func build(panel) -> void:\n\tpanel._internal_reset()\n"
	var src_priv_ok: String = "var _x: int = 1\nfunc f() -> int:\n\t# panel._internal_reset()\n\tvar s := \"panel._internal_reset()\"\n\treturn self._x + _x + s.length()\n"
	_check((ArchGuardScript.evaluate({"scripts/ui/Bad.gd": src_priv_bad}, {}, cfg)["priv_errs"] as Array).size() == 1, "Cross-object _private access fails")
	_check((ArchGuardScript.evaluate({"scripts/ui/Ok.gd": src_priv_ok}, {}, cfg)["priv_errs"] as Array).is_empty(), "self._x, local _x, string/comment ._x pass")

	# 6. Configurable protected_fields & forbidden_imports
	var r_pf_bad: Dictionary = ArchGuardScript.evaluate({"scripts/systems/economy/e.gd": "func f(app_state) -> void:\n\tapp_state.credits -= 5\n"}, {}, cfg)
	var r_pf_ok: Dictionary = ArchGuardScript.evaluate({"scripts/core/AppState.gd": "var _credits: int = 0\nfunc set_credits(v: int) -> void:\n\t_credits = v\n"}, {}, cfg)
	_check((r_pf_bad["protected_errs"] as Array).size() == 1 and (r_pf_ok["protected_errs"] as Array).is_empty(), "protected_fields enforces single-writer file")

	var r_fi: Dictionary = ArchGuardScript.evaluate({"scripts/ui/panels/Sub.gd": "func f(n: Node) -> Node:\n\treturn n.get_parent()\n"}, {}, cfg)
	_check((r_fi["import_errs"] as Array).size() == 1, "forbidden_imports blocks upward parent reference")

	# 7. Monotonic ratchet & --moved migration validation
	var old_b: Dictionary = {"functions_over_cap": {"scripts/ui/BigPanel.gd::_build": 120}}
	var new_b_grew: Dictionary = {"functions_over_cap": {"scripts/ui/SubPanel.gd::build": 121}}
	var new_b_same: Dictionary = {"functions_over_cap": {"scripts/ui/SubPanel.gd::build": 120}}
	var mv_map: Dictionary = {"scripts/ui/BigPanel.gd::_build": "scripts/ui/SubPanel.gd::build"}
	_check(not ArchGuardScript.find_baseline_regressions(old_b, new_b_grew, mv_map).is_empty(), "--moved rejects migrated function that grew")
	_check(ArchGuardScript.find_baseline_regressions(old_b, new_b_same, mv_map).is_empty(), "--moved accepts equal/smaller migrated function")

	var old_file_b: Dictionary = {"files_over_cap": {"scripts/ui/Legacy.gd": 700}}
	var new_file_p1: Dictionary = {"files_over_cap": {"scripts/ui/Legacy.gd": 701}}
	var new_file_p10: Dictionary = {"files_over_cap": {"scripts/ui/Legacy.gd": 710}}
	var new_file_p11: Dictionary = {"files_over_cap": {"scripts/ui/Legacy.gd": 711}}
	_check(
		not ArchGuardScript.find_baseline_regressions(old_file_b, new_file_p1).is_empty()
		and ArchGuardScript.find_baseline_regressions(old_file_b, new_file_p10, {}, 10, 0).is_empty()
		and not ArchGuardScript.find_baseline_regressions(old_file_b, new_file_p11, {}, 10, 0).is_empty(),
		"find_baseline_regressions enforces strict 0-slack by default and honors explicit slack consistently"
	)

	print("TEST_SUMMARY suite=ArchGuardSelfTest passed=%d failed=%d" % [_passed, _failed])
	quit(0 if _failed == 0 else 1)
