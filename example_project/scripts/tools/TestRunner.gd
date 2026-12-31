extends SceneTree

# Minimal headless test runner demonstrating deterministic exit codes.

const InventoryScript := preload("res://scripts/systems/inventory/inventory.gd")


func _initialize() -> void:
	var inv := InventoryScript.new()
	var ok_res: Dictionary = inv.add_item("iron_sword", 2)
	var bad_res: Dictionary = inv.add_item("", -1)
	var ok: bool = bool(ok_res.get("ok", false)) and int(ok_res.get("count", 0)) == 2 and not bool(bad_res.get("ok", true))
	if ok:
		print("[PASS] InventorySystem deterministic contract")
		print("TEST_SUMMARY suite=ExampleRunner passed=1 failed=0")
		quit(0)
	else:
		printerr("[FAIL] InventorySystem contract violation")
		quit(1)
