package fsim

import "core:math"
import "core:math/linalg"
import "flight"

/*
Makes the plane that you see from its design, so that it always looks like what is flying.

All of it is made again for every frame. That sounds wasteful, but it's only a few thousand vertices, and it lets the
control surfaces move and the design change without anything special for either.
*/
Plane_Mesh :: struct {
	vertices: [MAX_PLANE_VERTICES]Plane_Vertex,
	count:    int,
	solid:    int, // how many of them, from the first, are not transparent. The propeller comes after.
}

MAX_PLANE_VERTICES :: 24 * 1024

// Must match the one in shaders/plane.slang.
Plane_Vertex :: struct {
	position: [3]f32,
	normal:   [3]f32,
	color:    [4]f32,
	gloss:    f32,
}

@(private="file")
Material :: struct {
	color: [3]f32,
	gloss: f32,
}

@(private="file") WHITE  :: Material{{0.85, 0.85, 0.87}, 0.04}
@(private="file") GREY   :: Material{{0.62, 0.62, 0.65}, 0.04} // what moves
@(private="file") RED    :: Material{{0.55, 0.03, 0.03}, 0.04}
@(private="file") GREEN  :: Material{{0.03, 0.50, 0.08}, 0.04}
@(private="file") GLASS  :: Material{{0.02, 0.03, 0.04}, 0.12}
@(private="file") RUBBER :: Material{{0.03, 0.03, 0.03}, 0.01}
@(private="file") METAL  :: Material{{0.45, 0.45, 0.47}, 0.15}

plane_mesh :: proc(
	mesh: ^Plane_Mesh, design: ^flight.Design, model: ^flight.Model,
	controls: flight.Controls, contacts: [flight.MAX_WHEELS]flight.Contact, propeller_angle, propeller_speed: f64,
) {
	mesh.count = 0
	add_body(mesh, design.body)
	for wing, i in design.wings[:design.wing_count] {
		add_wing(mesh, wing, controls, 1, i == 0)
		if wing.mirrored { add_wing(mesh, wing, controls, -1, i == 0) }
	}
	for w, i in model.wheels[:model.wheel_count] { add_wheel(mesh, design.body, w, model.center, contacts[i]) }
	if main := design.wings[0]; main.mirrored { add_struts(mesh, main) }

	// The spinner, in front of the propeller.
	front := design.engine.position
	add_tube(mesh, front + {0, -0.10, 0}, front + {0, 0.08, 0}, 0.17, 0.15, RED)
	add_tube(mesh, front + {0,  0.08, 0}, front + {0, 0.18, 0}, 0.15, 0.09, RED)
	add_tube(mesh, front + {0,  0.18, 0}, front + {0, 0.24, 0}, 0.09, 0.01, RED)

	mesh.solid = mesh.count
	add_propeller(mesh, design.engine, propeller_angle, propeller_speed)
}

// ---- Body

/*
Joins the cross-sections of the body, which is called "lofting". Each is a "superellipse": a circle with a higher power
than 2, which makes it more and more like a box with round corners.
*/
@(private="file")
add_body :: proc(mesh: ^Plane_Mesh, body: flight.Body) {
	POINTS  :: 24 // a multiple of 4, so that there is one exactly at the belt
	QUARTER :: POINTS / 4

	Ring :: [POINTS + 1][3]f64
	rings:   [flight.MAX_BODY_SECTIONS]Ring
	normals: [flight.MAX_BODY_SECTIONS]Ring // of the part behind each ring
	body := body
	sections := body.sections[:body.section_count]
	if len(sections) < 2 { return }

	for s, i in sections {
		for &p, k in rings[i] {
			sin, cos := math.sincos(f64(k) / POINTS * math.TAU) // starts at the bottom
			x := math.copy_sign(math.pow(abs(sin), 2 / s.roundness), sin)
			z := math.copy_sign(math.pow(abs(cos), 2 / s.roundness), -cos)
			p = {x * s.width / 2, s.y, s.belt + z * ((s.top - s.belt) if z > 0 else (s.belt - s.bottom))}
		}
	}
	for i in 0..<len(sections) - 1 {
		for &n, k in normals[i] {
			before, after := (k + POINTS - 1) % POINTS, (k + 1) % POINTS
			around := rings[i][after] - rings[i][before] + rings[i + 1][after] - rings[i + 1][before]
			n = linalg.normalize0(linalg.cross(around, rings[i + 1][k] - rings[i][k]))
			if linalg.dot(n, (rings[i][k] + rings[i + 1][k]) / 2 - {0, 0, (sections[i].belt + sections[i + 1].belt) / 2}) < 0 { n = -n }
		}
	}

	// Bends of less than about 30 degrees look round, and sharper ones look like an edge.
	smooth :: proc(own, other: [3]f64) -> [3]f64 {
		return linalg.normalize0(own + other) if linalg.dot(own, other) > 0.86 else own
	}
	last := len(sections) - 1
	for s, i in sections[:last] {
		for k in 0..<POINTS {
			above := min(k, POINTS - 1 - k) - QUARTER // how many steps above the belt
			material := WHITE
			if above < -1 { material = RED }
			if s.windows == .All && above >= 0                 { material = GLASS }
			if s.windows == .Sides && above >= 0 && above <= 2 { material = GLASS }

			corner :: proc(rings, normals: ^[flight.MAX_BODY_SECTIONS]Ring, i, k, ring, last: int) -> (position, normal: [3]f64) {
				other := i - 1 if ring == i else i + 1
				normal = normals[i][k]
				if other >= 0 && other < last { normal = smooth(normal, normals[other][k]) }
				return rings[ring][k], normal
			}
			a, an := corner(&rings, &normals, i, k,     i,     last)
			b, bn := corner(&rings, &normals, i, k + 1, i,     last)
			c, cn := corner(&rings, &normals, i, k + 1, i + 1, last)
			d, dn := corner(&rings, &normals, i, k,     i + 1, last)
			add_quad(mesh, {a, b, c, d}, {an, bn, cn, dn}, material)
		}
	}
	add_cap(mesh, rings[0][:],    {0,  1, 0}, WHITE)
	add_cap(mesh, rings[last][:], {0, -1, 0}, WHITE)
}

