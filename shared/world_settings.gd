@tool
class_name WorldSettings
extends Resource
## Settings shared by everything that needs to know the size of the world.
## Emits [signal Resource.changed] when a value changes, so users can rebuild.

## Edge length of the world cube in metres. The cube is centred on the origin.
@export var size := 4096.0:
	set(value):
		size = value
		emit_changed()
