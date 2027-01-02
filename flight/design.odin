package flight

import "core:math"
import "core:math/linalg"

/*
Aircraft definition by geometry and mass distribution, from which all flight characteristics are derived.

Positions are in body axes, x = right, y = forward, z = up, relative to an arbitrary origin. `model_make` computes the center of mass.
*/
Design :: struct {
	name:               string,
	wings:              [MAX_WINGS]Wing, // the first is the main wing, followed by the tail surfaces
	wing_count:         int,
	body:               Body,
	engine:             Engine,
	masses:             [MAX_MASSES]Mass,
	mass_count:         int,
	wheels:             [MAX_WHEELS]Wheel,
	wheel_count:        int,
	// m/s, maximum speed for full control deflection, limited by hinge moments. 0 for no limit.
	full_control_speed: f64,
	flaps_time:         f64, // s, for full extension
	cruise_speed:       f64, // m/s, speed at which aileron and rudder are trimmed for straight flight. 0 for no trim.
}

MAX_WINGS    :: 8
MAX_MASSES   :: 16
MAX_SURFACES :: 4 // per wing
MAX_STRIPS   :: 96
MAX_BODY_SECTIONS :: 16
MAX_WHEELS   :: 8
@(private)
MAX_CORNERS  :: MAX_BODY_SECTIONS + 4 * MAX_WINGS

/*
Wing positions refer to the quarter-chord line, the approximate aerodynamic center of a conventional airfoil.
*/
Wing :: struct {
	name:                  string,
	position:              [3]f64, // of the root
	mirrored:              bool,   // adds a symmetric left wing
	length:                f64,    // m, semispan from root to tip
	root_chord, tip_chord: f64,    // m
	dihedral:              f64,    // 0 is horizontal, and 90 degrees is a vertical tail
	sweep:                 f64,    // sweepback angle
	root_angle, tip_angle: f64,    // incidence relative to the body axes
	profile:               Profile,
	surfaces:              [MAX_SURFACES]Control_Surface,
	strips:                int,    // per semispan
}

/*
2D airfoil characteristics.
*/
Profile :: struct {
	lift_slope:      f64, // 1/rad. The theoretical value is 2 pi.
	zero_lift_angle: f64, // angle of attack at zero lift, negative for positive camber
	max_lift:        f64, // CL max
	drag:            f64, // CD0, mostly skin friction
	lift_drag:       f64, // coefficient of CL² in the profile drag
	pitching_moment: f64, // Cm about the quarter chord, negative is nose-down
}

// A trailing edge control surface.
Control_Surface :: struct {
	name:     string, // empty if there is none
	inputs:   Surface_Inputs,
	from, to: f64, // spanwise extent: 0 is the root, and 1 the tip
	chord:    f64, // fraction of the wing chord, 0 to 1
	up, down: f64, // maximum trailing edge deflections
	slotted:  bool, // slotted, which delays separation
}

/*
How much each input of the pilot moves a surface, from -1 to 1. Positive is the usual direction: trailing edge up for pitch, up on the side of the turn for
roll, towards the turn for yaw, and down for flaps. Those of a surface are added, as for the V-tail with pitch and yaw, or elevons with pitch and roll.
*/
Surface_Inputs :: struct { pitch, roll, yaw, flaps: f64 }

// The fuselage and all other non-lifting components.
Body :: struct {
	position:  [3]f64,
	// m², equivalent flat plate area (CdA) per axis
	drag_area: [3]f64,

	// Cross-sections, front to back. They affect stability, but not drag.
	sections:      [MAX_BODY_SECTIONS]Body_Section,
	section_count: int,
}

// A fuselage cross-section. The fuselage is interpolated linearly between sections.
Body_Section :: struct {
	y:                 f64, // m, longitudinal
	bottom, top:       f64, // m, vertical
	width:             f64, // m
	roundness:         f64, // superellipse exponent: 2 is an ellipse, and higher values approach a rectangle
}

Engine :: struct {
	position:  [3]f64, // propeller hub. Thrust is along the longitudinal axis.
	max_power: f64,    // W, at sea level and `max_speed`
	max_speed: f64,    // rad/s
	idle_speed: f64,   // rad/s, which it holds with the throttle closed, or 0 if that is not regulated
	propeller: Propeller,
}

// Clockwise rotation as seen by the pilot.
Propeller :: struct {
	blades:      int, // 0 for a glider
	radius:      f64, // m
	pitch:       f64, // m, geometric pitch: advance per revolution without slip
	blade_chord: f64, // m, maximum
	inertia:     f64, // kg m², including the rotating parts of the engine
}

Wheel :: struct {
	name:     string,
	position: [3]f64, // of the axle, with the strut unloaded
	mirrored: bool,   // adds a symmetric left wheel
	radius:   f64,    // m
	travel:   f64,    // m, suspension travel
	steering: f64,    // radians, at full rudder
	caster:   f64,    // radians, largest angle to which it turns freely. 0 for a wheel that doesn't.
	brake:    bool,
}

// A mass with uniform density in a box.
Mass :: struct {
	name:     string,
	mass:     f64, // kg
	position: [3]f64,
	size:     [3]f64,
}

