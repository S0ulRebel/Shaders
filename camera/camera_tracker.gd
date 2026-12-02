@tool
class_name CameraTracker
extends Node
## Watches the active camera of this node's viewport.
## Emits [signal moved] each time the camera is at least [member min_step] metres
## away from the position it last reported.

signal moved(camera_position: Vector3)

## Metres the camera must travel before [signal moved] fires again.
@export var min_step := 1.0

var _last_position := Vector3.INF


func _process(_delta: float) -> void:
	var camera := get_viewport().get_camera_3d()
	if camera == null:
		return

	var camera_position := camera.global_position
	if camera_position.distance_to(_last_position) < min_step:
		return

	_last_position = camera_position
	moved.emit(camera_position)
