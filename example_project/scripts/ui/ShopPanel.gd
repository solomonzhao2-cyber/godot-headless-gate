class_name ShopPanel
extends Control

signal buy_requested(item_id: String, qty: int)


func request_purchase(item_id: String, qty: int) -> void:
	buy_requested.emit(item_id, qty)
