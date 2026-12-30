package generator

import "../pack"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:time"

/*
Generates the models of props, such as roof equipment, in default.pack from glTF files by Poly Haven.

Modular kits are assembled into complete structures, so that the continuous LOD applies to them as a whole. Individual pieces would each remain at a minimum
of a few triangles, however distant.
*/
PROPS_CACHE :: "props"

@(private="file") DUCT :: "modular_airduct_rectangular_01"

// Path description: S, D and T are single, double and triple straight segments. L, R, U and V turn left, right, up and down. ( ) encloses a branch to the
// left of a T-piece, and [ ] to its right.
@(private="file")
Duct_Run :: struct {
	name, path: string,
}

@(private="file", rodata)
DUCTS := [?]Duct_Run{
	{"roof_airduct_a", "UTTTTTTV"},                       // straight
	{"roof_airduct_b", "UTTTTRTTTV"},                     // corner
	{"roof_airduct_c", "UTT(TTV)[TTV]TT(TTV)[TTV]TTRTV"}, // trunk with branches
}
@(private="file") DUCT_SCALE     :: 1.6   // to 0.96 x 0.72 m, typical of the main ducts of a warehouse
@(private="file") DUCT_CLEARANCE :: 0.12  // m, before the scale

// Banks of condenser units, as a single one is too small to be visible from the air. The spacing is in meters before the scale.
@(private="file") AIRCON :: "exterior_aircon_unit"

@(private="file")
Aircon :: struct {
	name:    string,
	count:   [2]int,
	spacing: [2]f32,
	scale:   f32,
}

@(private="file", rodata)
AIRCONS := [?]Aircon{
	{"roof_aircon_row",   {3, 1}, {0.95, 0},    1.6}, // offices and shops
	{"roof_aircon_bank",  {4, 2}, {0.95, 1.1},  1.7}, // hotels and larger offices
	{"roof_aircon_block", {2, 2}, {0.81, 0.40}, 2.7}, // back to back, with the proportions of a packaged rooftop unit
}

generate_props :: proc() -> (ok: bool) {
	start := time.tick_now()
	names: [dynamic]string
	defer delete(names)
	for d in DUCTS { append(&names, d.name) }
	for a in AIRCONS { append(&names, a.name) }
	b := default_pack_without(.Model, names[:]) or_return
	defer pack.builder_destroy(&b)
	path := prop_files(DUCT, {DUCT + "_parts01", DUCT + "_parts02"}) or_return
	assemblies: [len(DUCTS)]pack.Assembly
	for d, i in DUCTS {
		parts: [dynamic]pack.Placed_Node
		duct_parts(d.path, &parts)
		assemblies[i] = {d.name, parts[:]}
	}
	defer for a in assemblies { delete(a.parts) }
	options := pack.IMPORT_NORMAL
	options.author     = fmt.tprintf("%s by Poly Haven (polyhaven.com/a/%s), CC0", DUCT, DUCT)
	options.scale      = DUCT_SCALE
	options.finest     = 0.004
	options.packed_occlusion = true
	options.assemblies = assemblies[:]
	if problem, failed := pack.add_gltf(&b, path, "prop roof duct", options).?; failed {
		fmt.eprintfln("cannot import %s: %s", path, problem)
		return
	}

	units: [len(AIRCONS)]pack.Assembly
	for a, i in AIRCONS {
		parts: [dynamic]pack.Placed_Node
		for y in 0..<a.count.y {
			for x in 0..<a.count.x {
				turned := linalg.matrix3_rotate(f32(math.PI) if y % 2 == 1 else 0, [3]f32{0, 0, 1}) // fans outwards
				append(&parts, pack.Placed_Node{AIRCON, [3]f32{f32(x) * a.spacing.x, f32(y) * a.spacing.y, 0.35} * a.scale, turned * (matrix[3, 3]f32)(a.scale)})
			}
		}
		units[i] = {a.name, parts[:]}
	}
	defer for a in units { delete(a.parts) }
	aircon := prop_files(AIRCON, {AIRCON + "_01", AIRCON + "_rusted_01"}) or_return
	options = pack.IMPORT_NORMAL
	options.author     = fmt.tprintf("%s by Poly Haven (polyhaven.com/a/%s), CC0", AIRCON, AIRCON)
	options.pixels     = 512
	options.finest     = 0.004
	options.packed_occlusion = true
	options.opaque     = true
	options.assemblies = units[:]
	if problem, failed := pack.add_gltf(&b, aircon, "prop roof aircon", options).?; failed {
		fmt.eprintfln("cannot import %s: %s", aircon, problem)
		return
	}
	return default_pack_write(&b, start)
}