// ---- Wings

@(private="file") PROFILE_STEPS  :: 8
@(private="file") PROFILE_POINTS :: 2 * PROFILE_STEPS + 1

// Position and normal, with x from the front (0) to the back (1) and y up, both in chords.
@(private="file")
Outline :: [PROFILE_POINTS]struct { position, normal: [2]f64 }

/*
The part of a wing's cross-section between `from` and `to`. It goes from the back over the top to the front, and
below it to the back again. This is the shape of the "NACA 4-digit" profiles, that of the Cessna's wing.

`bend` turns it down around the front of the part, as control surfaces do.
*/
@(private="file")
outline_make :: proc(profile: flight.Profile, from, to, bend: f64) -> (outline: Outline) {
	THICKNESS :: 0.12
	// The more it's curved, the more lift it has at no angle at all. This is about 2% for 2 degrees.
	camber := clamp(-profile.zero_lift_angle * 0.55, -0.1, 0.1)
	middle :: proc(camber, x: f64) -> f64 { return 4 * camber * x * (1 - x) }

	sin, cos := math.sincos(bend)
	hinge := [2]f64{from, middle(camber, from)}
	for &point, i in outline {
		// Closer together at the front, where it bends the most.
		t := abs(f64(i) / PROFILE_STEPS - 1)
		x := from + (to - from) * t * t
		half := 5 * THICKNESS * (0.2969 * math.sqrt(x) - 0.1260 * x - 0.3516 * x * x + 0.2843 * x * x * x - 0.1036 * x * x * x * x)
		p := [2]f64{x, middle(camber, x) + (half if i < PROFILE_STEPS else -half)} - hinge
		point.position = hinge + {p.x * cos + p.y * sin, p.y * cos - p.x * sin}
	}
	for &point, i in outline {
		along := outline[min(i + 1, PROFILE_POINTS - 1)].position - outline[max(i - 1, 0)].position
		point.normal = linalg.normalize0([2]f64{along.y, -along.x})
	}
	return
}

// The same shape as `flight.model_make` gives to it, but in as few pieces as possible instead of strips.
@(private="file")
add_wing :: proc(mesh: ^Plane_Mesh, wing: flight.Wing, controls: flight.Controls, side: f64, is_main: bool) {
	upright  := abs(math.sin(wing.dihedral)) > 0.7
	material := RED if upright else WHITE

	start := 0
	for i in 1..=wing.strips {
		surface := flight.surface_at(wing, start)
		if i < wing.strips && flight.surface_at(wing, i) == surface { continue }
		from, to := f64(start) / f64(wing.strips), f64(i) / f64(wing.strips)
		start = i
		if surface.control == .None {
			add_wing_piece(mesh, wing, outline_make(wing.profile, 0, 1, 0), from, to, side, material)
		} else {
			hinge := 1 - surface.chord
			angle := flight.surface_angle(surface, side, controls)
			add_wing_piece(mesh, wing, outline_make(wing.profile, 0, hinge, 0),     from, to, side, material)
			add_wing_piece(mesh, wing, outline_make(wing.profile, hinge, 1, angle), from, to, side, GREY)
		}
	}

	if is_main {
		// Red on the left and green on the right, so that others can see at night which way it goes.
		tip := flight.wing_point(wing, 1, side)
		add_tube(mesh, tip + {0, 0.10, 0}, tip + {0, -0.10, 0}, 0.05, 0.05, GREEN if side > 0 else RED)
	}
}

