package flight

import "core:math"
import "core:math/linalg"

/*
A plane, described by its shape and where its weight is. How it flies is calculated from this.

Positions are in the plane's axes, x = right, y = forward, z = up, from any point: only where the parts are relative
to each other matters. `model_make` finds the center of mass.
*/
Design :: struct {
	name:       string,
	wings:      [MAX_WINGS]Wing, // the first is the main one. Tails are wings too.
	wing_count: int,
	body:       Body,
	engine:     Engine,
	masses:     [MAX_MASSES]Mass,
	mass_count: int,
	wheels:      [MAX_WHEELS]Wheel,
	wheel_count: int,
	// m/s, up to where the pilot can move the controls all the way. Beyond it, the air pushes back too hard. 0 for no limit.
	full_control_speed: f64,
	flaps_time:   f64, // s, to go all the way out
	cruise_speed: f64, // m/s, where it should fly straight with nobody touching the ailerons and rudder. 0 to leave it as it is.
	simple:     Simple, // only for Method.Simple
}

// Ways to calculate how a plane flies, from old to new, to compare them.
Method :: enum { Simple, Blade_Elements, Vortices, Propeller, Tuned }

MAX_WINGS    :: 8
MAX_MASSES   :: 16
MAX_SURFACES :: 2 // per wing
MAX_STRIPS   :: 96
MAX_BODY_SECTIONS :: 16
MAX_WHEELS   :: 8
@(private)
MAX_CORNERS  :: MAX_BODY_SECTIONS + 4 * MAX_WINGS

/*
Positions along the front of a wing are where its lift acts: a quarter of the way from the front edge to the back,
for any normal wing.
*/
Wing :: struct {
	name:                  string,
	position:              [3]f64, // of the root, where it's attached
	mirrored:              bool,   // there is another one on the left
	length:                f64,    // m, from the root to the tip
	root_chord, tip_chord: f64,    // m, from front to back
	dihedral:              f64,    // how much it points up: 0 is level, and 90 degrees is a vertical tail
	sweep:                 f64,    // how much it points back
	root_angle, tip_angle: f64,    // how much the front points up, relative to the plane
	span_efficiency:       f64,    // 0 to 1, 1 is the ideal wing (also "Oswald efficiency")
	profile:               Profile,
	surfaces:              [MAX_SURFACES]Control_Surface,
	strips:                int,    // from root to tip
}

/*
The shape of a wing's cross-section, as if it were infinitely long. Later, these come from the actual shape.
*/
Profile :: struct {
	lift_slope:      f64, // lift coefficient gained per radian of angle of attack. In theory 2 pi, a bit less in reality
	zero_lift_angle: f64, // angle of attack without any lift. Negative if the top is rounder than the bottom.
	max_lift:        f64, // lift coefficient where it stalls
	drag:            f64, // drag coefficient without any lift: mostly friction
	lift_drag:       f64, // what lift adds to that, multiplied by the lift coefficient squared
	pitching_moment: f64, // how much it wants to turn its own front down, if negative
}

// The movable back part of a wing.
Control_Surface :: struct {
	control:  Control,
	from, to: f64, // which part of the length has it: 0 is the root, and 1 the tip
	chord:    f64, // how much of the chord moves, 0 to 1
	up, down: f64, // how far its back edge moves at most
	slotted:  bool, // air from below comes through a slot in front of it, which keeps the air above attached
}

Control :: enum { None, Elevator, Aileron, Rudder, Flaps }

// The fuselage and everything else that only disturbs the air.
Body :: struct {
	position:  [3]f64,
	// m², for wind from each side: area * drag coefficient. It's that of a plate which would have as much drag.
	drag_area: [3]f64,

	// Its shape, from front to back. It changes how stable the plane is, but not the drag yet.
	sections:      [MAX_BODY_SECTIONS]Body_Section,
	section_count: int,
}

