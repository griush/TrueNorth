package airports

import "../earth"
import "core:fmt"
import "core:strings"

// A transmitter that planes find their way with. Its lines start with N, see airports.odin.
Beacon :: struct {
	kind:      Beacon_Kind,
	code:      string, // it also sends this in Morse code, so that pilots know that it's the right one
	name:      string,
	frequency: f64, // Hz
	location:  earth.Location, // the height is 0
}

Beacon_Kind :: enum u8 {
	VOR,     // tells in which direction from it you are
	VOR_DME, // also how far away
	NDB,     // sends the same to all sides, so a plane can only find out where it comes from
}

BEACON_NAMES :: [Beacon_Kind]string{.VOR = "VOR", .VOR_DME = "VOR-DME", .NDB = "NDB"}

// The strings point into `text`.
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
