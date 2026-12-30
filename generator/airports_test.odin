package generator

import "../airports"
import "../earth"
import "core:testing"

@(test)
test_runway_is_lit :: proc(t: ^testing.T) {
	make_runway :: proc(length: f64, surface: airports.Surface) -> (r: airports.Runway) {
		r.ends[1].location = earth.location_degrees(0, length / 111_319.5, 0)
		r.width, r.surface = 30, surface
		return
	}
	testing.expect(t, runway_is_lit(make_runway(1600, .Asphalt), "", false))
	testing.expect(t, runway_is_lit(make_runway(1250, .Concrete), "", true))
	testing.expect(t, !runway_is_lit(make_runway(1250, .Asphalt), "", false))
	testing.expect(t, !runway_is_lit(make_runway(900, .Asphalt), "", true))
	testing.expect(t, !runway_is_lit(make_runway(1600, .Grass), "", true))
	// The tag has priority.
	testing.expect(t, runway_is_lit(make_runway(600, .Grass), "yes", false))
	testing.expect(t, !runway_is_lit(make_runway(3000, .Asphalt), "no", true))
}
