package aircraft

import "base:runtime"
import "core:math"
import "core:strings"

Exterior :: struct {
	model:  string, // path of the .glb, relative to the folder of the aircraft
	moving: []Moving_Part,
	lights: []Light,
}

// A lamp, which shines while its load has power.
Light :: struct {
	name:     string,
	load:     string, // of the electrical file
	position: [3]f64, // m, in the axes of the aircraft
	color:    Light_Color,
	candela:  f64,    // in the sector, at the height of the lamp
	sector:   [2]f64, // radians clockwise from the nose, seen from above
	beam:     Maybe(Beam), // instead of the sector
	flash:    Flash,
}

// It lights its surroundings. Angles are in radians.
Beam :: struct {
	width, height: f64, // full angles, where a tenth of the intensity remains
	right, down:   f64, // where it points, from straight ahead
}

Flash :: struct {
	rate:     f64, // per minute, or 0 if it is steady
	duration: f64, // s
}

Light_Color :: enum { Red, Green, White }

// An object of the model that turns or slides with something else.
Moving_Part :: struct {
	object:  string, // its name in the model
	with:    Moves_With,
	name:    string, // of the surface or wheel in the airframe, or the control
	side:    f64,    // 1 is right, -1 is left, and 0 if it is not specified
	axis:    [3]f64, // in the axes of the object, see `Moving` in api.lua for its direction
	blurred: bool,   // when it turns fast
	angle:   f64,    // radians, when the control is at 1
	slide:   f64,    // m along the axis, when the control is at 1
}

Moves_With :: enum {
	Nothing,
	Surface,
	Wheel,    // rolls with it
	Steering, // the same wheel, but around the strut
	Propeller,
	Control,  // of the controls file
}

// `folder` is that of the aircraft, and `file` a path in it.
exterior_read :: proc(folder, file: string, allocator := context.allocator) -> (exterior: Exterior, error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {{name = "model", to = &exterior.model}, {name = "moving", to = Table{}}, {name = "lights", to = Table{}}})
	model_check(&r, folder, exterior.model)
	exterior.model = strings.clone(exterior.model, allocator)

	exterior.moving = moving_read(&r, allocator)
	exterior.lights = lights_read(&r, allocator)
	return exterior, strings.clone(r.error, allocator)
}

@(private="file")
lights_read :: proc(r: ^Reader, allocator: runtime.Allocator) -> (lights: []Light) {
	if !enter(r, "lights", optional = true) { return }
	list := names(r, 64)
	lights = make([]Light, len(list), allocator)
	beams := 0
	for name, i in list {
		if !enter(r, name) { break }
		light := &lights[i]
		load, color: string
		fields(r, {
			{name = "load", to = &load},
			{name = "position", to = &light.position, low = -100, high = 100},
			{name = "color", to = &color},
			{name = "candela", to = &light.candela, low = 0.1, high = 1e6},
			{name = "sector", to = Table{}},
			{name = "beam", to = Table{}},
			{name = "flash", to = Table{}},
		})
		light.name = strings.clone(name, allocator)
		light.load = strings.clone(load, allocator)
		switch color {
		case "red":   light.color = .Red
		case "green": light.color = .Green
		case "white": light.color = .White
		case: fail(r, "color", "must be red, green or white")
		}
		if enter(r, "sector", optional = true) {
			from, to := element(r, 1, -360, 360), element(r, 2, -360, 360)
			if count(r) != 2 || from >= to || to - from > 360 { fail(r, "", "must be {{ from, to }}, in degrees clockwise from the nose, with from below to") }
			light.sector = {math.to_radians(from), math.to_radians(to)}
			leave(r)
		} else {
			light.sector = {-math.PI, math.PI}
		}
		if enter(r, "beam", optional = true) {
			if light.sector != {-math.PI, math.PI} { fail(r, "", "can't be combined with a sector") }
			beam: Beam
			fields(r, {
				{name = "width", to = Angle(&beam.width), low = 1, high = 150},
				{name = "height", to = Angle(&beam.height), low = 1, high = 150},
				{name = "right", to = Angle(&beam.right), low = -180, high = 180, optional = true},
				{name = "down", to = Angle(&beam.down), low = -90, high = 90, optional = true},
			})
			light.beam = beam
			beams += 1
			if beams > 8 { fail(r, "", "is too much. At most 8 lights can have one") }
			leave(r)
		}
		if enter(r, "flash", optional = true) {
			fields(r, {{name = "rate", to = &light.flash.rate, low = 1, high = 600}, {name = "duration", to = &light.flash.duration, low = 0.02, high = 60}})
			if r.error == "" && light.flash.duration * light.flash.rate >= 60 { fail(r, "duration", "must be shorter than the time between flashes, which is %.2f s", 60 / light.flash.rate) }
			leave(r)
		}
		leave(r)
	}
	leave(r)
	return
}

// The field `moving` of the current table, which is optional.
@(private)
moving_read :: proc(r: ^Reader, allocator: runtime.Allocator) -> (moving: []Moving_Part) {
	if enter(r, "moving", optional = true) {
		objects := names(r, 256)
		moving = make([]Moving_Part, len(objects), allocator)
		for object, i in objects {
			if !enter(r, object) { break }
			part := &moving[i]
			part.object = strings.clone(object, allocator)
			surface, wheel, steering, control, axis, side: string
			propeller: bool
			fields(r, {
				{name = "surface", to = &surface, optional = true},
				{name = "wheel", to = &wheel, optional = true},
				{name = "steering", to = &steering, optional = true},
				{name = "propeller", to = &propeller, optional = true},
				{name = "control", to = &control, optional = true},
				{name = "angle", to = Angle(&part.angle), low = -360, high = 360, optional = true},
				{name = "slide", to = &part.slide, low = -10, high = 10, optional = true},
				{name = "axis", to = &axis},
				{name = "side", to = &side, optional = true},
				{name = "blurred", to = &part.blurred, optional = true},
			})
			choices := 0
			for name, kind in ([?]string{surface, wheel, steering}) {
				if name == "" { continue }
				choices  += 1
				part.with = Moves_With(int(Moves_With.Surface) + kind)
				part.name = strings.clone(name, allocator)
			}
			if propeller { choices, part.with = choices + 1, .Propeller }
			if control != "" {
				choices, part.with = choices + 1, .Control
				part.name = strings.clone(control, allocator)
			}
			if choices != 1 { fail(r, "", "must have one of surface, wheel, steering, propeller and control") }
			if part.with == .Control && part.angle == 0 && part.slide == 0 { fail(r, "angle", "is missing. It is how far the control turns it. Or use slide, for how far it moves it.") }
			if part.with != .Control && part.angle != 0 { fail(r, "angle", "is only for controls") }
			if part.with != .Control && part.slide != 0 { fail(r, "slide", "is only for controls") }
			if part.blurred && !propeller { fail(r, "blurred", "is only for propellers") }
			switch axis {
			case "x":  part.axis = {1, 0, 0}
			case "y":  part.axis = {0, 1, 0}
			case "z":  part.axis = {0, 0, 1}
			case "-x": part.axis = {-1, 0, 0}
			case "-y": part.axis = {0, -1, 0}
			case "-z": part.axis = {0, 0, -1}
			case: fail(r, "axis", "must be x, y or z, or -x, -y or -z for the opposite direction")
			}
			switch side {
			case "right": part.side = 1
			case "left":  part.side = -1
			case "":
			case: fail(r, "side", "must be left or right")
			}
			leave(r)
		}
		leave(r)
	}
	return
}