// A slice through the body. The body goes in a straight line from each to the next one.
Body_Section :: struct {
	y:                 f64, // m, forward
	bottom, belt, top: f64, // m, up. It's widest at the belt, and windows start there.
	width:             f64, // m
	roundness:         f64, // 2 is an ellipse, and higher is more like a box
	windows:           Windows, // between this section and the next
}

Windows :: enum { None, Sides, All }

Engine :: struct {
	position:             [3]f64, // of the propeller, which pulls forward
	max_power:            f64, // W, at sea level and at `max_speed`
	max_speed:            f64, // rad/s
	propeller:            Propeller,

	// Only for older methods, that don't calculate them from the propeller.
	max_static_thrust:    f64, // N, standing still
	propeller_efficiency: f64, // 0 to 1, how much of the power ends up pushing the plane
}

// Turns to the right, as the pilot sees it.
Propeller :: struct {
	blades:      int,
	radius:      f64, // m
	pitch:       f64, // m, how far it would move forward in one turn, if air was solid like wood
	blade_chord: f64, // m, at the widest
	inertia:     f64, // kg m², together with what turns in the engine
}

Wheel :: struct {
	name:     string,
	position: [3]f64, // of the axle, with no weight on it
	mirrored: bool,   // there is another one on the left
	radius:   f64,    // m
	travel:   f64,    // m, how far it can move up
	steering: f64,    // radians, how far it turns with full rudder
	brake:    bool,
}

// Something heavy, spread evenly over a box.
Mass :: struct {
	name:     string,
	mass:     f64, // kg
	position: [3]f64,
	size:     [3]f64,
}

/*
What the simulation needs, calculated from a Design. Positions are relative to the center of mass from here on, as
that is what everything turns around.
*/
Model :: struct {
	method:          Method,
	simple:          Simple,
	center:          [3]f64, // the center of mass, in the axes of the design
	mass:            f64,
	inertia:         matrix[3, 3]f64, // how hard it is to turn, around every axis
	inverse_inertia: matrix[3, 3]f64,
	strips:          [MAX_STRIPS]Strip,
	strip_count:     int,
	main_strips:     int, // how many of them are the main wing: they come first
	wing_area:       f64, // m², of the main wing
	wing_span:       f64, // m
	body:            Body,
	body_volume:     f64, // m³
	engine:          Engine,
	wheels:          [MAX_WHEELS]Model_Wheel,
	wheel_count:     int,
	corners:         [MAX_CORNERS][3]f64, // of the body and the wings, to see if they hit something
	corner_count:    int,
	full_control_speed: f64,
	flaps_time:      f64,
	roll_tab:        f64, // what is always added to the controls, see `level_flight`
	yaw_tab:         f64,
}

// A slice of a wing, small enough to have the same air everywhere.
Strip :: struct {
	position:                [3]f64, // a quarter of the chord behind its front
	// To its front, to the wing tip, and where its lift points. On a swept wing, `forward` is not that of the plane.
	forward, along, normal:  [3]f64,
	wing:                    int,    // the one it belongs to. Both sides are the same wing.
	to_front:                [3]f64, // from `position` to its front edge. Only to draw it.
	chord, width, area:      f64,
	from_body:               [3]f64, // from the middle of the body next to it
	body_radius:             f64, // m, of the body there, as if it was round
	section:                 Section,

	surface:                 Control_Surface,
	side:                    f64, // 1 is right or in the middle, and -1 is left
	// What moving the control surface by one radian does, except for the last.
	surface_lift:            f64, // as if the whole strip had turned by this much
	surface_moment:          f64,
	surface_drag:            f64, // multiplied by sin² of its angle
}

