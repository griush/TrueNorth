/*
Circular arcs, the primitive for roads and painted lines.
*/
module arcs;

// Position relative to an arc.
public struct On_Road {
	public float  across;   // m, signed distance to the centerline, positive to the right
	public float2 outward;  // gradient of `across`
	public float  part;     // arc parameter, 0 at the start to 1 at the end
	public float  chord;    // m, chord length
	public bool   beyond;   // past the end point
};

/*
For `bend` = 0 the arc is a line, and close to it the radius reaches thousands of km, beyond f32 precision. The equation is therefore multiplied by
4 * bend, which keeps all terms bounded.

	x, y:    along the chord from a to b, and to the left of it
	circle:  bend * (x² - L * x + y²) * 4 - 2 * (1 - bend²) * L * y = 0
*/
public On_Road on_arc(float2 p, float4 ends, float bend) {
	float2 chord = ends.zw - ends.xy;
	float  size  = max(length(chord), 1e-3);
	float2 along = chord / size, left = float2(-along.y, along.x);
	float2 q     = float2(dot(p - ends.xy, along), dot(p - ends.xy, left));
	float  square = bend * bend;
	// The tangent is (c, -s) at `a`, and (c, s) at `b`.
	float  c = (1 - square) / (1 + square), s = 2 * bend / (1 + square);
	float  after = q.x * c - q.y * s, before = (size - q.x) * c - q.y * s;

	On_Road on;
	float2 out_;
	on.beyond = after < 0 || before < 0;
	if (on.beyond) {
		// Round caps.
		out_      = after < 0 ? q : q - float2(size, 0);
		on.across = max(length(out_), 1e-4);
		out_     /= on.across;
	} else {
		out_ = float2(4 * bend * (q.x - size / 2), 4 * bend * q.y - (1 - square) * size);
		float away = length(out_);
		on.across  = (4 * bend * (dot(q, q) - size * q.x) - 2 * (1 - square) * size * q.y) / (away + (1 + square) * size);
		out_      /= away;
	}
	on.outward  = along * out_.x + left * out_.y;
	on.part     = saturate(after / max(after + before, 1e-4));
	on.chord    = size;
	return on;
}
