package truenorth

import "core:log"
import "forge:gpu"

/*
Device memory for the roads and buildings of terrain tiles. Sizes vary by a factor of 1000, so all tiles share one buffer, with a first-fit free
list allocator.
*/
Tile_Memory :: struct {
	buffer: gpu.Buffer,
	free:   [dynamic]Tile_Space, // sorted by offset, with adjacent blocks coalesced
	full:   bool,                // an allocation has failed before
}

Tile_Space :: struct { offset, size: int }

TILE_MEMORY :: 512 << 20
TILE_UPLOAD :: 4 << 20 // bytes per frame

tile_memory_create :: proc(memory: ^Tile_Memory, device: ^gpu.Device) -> gpu.Error {
	memory.buffer = gpu.buffer_create(device, TILE_MEMORY, gpu_only = true) or_return
	append(&memory.free, Tile_Space{0, TILE_MEMORY})
	return nil
}

tile_memory_destroy :: proc(memory: ^Tile_Memory) { delete(memory.free) }

// `ok` is false if no block is large enough.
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

// As above, but evicts the least recently used tiles on failure.
ground_take_space :: proc(ground: ^Ground, size: int) -> (space: Tile_Space, ok: bool) {
	for {
		if space, ok = tile_space_take(&ground.memory, size); ok { return }
		index  := -1
		oldest := ground.frame - gpu.FRAMES_IN_FLIGHT // older frames are no longer in flight
		for &slot, i in ground.slots {
			if slot.roads.size + slot.buildings.size == 0 || slot.last_used >= oldest || load_state(&slot.state) != .Ready { continue }
			index, oldest = i, slot.last_used
		}
		if index < 0 { break }
		slot := &ground.slots[index]
		delete_key(&ground.loaded, slot.tile)
		ground_forget(ground, slot)
	}
	if !ground.memory.full { log.warn("Device memory for roads and buildings is exhausted, some will be missing") }
	ground.memory.full = true
	return
}

// Clears a slot and frees its device memory.
ground_forget :: proc(ground: ^Ground, slot: ^Slot) {
	tile_space_give_back(&ground.memory, slot.roads)
	tile_space_give_back(&ground.memory, slot.buildings)
	free(slot.building_blocks)
	slot^ = {}
}