model_make :: proc(design: Design, method := max(Method)) -> (model: Model) {
	design := design
	model.method = method
	model.simple = design.simple
	masses := design.masses[:design.mass_count]
	for m in masses {
		model.mass   += m.mass
		model.center += m.mass * m.position
	}
	model.center /= model.mass

	/*
	Inertia is to turning what mass is to moving. Weight far from the center counts by the distance squared, so
	the same plane with more fuel in its wing tips rolls much slower.
	*/
	for m in masses {
		offset := m.position - model.center
		square := offset * offset + m.size * m.size / 12 // where the box is, and its own size
		for axis in 0..<3 {
			model.inertia[axis, axis] += m.mass * (square[(axis + 1) % 3] + square[(axis + 2) % 3])
			for other in 0..<3 {
				if other != axis { model.inertia[axis, other] -= m.mass * offset[axis] * offset[other] }
			}
		}
	}
	model.inverse_inertia = linalg.inverse(model.inertia)

	model.body            = design.body
	model.body.position  -= model.center
	model.body_volume     = body_volume(design.body)
	model.engine          = design.engine
	model.engine.position -= model.center
	model.full_control_speed = design.full_control_speed
	model.flaps_time         = design.flaps_time

	for wing, i in design.wings[:design.wing_count] {
		add_strips(&model, wing, i, 1)
		if wing.mirrored { add_strips(&model, wing, i, -1) }
		if i == 0 {
			model.main_strips = model.strip_count
			model.wing_span   = wing.length * (2 if wing.mirrored else 1)
			for strip in model.strips[:model.strip_count] { model.wing_area += strip.area }
		}
	}

	add_body(&model, design.body)
	add_wheels(&model, &design)
	add_corner :: proc(model: ^Model, position: [3]f64) {
		model.corners[model.corner_count] = position - model.center
		model.corner_count += 1
	}
	for s in design.body.sections[:design.body.section_count] { add_corner(&model, {0, s.y, s.bottom}) }
	for wing in design.wings[:design.wing_count] {
		for t in ([2]f64{0, 1}) {
			add_corner(&model, wing_point(wing, t, 1))
			if wing.mirrored { add_corner(&model, wing_point(wing, t, -1)) }
		}
	}

	/*
	The propeller always turns the plane a bit to the left. Mechanics bend small tabs on the ailerons and the rudder until a
	plane flies straight at the speed where it's used the most. At other speeds the pilot has to help.
	*/
	if method >= .Propeller && design.cruise_speed > 0 {
		if level, ok := level_flight(&model, design.cruise_speed, standard_air(1000)); ok {
			model.roll_tab, model.yaw_tab = level.roll, level.yaw
		}
	}
	return
}

@(private="file")
section_area :: proc(s: Body_Section) -> f64 {
	// How much of the box around it is filled: 79% for an ellipse, and more if it's more like a box.
	return s.width * (s.top - s.bottom) * (1 - 0.86 / (s.roundness * s.roundness))
}

@(private="file")
body_volume :: proc(body: Body) -> (volume: f64) {
	for i in 1..<body.section_count {
		front, back := body.sections[i - 1], body.sections[i]
		volume += (section_area(front) + section_area(back)) / 2 * (front.y - back.y)
	}
	return
}

@(private="file")
add_strips :: proc(model: ^Model, wing: Wing, index: int, side: f64) {
	wing := wing
	halves := 2.0 if wing.mirrored else 1.0
	span   := wing.length * halves
	aspect := span * span / (halves * wing.length * (wing.root_chord + wing.tip_chord) / 2)
	// Vortices know where a wing ends, and need the profile as if it went on forever.
	section: Section
	if model.method >= .Vortices {
		section = section_make(wing.profile, math.INF_F64, 1)
		section.lift_drag = wing.profile.lift_drag
	} else {
		section = section_make(wing.profile, aspect, wing.span_efficiency)
	}

	for i in 0..<wing.strips {
		if model.strip_count == MAX_STRIPS { return }
		middle := (f64(i) + 0.5) / f64(wing.strips)
		axes   := wing_axes(wing, middle, side)
		strip  := Strip{
			position = wing_point(wing, middle, side) - model.center,
			forward  = axes.forward,
			normal   = axes.normal,
			along    = axes.along,
			chord    = math.lerp(wing.root_chord, wing.tip_chord, middle),
			width    = wing.length / f64(wing.strips),
			section  = section,
			wing     = index,
			side     = side,
		}
		strip.area     = strip.chord * strip.width
		strip.to_front = strip.forward * strip.chord / 4
		if model.method >= .Vortices {
			/*
			Only air that goes straight across a wing makes lift. A swept wing meets it at an angle, and so has less of it, and
			a shorter way from front to back. In a sideslip, the wing that points into the wind then has more lift.
			*/
			along := linalg.normalize(strip.along)
			strip.forward = linalg.normalize(strip.forward - along * linalg.dot(along, strip.forward))
			strip.chord  *= math.cos(wing.sweep)
		}

		strip.surface = surface_at(wing, i)
		if strip.surface.control != .None { surface_effect(&strip, strip.surface.chord) }
		model.strips[model.strip_count] = strip
		model.strip_count += 1
	}
}