@(private="file")
add_wing_piece :: proc(mesh: ^Plane_Mesh, wing: flight.Wing, outline: Outline, from, to, side: f64, material: Material) {
	outline := outline
	ends:    [2][PROFILE_POINTS][3]f64
	normals: [2][PROFILE_POINTS][3]f64
	for t, end in ([2]f64{from, to}) {
		quarter := flight.wing_point(wing, t, side)
		axes    := flight.wing_axes(wing, t, side)
		chord   := math.lerp(wing.root_chord, wing.tip_chord, t)
		for p, i in outline {
			ends[end][i]    = quarter + (axes.forward * (0.25 - p.position.x) + axes.normal * p.position.y) * chord
			normals[end][i] = axes.normal * p.normal.y - axes.forward * p.normal.x
		}
	}
	for i in 0..<PROFILE_POINTS - 1 {
		add_quad(mesh,
			{ends[0][i], ends[0][i + 1], ends[1][i + 1], ends[1][i]},
			{normals[0][i], normals[0][i + 1], normals[1][i + 1], normals[1][i]}, material)
	}
	// Close both ends, and the back, which is only visible in the gap in front of a control surface.
	outward := linalg.normalize0(ends[1][0] - ends[0][0])
	back    := -flight.wing_axes(wing, from, side).forward
	if linalg.distance(outline[0].position, outline[PROFILE_POINTS - 1].position) > 0.001 { // else it's sharp
		add_quad(mesh, {ends[0][0], ends[0][PROFILE_POINTS - 1], ends[1][PROFILE_POINTS - 1], ends[1][0]}, {back, back, back, back}, RUBBER)
	}
	add_cap(mesh, ends[0][:], -outward, material)
	add_cap(mesh, ends[1][:],  outward, material)
}

// ---- Other parts

// With its leg, which moves up when there is weight on it.
@(private="file")
add_wheel :: proc(mesh: ^Plane_Mesh, body: flight.Body, wheel: flight.Model_Wheel, center: [3]f64, contact: flight.Contact) {
	axle     := wheel.position + center + {0, 0, contact.compression}
	sin, cos := math.sincos(contact.steering)
	across   := [3]f64{cos, -sin, 0}
	width    := wheel.radius * 0.4
	add_tube(mesh, axle - across * width,          axle + across * width,          wheel.radius,       wheel.radius,       RUBBER)
	add_tube(mesh, axle - across * (width + 0.01), axle + across * (width + 0.01), wheel.radius * 0.4, wheel.radius * 0.4, METAL)

	// A wheel in the middle has its leg next to it.
	bottom := body_bottom(body, axle.y) + 0.06
	if abs(axle.x) < 0.1 {
		side := across * (width + 0.03)
		add_tube(mesh, axle + side, {axle.x + side.x, axle.y + side.y, bottom}, 0.03, 0.03, METAL)
	} else {
		inner := axle - across * math.sign(axle.x) * width
		add_tube(mesh, {axle.x * 0.32, axle.y, bottom}, inner, 0.05, 0.03, WHITE)
	}
}

@(private="file")
body_bottom :: proc(body: flight.Body, y: f64) -> f64 {
	for i in 1..<body.section_count {
		front, back := body.sections[i - 1], body.sections[i]
		if y <= front.y && y >= back.y { return math.lerp(front.bottom, back.bottom, (front.y - y) / max(front.y - back.y, 0.001)) }
	}
	return 0
}

// From the bottom of the body to halfway along the main wing.
@(private="file")
add_struts :: proc(mesh: ^Plane_Mesh, wing: flight.Wing) {
	for side in ([2]f64{-1, 1}) {
		add_tube(mesh, {0.48 * side, 0.05, -0.60}, flight.wing_point(wing, 0.5, side), 0.04, 0.04, WHITE)
	}
}