/*
Simulation data derived from a Design. Positions are relative to the center of mass.
*/
Model :: struct {
	center:             [3]f64, // center of mass in design coordinates
	mass:               f64,
	inertia:            matrix[3, 3]f64, // inertia tensor
	inverse_inertia:    matrix[3, 3]f64,
	strips:             [MAX_STRIPS]Strip,
	strip_count:        int,
	main_strips:        int,    // number of strips of the main wing, which come first
	wing_area:          f64,    // m², of the main wing
	wing_span:          f64,    // m
	body:               Body,
	body_volume:        f64,    // m³
	engine:             Engine,
	wheels:             [MAX_WHEELS]Model_Wheel,
	wheel_count:        int,
	corners:            [MAX_CORNERS][3]f64, // contact points of the fuselage and wings, for collision detection
	corner_count:       int,
	full_control_speed: f64,
	flaps_time:         f64,
	roll_tab:           f64,    // constant trim offset of the controls, see `level_flight`
	yaw_tab:            f64,
}

// A blade element with uniform inflow.
Strip :: struct {
	position:                [3]f64, // quarter chord point
	// Chordwise towards the leading edge, spanwise towards the tip, and the lift direction. On a swept wing, `forward` differs from the longitudinal axis.
	forward, along, normal:  [3]f64,
	wing:                    int,    // index of the wing. Both sides share one index.
	to_front:                [3]f64, // from `position` to the leading edge, for visualization
	chord, width, area:      f64,
	from_body:               [3]f64, // from the fuselage axis at the same station
	body_radius:             f64, // m, equivalent radius of the fuselage there
	section:                 Section,

	surface:                 Control_Surface,
	side:                    f64, // 1 is right or center, and -1 is left
	// Control surface derivatives per radian of deflection, except for the last one.
	surface_lift:            f64, // equivalent change of the angle of attack
	surface_moment:          f64,
	surface_drag:            f64, // coefficient of sin² of the deflection
}

model_make :: proc(design: Design) -> (model: Model) {
	design := design
	masses := design.masses[:design.mass_count]
	for m in masses {
		model.mass   += m.mass
		model.center += m.mass * m.position
	}
	model.center /= model.mass

	/*
	Parallel axis theorem: contributions grow with the square of the distance from the center of mass.
	*/
	for m in masses {
		offset := m.position - model.center
		square := offset * offset + m.size * m.size / 12 // offset term, plus the inertia of the box itself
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
	Trim tabs compensate propeller torque and slipstream asymmetry for straight flight at cruise speed. At other speeds the pilot must
	compensate.
	*/
	if design.cruise_speed > 0 {
		if level, ok := level_flight(&model, design.cruise_speed, standard_air(1000)); ok {
			model.roll_tab, model.yaw_tab = level.roll, level.yaw
		}
	}
	return
}

@(private="file")
section_area :: proc(s: Body_Section) -> f64 {
	// Area of the superellipse relative to its bounding box: 79% for an ellipse.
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
			section  = section_make(wing.profile),
			wing     = index,
			side     = side,
		}
		strip.area     = strip.chord * strip.width
		strip.to_front = strip.forward * strip.chord / 4
		/*
		Simple sweep theory: only the velocity component normal to the leading edge generates lift, with a correspondingly shorter chord. In sideslip,
		the windward wing therefore has more lift.
		*/
		along := linalg.normalize(strip.along)
		strip.forward = linalg.normalize(strip.forward - along * linalg.dot(along, strip.forward))
		strip.chord  *= math.cos(wing.sweep)

		strip.surface = surface_at(wing, i)
		if strip.surface.name != "" { surface_effect(&strip, strip.surface.chord) }
		model.strips[model.strip_count] = strip
		model.strip_count += 1
	}
}

// Fuselage geometry at each strip, for interference.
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

// Quarter chord point at the spanwise fraction `t`, from root (0) to tip (1).
wing_point :: proc(wing: Wing, t, side: f64) -> [3]f64 {
	return wing.position * {side if wing.mirrored else 1, 1, 1} + wing_axes(wing, t, side).along * t * wing.length
}

Wing_Axes :: struct {
	forward, normal: [3]f64, // chordwise towards the leading edge, and the lift direction
	along:           [3]f64, // spanwise. Longer than 1 for a swept wing.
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

// The control surface at a strip, if there is one.
surface_at :: proc(wing: Wing, strip: int) -> (found: Control_Surface) {
	middle := (f64(strip) + 0.5) / f64(wing.strips)
	for surface in wing.surfaces {
		if surface.name != "" && middle >= surface.from && middle <= surface.to { found = surface }
	}
	return
}

/*
Control surface effectiveness by thin airfoil theory. It is nonlinear in the chord fraction, as deflection also changes the pressure on the
fixed part: a surface with 20% of the chord has half the effect of an all-moving one.

Reduced to about 3/4 for gap leakage and viscous effects.
*/
@(private="file")
surface_effect :: proc(strip: ^Strip, chord: f64) {
	REALITY :: 0.75
	hinge := math.acos(2 * chord - 1)
	strip.surface_lift   = REALITY * (1 - (hinge - math.sin(hinge)) / math.PI)
	strip.surface_moment = -REALITY * 0.5 * math.sin(hinge) * (1 - math.cos(hinge))
	strip.surface_drag   = 1.7 * math.pow(chord, 1.38) // empirical, for plain flaps
}