// What of the body is next to every strip.
@(private="file")
add_body :: proc(model: ^Model, body: Body) {
	body := body
	for &strip in model.strips[:model.strip_count] {
		position := strip.position + model.center
		for i in 1..<body.section_count {
			front, back := body.sections[i - 1], body.sections[i]
			if position.y > front.y || position.y < back.y { continue }
			t      := (front.y - position.y) / max(front.y - back.y, 0.001)
			middle := math.lerp(front.bottom + front.top, back.bottom + back.top, t) / 2
			strip.from_body   = {position.x, 0, position.z - middle}
			strip.body_radius = math.sqrt(math.lerp(section_area(front), section_area(back), t) / math.PI)
			break
		}
	}
}

// Where a wing is, `t` of the way from its root (0) to its tip (1), a quarter of the chord behind its front.
wing_point :: proc(wing: Wing, t, side: f64) -> [3]f64 {
	return wing.position * {side if wing.mirrored else 1, 1, 1} + wing_axes(wing, t, side).along * t * wing.length
}

Wing_Axes :: struct {
	forward, normal: [3]f64, // to its front, and where its lift points
	along:           [3]f64, // to its tip. Longer than 1 if the wing is swept.
}

wing_axes :: proc(wing: Wing, t, side: f64) -> (axes: Wing_Axes) {
	FORWARD :: [3]f64{0, 1, 0}
	outward  := [3]f64{math.cos(wing.dihedral) * side, 0, math.sin(wing.dihedral)}
	upward   := linalg.cross(outward, FORWARD) * side
	sin, cos := math.sincos(math.lerp(wing.root_angle, wing.tip_angle, t))
	axes.forward = FORWARD * cos + upward * sin
	axes.normal  = upward * cos - FORWARD * sin
	axes.along   = outward - FORWARD * math.tan(wing.sweep)
	return
}

// The control surface on one of the wing's strips, if any.
surface_at :: proc(wing: Wing, strip: int) -> (found: Control_Surface) {
	middle := (f64(strip) + 0.5) / f64(wing.strips)
	for surface in wing.surfaces {
		if surface.control != .None && middle >= surface.from && middle <= surface.to { found = surface }
	}
	return
}

/*
What a control surface does, from "thin airfoil theory" for a bent plate. A small one has a surprisingly large effect,
because it also changes the air over the part in front of it: 20% of the chord does half as much as turning all of it.

Real ones do about 3/4 of that, as air leaks through the gap and doesn't follow the bend completely.
*/
@(private="file")
surface_effect :: proc(strip: ^Strip, chord: f64) {
	REALITY :: 0.75
	hinge := math.acos(2 * chord - 1)
	strip.surface_lift   = REALITY * (1 - (hinge - math.sin(hinge)) / math.PI)
	strip.surface_moment = -REALITY * 0.5 * math.sin(hinge) * (1 - math.cos(hinge))
	strip.surface_drag   = 1.7 * math.pow(chord, 1.38) // measured, for simple flaps
}
