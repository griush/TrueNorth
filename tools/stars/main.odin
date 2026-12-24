/*
Converts the Yale Bright Star Catalogue, 5th edition (Hoffleit & Warren, 1991), to assets/sky/stars.bin.
It has every star that is visible with the naked eye. Only needed to make that file again:

	curl -O http://tdc-www.harvard.edu/catalogs/bsc5.dat.gz && gunzip bsc5.dat.gz
	odin run tools/stars -- bsc5.dat assets/sky/stars.bin
*/
package stars

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Must match Star in scene.odin.
Star :: struct {
	direction: [3]f32, // J2000 equatorial axes
	magnitude: f32,    // brightness as seen from the Earth. Lower is brighter, and 5 less is 100 times brighter.
	color:     [3]f32, // linear, the largest is 1
}

// Stars move relative to each other. The catalog has positions for 2000, and we move them to this year.
YEAR :: 2026

main :: proc() {
	if len(os.args) != 3 {
		fmt.eprintln("usage: stars <bsc5.dat> <output>")
		os.exit(1)
	}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", os.args[1], err)
		os.exit(1)
	}

	stars: [dynamic]Star
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		// A few entries turned out not to be stars, and have no position.
		hours, ok := number(line, 76, 77)
		if !ok { continue }
		magnitude := number(line, 103, 107) or_continue
		minutes, _ := number(line, 78, 79)
		seconds, _ := number(line, 80, 83)
		ra := (hours + minutes / 60 + seconds / 3600) * 15 * math.RAD_PER_DEG

		degrees, _     := number(line, 85, 86)
		arcminutes, _  := number(line, 87, 88)
		arcseconds, _  := number(line, 89, 90)
		dec := (degrees + arcminutes / 60 + arcseconds / 3600) * math.RAD_PER_DEG
		if line[84-1] == '-' { dec = -dec }

		// Arcseconds per year. The one in right ascension is already multiplied by cos(dec).
		motion_ra, _  := number(line, 149, 154)
		motion_dec, _ := number(line, 155, 160)
		ARCSEC :: math.RAD_PER_DEG / 3600
		ra  += motion_ra  * (YEAR - 2000) * ARCSEC / math.cos(dec)
		dec += motion_dec * (YEAR - 2000) * ARCSEC

		blue_minus_visual, has_color := number(line, 110, 114)
		if !has_color { blue_minus_visual = 0.6 } // like the Sun

		append(&stars, Star{
			direction = {f32(math.cos(dec) * math.cos(ra)), f32(math.cos(dec) * math.sin(ra)), f32(math.sin(dec))},
			magnitude = f32(magnitude),
			color     = color_from_temperature(temperature(blue_minus_visual)),
		})
	}

	if write_err := os.write_entire_file(os.args[2], slice.to_bytes(stars[:])); write_err != nil {
		fmt.eprintln("cannot write", os.args[2], write_err)
		os.exit(1)
	}
	fmt.println(len(stars), "stars")
}

// Columns as in the catalog's documentation: starting at 1, including the last.
number :: proc(line: string, first, last: int) -> (value: f64, ok: bool) {
	if len(line) < last { return }
	return strconv.parse_f64(strings.trim_space(line[first-1:last]))
}

// In kelvin, from how much more blue than yellow light a star gives. (Ballesteros, 2012)
temperature :: proc(blue_minus_visual: f64) -> f64 {
	x := 0.92 * blue_minus_visual
	return 4600 * (1 / (x + 1.7) + 1 / (x + 0.62))
}

// The color of something glowing at this temperature: Planck's law at one wavelength for each channel,
// relative to the Sun, which we call white.
color_from_temperature :: proc(kelvin: f64) -> [3]f32 {
	planck :: proc(wavelength, kelvin: f64) -> f64 {
		return 1 / (math.exp(0.0143877 / (wavelength * kelvin)) - 1)
	}
	color: [3]f64
	for wavelength, i in ([3]f64{610e-9, 550e-9, 465e-9}) {
		color[i] = planck(wavelength, kelvin) / planck(wavelength, 5800)
	}
	color /= max(color.r, color.g, color.b)
	return {f32(color.r), f32(color.g), f32(color.b)}
}