/*
A propeller turns 40 times per second, so while you see one image, its blades have been almost everywhere. This is
"motion blur": every place is as opaque as the part of the time that a blade was there.
*/
@(private="file")
add_propeller :: proc(mesh: ^Plane_Mesh, engine: flight.Engine, angle, speed: f64) {
	EXPOSURE :: 1.0 / 40 // s, about as long as our eyes mix together
	RINGS    :: 5
	STEPS    :: 60
	HUB      :: 0.1 // m

	opacity :: proc(radius, at, swept, outer, spacing: f64) -> (covered: f64) {
		width := math.lerp(0.17, 0.10, radius / outer) / radius // of the blade, seen from the center
		// `at` counts back from where a blade is now. The other blades, and earlier turns, were there as well.
		first := at - math.floor(at / spacing) * spacing
		for pass := first - spacing; pass < swept + spacing; pass += spacing {
			covered += max(min(pass + width / 2, swept) - max(pass - width / 2, 0), 0)
		}
		covered = min(covered / swept, 1)
		return 1 - (1 - covered) * (1 - covered) // twice as visible as it should be, or you'd hardly see it
	}

	if engine.propeller.blades == 0 { return }
	outer   := engine.propeller.radius
	spacing := math.TAU / f64(engine.propeller.blades) // between blades, as an angle
	swept   := max(speed * EXPOSURE, 0.05)
	vertices: [RINGS + 1][STEPS + 1]Plane_Vertex
	for &ring, r in vertices {
		radius := math.lerp(HUB, outer, f64(r) / RINGS)
		for &v, i in ring {
			theta := f64(i) / STEPS * math.TAU
			sin, cos := math.sincos(theta)
			alpha := opacity(radius, angle - theta, swept, outer, spacing)
			v = {
				position = vec3_f32(engine.position + {sin * radius, 0, cos * radius}),
				normal   = {0, -1, 0},
				color    = {0.03, 0.03, 0.03, f32(alpha)},
			}
			if r == RINGS { v.color.rgb = {0.8, 0.6, 0.05} } // so that people see where it ends
		}
	}
	for r in 0..<RINGS {
		for i in 0..<STEPS {
			a, b, c, d := vertices[r][i], vertices[r][i + 1], vertices[r + 1][i + 1], vertices[r + 1][i]
			add_vertices(mesh, {a, b, c, a, c, d})
		}
	}
}

// ---- Shapes

@(private="file")
add_vertices :: proc(mesh: ^Plane_Mesh, vertices: [$N]Plane_Vertex) {
	if mesh.count + N > MAX_PLANE_VERTICES { return } // a huge design: better to miss a part than to crash
	(^[N]Plane_Vertex)(&mesh.vertices[mesh.count])^ = vertices
	mesh.count += N
}

@(private="file")
vertex :: proc(position, normal: [3]f64, material: Material) -> Plane_Vertex {
	c := material.color
	return {vec3_f32(position), vec3_f32(normal), {c.r, c.g, c.b, 1}, material.gloss}
}

// Corners go around it.
@(private="file")
add_quad :: proc(mesh: ^Plane_Mesh, corners, normals: [4][3]f64, material: Material) {
	a := vertex(corners[0], normals[0], material)
	b := vertex(corners[1], normals[1], material)
	c := vertex(corners[2], normals[2], material)
	d := vertex(corners[3], normals[3], material)
	add_vertices(mesh, [6]Plane_Vertex{a, b, c, a, c, d})
}

// Fills a flat outline.
@(private="file")
add_cap :: proc(mesh: ^Plane_Mesh, outline: [][3]f64, normal: [3]f64, material: Material) {
	middle: [3]f64
	for p in outline { middle += p / f64(len(outline)) }
	for p, i in outline {
		next := outline[(i + 1) % len(outline)]
		add_vertices(mesh, [3]Plane_Vertex{vertex(middle, normal, material), vertex(p, normal, material), vertex(next, normal, material)})
	}
}

@(private="file")
add_tube :: proc(mesh: ^Plane_Mesh, from, to: [3]f64, from_radius, to_radius: f64, material: Material) {
	SIDES :: 12
	along := linalg.normalize0(to - from)
	x     := linalg.normalize0(linalg.cross(along, [3]f64{0, 0, 1} if abs(along.z) < 0.9 else [3]f64{1, 0, 0}))
	y     := linalg.cross(along, x)
	slope := (from_radius - to_radius) / max(linalg.length(to - from), 0.001) // a cone also faces forward a bit

	starts, ends, normals: [SIDES + 1][3]f64
	for i in 0..=SIDES {
		sin, cos := math.sincos(f64(i) / SIDES * math.TAU)
		out := x * cos + y * sin
		starts[i], ends[i] = from + out * from_radius, to + out * to_radius
		normals[i] = linalg.normalize0(out + along * slope)
	}
	for i in 0..<SIDES {
		add_quad(mesh, {starts[i], starts[i + 1], ends[i + 1], ends[i]}, {normals[i], normals[i + 1], normals[i + 1], normals[i]}, material)
	}
	add_cap(mesh, starts[:], -along, material)
	add_cap(mesh, ends[:],    along, material)
}
