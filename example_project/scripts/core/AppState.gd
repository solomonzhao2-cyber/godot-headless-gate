class_name AppState
extends Node

signal credits_changed(new_total: int)

var _credits: int = 100


func get_credits() -> int:
	return _credits


func add_credits(delta: int) -> Dictionary:
	if _credits + delta < 0:
		push_error("AppState.add_credits: insufficient credits")
		return {"ok": false, "msg": "insufficient_credits"}
	_credits += delta
	credits_changed.emit(_credits)
	return {"ok": true, "credits": _credits}