// Downloads the files that the importer uses, as for plants. `materials` are the suffixes of the textures.
@(private="file")
prop_files :: proc(name: string, materials: []string) -> (gltf: string, ok: bool) {
	file :: proc(name, local, remote: string) -> (path: string, ok: bool) {
		path = strings.clone(cached(fmt.tprintf(PROPS_CACHE + "/%s/%s", name, local)))
		return path, download(fmt.tprintf("%s/%s", PLANTS_SERVER, remote), path)
	}
	gltf = file(name, fmt.tprintf("%s.gltf", name), fmt.tprintf("gltf/1k/%s/%s_1k.gltf", name, name)) or_return
	file(name, fmt.tprintf("%s.bin", name), fmt.tprintf("gltf/1k/%s/%s.bin", name, name)) or_return
	for material in materials {
		for kind in ([]string{"diff", "nor_gl", "arm"}) {
			file(name, fmt.tprintf("textures/%s_%s_1k.jpg", material, kind), fmt.tprintf("jpg/1k/%s/%s_%s_1k.jpg", name, material, kind)) or_return
		}
	}
	return gltf, true
}

/*
Places the pieces along a path. All of them start at the origin and continue in the direction of -y, with a cross section of 0.6 x 0.45 m. The openings of
elbows are at the offsets below.
*/
@(private="file")
duct_parts :: proc(path: string, parts: ^[dynamic]pack.Placed_Node) {
	Cursor :: struct { at: [3]f32, turned: matrix[3, 3]f32 }
	SIDE :: [3]f32{-0.5, -0.5, 0}     // opening of the horizontal elbow, towards -x
	UP   :: [3]f32{0, -0.375, 0.375}  // of the vertical elbow, towards +z
	turn :: proc(axis: [3]f32, degrees: f32) -> matrix[3, 3]f32 { return linalg.matrix3_rotate(linalg.to_radians(degrees), axis) }
	advance :: proc(c: ^Cursor, offset: [3]f32, turned: matrix[3, 3]f32) {
		c.at    += c.turned * offset
		c.turned = c.turned * turned
	}
	roll    := turn({0, 1, 0}, 180) // mirrors the direction of an elbow
	up_turn := turn({1, 0, 0}, -90) // from -y to +z
	side    := turn({0, 0, 1}, -90) // from -y to -x
	base    := f32(DUCT_CLEARANCE + 0.225)
	here    := Cursor{{0, 0, base}, 1}
	stack: [dynamic; 8]Cursor
	put :: proc(parts: ^[dynamic]pack.Placed_Node, node: string, c: Cursor, turned: matrix[3, 3]f32 = 1) {
		append(parts, pack.Placed_Node{node, c.at, c.turned * turned})
	}
	for c, i in path {
		switch c {
		case 'S': put(parts, DUCT + "_single_01",  here); advance(&here, {0, -0.6, 0}, 1)
		case 'D': put(parts, DUCT + "_double_01",  here); advance(&here, {0, -1.2, 0}, 1)
		case 'T': put(parts, DUCT + "_tripple_01", here); advance(&here, {0, -1.8, 0}, 1)
		case 'R': put(parts, DUCT + "_corner_02",  here); advance(&here, SIDE, side)
		case 'L': put(parts, DUCT + "_corner_02",  here, roll); advance(&here, SIDE * {-1, 1, 1}, linalg.transpose(side))
		case 'U', 'V':
			if i == 0 {
				// Rises from the roof: the vertical elbow in reverse, entered from below.
				below := Cursor{here.at + {0, 0.375, -0.375}, turn({1, 0, 0}, -90)}
				put(parts, DUCT + "_bend_01", below, roll)
				continue
			}
			put(parts, DUCT + "_bend_01", here, roll if c == 'V' else 1)
			advance(&here, UP * {1, 1, -1 if c == 'V' else 1}, linalg.transpose(up_turn) if c == 'V' else up_turn)
		case '(':
			// The T-piece also continues straight.
			put(parts, DUCT + "_splitter_01", here)
			append(&stack, Cursor{here.at + here.turned * [3]f32{0, -0.8, 0}, here.turned})
			advance(&here, {0.4, -0.4, 0}, linalg.transpose(side))
		case '[':
			append(&stack, here)
			here.at -= here.turned * [3]f32{0, -0.8, 0}
			advance(&here, {-0.4, -0.4, 0}, side)
		case ')', ']': here = pop(&stack)
		}
	}
}
