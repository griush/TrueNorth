package airports

import "../earth"
import "core:fmt"
import "core:strings"

// A radio navigation aid. For its record N, see airports.odin.
Beacon :: struct {
	kind:      Beacon_Kind,
	code:      string, // identifier, transmitted in Morse code
	name:      string,
	frequency: f64, // Hz
	location:  earth.Location, // the height is 0
}

Beacon_Kind :: enum u8 {
	VOR,     // provides the bearing
	VOR_DME, // provides bearing and distance
	NDB,     // omnidirectional, for direction finding in the aircraft
}

BEACON_NAMES :: [Beacon_Kind]string{.VOR = "VOR", .VOR_DME = "VOR-DME", .NDB = "NDB"}

// The strings are views into `text`.
parse_beacons :: proc(text: string, allocator := context.allocator) -> []Beacon {
	list := make([dynamic]Beacon, allocator)
	text := text
	for line in strings.split_lines_iterator(&text) {
		rest := line
		if (strings.split_iterator(&rest, "\t") or_else "") != "N" { continue }
		append(&list, parse_beacon(&rest) or_continue)
	}
	return list[:]
}

@(private="file")
parse_beacon :: proc(rest: ^string) -> (b: Beacon, ok: bool) {
	kind  := strings.split_iterator(rest, "\t") or_return
	known := false
	for name, k in BEACON_NAMES { if name == kind { b.kind = k; known = true } }
	b.code      = strings.split_iterator(rest, "\t") or_return
	b.name      = strings.split_iterator(rest, "\t") or_return
	b.frequency = parse_number(rest) or_return
	b.location  = parse_location(rest) or_return
	return b, known && b.frequency > 0
}

write_beacon :: proc(b: ^strings.Builder, beacon: Beacon) {
	names := BEACON_NAMES
	fmt.sbprintf(b, "N\t%s\t%s\t%s\t%.0f", names[beacon.kind], beacon.code, beacon.name, beacon.frequency)
	degrees(b, beacon.location)
	strings.write_byte(b, '\n')
}
