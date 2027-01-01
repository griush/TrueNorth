package truenorth

import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:gpu"

// Hot reload of everything derived from the data directory.
World :: struct {
	device:        ^gpu.Device,
	sim:           ^Simulation,
	scene:         ^Scene,
	ground:        ^Ground,
	models:        ^Models,
	clock:         ^Clock,
	road_view:     ^Road_View,
	building_view: ^Building_View,
}

// Calls `change` with `data` while no terrain or asset file is open. Not during command recording.
world_reload_assets :: proc(world: World, data: $T, change: proc(data: T)) -> gpu.Error {
	scene := world.scene
	standing := world_stands(world)
	gpu.device_wait_idle(world.device)
	ground_close(world.ground)
	models_reload(world.models, data, change)
	materials_find(&scene.materials, world.models)
	forests_read_plants(&scene.forests)
	forests_find(&scene.forests, world.models)
	scene_reload_assets(scene) or_return
	clock_destroy(world.clock)
	world.clock^ = clock_create()
	return world_open_ground(world, standing)
}

// Terrain only.
world_reload_ground :: proc(world: World) -> gpu.Error {
	standing := world_stands(world)
	gpu.device_wait_idle(world.device)
	ground_close(world.ground)
	return world_open_ground(world, standing)
}

@(private="file")
world_open_ground :: proc(world: World, standing: bool) -> gpu.Error {
	sim := world.sim
	ground_open(world.ground) or_return
	windsocks_find(&world.scene.windsocks, &world.ground.airports)
	road_view_destroy(world.road_view)
	world.road_view.tiles = {}
	building_view_destroy(world.building_view)
	world.building_view.tiles = {}

	sim.start.name = "" // references the previous airport list
	if standing {
		// The terrain height may have changed.
		here := earth.location(sim.current.position)
		sim.start = {
			latitude  = math.to_degrees(here.latitude),
			longitude = math.to_degrees(here.longitude),
			heading   = math.to_degrees(earth.heading(earth.axes(sim.current.position), flight.nose(sim.current))),
			on_ground = true,
		}
		simulation_teleport(sim, sim.start)
	} else {
		world.ground.waiting = MOST_WAITING
	}
	return nil
}

@(private="file")
world_stands :: proc(world: World) -> bool {
	if !world.sim.has_aircraft { return false }
	state      := world.sim.current
	height, ok := ground_height(world.ground, state.position)
	return ok && earth.height(state.position) - height < 5 && linalg.length(state.velocity) < 2
}

// After a reload no terrain is resident. The aircraft is held in place meanwhile, to prevent it from entering terrain that hasn't loaded yet.
@(private="file") MOST_WAITING :: 10.0 // s

// Simulation time step of the aircraft for this frame.
world_time :: proc(ground: ^Ground, dt: f64) -> f64 {
	if ground.waiting <= 0 { return dt }
	ground.waiting -= dt
	if ground.waiting < MOST_WAITING - 0.2 && ground.loading == 0 { ground.waiting = 0 } // requests are only issued after the first traversal
	return 0
}
