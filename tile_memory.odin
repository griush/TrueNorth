package fsim

import "core:log"
import "forge:gpu"

/*
What terrain tiles have on top of the ground, on the graphics card: roads and buildings. Some tiles need a thousand times as much memory as
others, so all of them share one buffer. We keep a list of its free parts, and take the first one that is large enough.
*/
Tile_Memory :: struct {
	buffer: gpu.Buffer,
	free:   [dynamic]Tile_Space, // sorted, and never two that touch
	full:   bool,                // it was once
}

Tile_Space :: struct { offset, size: int }

TILE_MEMORY :: 512 << 20
TILE_UPLOAD :: 4 << 20 // per frame

tile_memory_create :: proc(memory: ^Tile_Memory, device: ^gpu.Device) -> gpu.Error {
	memory.buffer = gpu.buffer_create(device, TILE_MEMORY, gpu_only = true) or_return
	append(&memory.free, Tile_Space{0, TILE_MEMORY})
	return nil
}

tile_memory_destroy :: proc(memory: ^Tile_Memory) { delete(memory.free) }

// `ok` is false if there is no space left.
tile_space_take :: proc(memory: ^Tile_Memory, size: int) -> (space: Tile_Space, ok: bool) {
	for &free, i in memory.free {
		if free.size < size { continue }
		space = {free.offset, size}
		free  = {free.offset + size, free.size - size}
		if free.size == 0 { ordered_remove(&memory.free, i) }
		return space, true
	}
	return
}

tile_space_give_back :: proc(memory: ^Tile_Memory, space: Tile_Space) {
	if space.size == 0 { return }
	i := 0
	for i < len(memory.free) && memory.free[i].offset < space.offset { i += 1 }
	inject_at(&memory.free, i, space)
	if i + 1 < len(memory.free) && space.offset + space.size == memory.free[i + 1].offset {
		memory.free[i].size += memory.free[i + 1].size
		ordered_remove(&memory.free, i + 1)
	}
	if i > 0 && memory.free[i - 1].offset + memory.free[i - 1].size == space.offset {
		memory.free[i - 1].size += memory.free[i].size
		ordered_remove(&memory.free, i)
	}
}

// The same, but if there is no space, tiles that nobody has looked at for longest make some.
ground_take_space :: proc(ground: ^Ground, size: int) -> (space: Tile_Space, ok: bool) {
	for {
		if space, ok = tile_space_take(&ground.memory, size); ok { return }
		index  := -1
		oldest := ground.frame - gpu.FRAMES_IN_FLIGHT // the GPU may still be drawing those of the previous frames
		for &slot, i in ground.slots {
			if slot.roads.size + slot.buildings.size == 0 || slot.last_used >= oldest || load_state(&slot.state) != .Ready { continue }
			index, oldest = i, slot.last_used
		}
		if index < 0 { break }
		slot := &ground.slots[index]
		delete_key(&ground.loaded, slot.tile)
		ground_forget(ground, slot)
	}
	if !ground.memory.full { log.warn("There is no memory left on the graphics card for more roads and buildings, so some will be missing") }
	ground.memory.full = true
	return
}

// Makes a slot empty. What it had on the graphics card is free for others.
ground_forget :: proc(ground: ^Ground, slot: ^Slot) {
	tile_space_give_back(&ground.memory, slot.roads)
	tile_space_give_back(&ground.memory, slot.buildings)
	free(slot.building_blocks)
	slot^ = {}
}
