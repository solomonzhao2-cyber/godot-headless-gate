class_name InventorySystem
extends RefCounted

var items: Dictionary = {}


func add_item(item_id: String, qty: int) -> Dictionary:
	if item_id == "" or qty <= 0:
		push_error("InventorySystem.add_item: invalid input")
		return {"ok": false, "msg": "invalid_input"}
	items[item_id] = int(items.get(item_id, 0)) + qty
	return {"ok": true, "count": int(items[item_id])}
