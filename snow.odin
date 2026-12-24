package fsim

import "core:math"
import "core:slice"
import "forge:gpu"
import "weather"

// A map of the planet with the height where snow starts, for the ground. Must match shaders/common/ground_color.slang.
@(private="file") SNOW_CELLS :: [2]int{256, 128}

Snow_Map :: struct {
	device:  ^gpu.Device,
	lines:   [SNOW_CELLS.x * SNOW_CELLS.y]i16, // m, from the north pole to the south pole, and from 180 degrees west to east
	buffers: [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	stale:   int,  // how many of those don't have the latest lines
	turn:    int,  // of the weather.Snow that it's made from
	row:     int,  // that is next
	left:    int,  // rows that are still from an older one
	fast:    bool,
	started: bool,
}

snow_create :: proc(s: ^Snow_Map, device: ^gpu.Device) -> gpu.Error {
	s.device = device
	for &b in s.buffers { b = gpu.buffer_create(device, len(s.lines) * size_of(f32)) or_return }
	return nil
}

// Returns where the shaders find the map. It changes twice a day, and then we make a few rows in each frame.
snow_update :: proc(s: ^Snow_Map, frame: gpu.Frame, snow: ^weather.Snow) -> gpu.Address {
	if !s.started || s.turn != snow.turn {
		s.fast = !s.started || abs(snow.turn - s.turn) > 1 // somebody changed the time
		s.left = SNOW_CELLS.y
		s.turn = snow.turn
	}
	rows := SNOW_CELLS.y if !s.started else 16 if s.fast else 1
	s.started = true
	if s.left > 0 {
		for _ in 0..<min(rows, s.left) {
			latitude := 90 - (f64(s.row) + 0.5) * 180 / f64(SNOW_CELLS.y)
			for x in 0..<SNOW_CELLS.x {
				longitude := (f64(x) + 0.5) * 360 / f64(SNOW_CELLS.x) - 180
				s.lines[s.row * SNOW_CELLS.x + x] = i16(weather.snow_line(snow, weather.direction(math.to_radians(latitude), math.to_radians(longitude))))
			}
			s.row   = (s.row + 1) % SNOW_CELLS.y
			s.left -= 1
		}
		s.stale = len(s.buffers)
	}
	buffer := s.buffers[frame.index]
	if s.stale > 0 {
		s.stale -= 1
		lines := slice.reinterpret([]f32, gpu.buffer_bytes(s.device, buffer))
		for line, i in s.lines { lines[i] = f32(line) }
	}
	return gpu.buffer_address(s.device, buffer)
}
