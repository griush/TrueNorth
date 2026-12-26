/*
Arcs of circles, which roads and painted lines are made of.
*/
module arcs;

// Where a place is compared to an arc.
public struct On_Road {
	public float  across;   // m from the center line, positive to the right
	public float2 outward;  // the direction in which that grows
	public float  part;     // from 0 at its start to 1 at its end
	public float  chord;    // m from its start to its end, in a straight line
	public bool   beyond;   // after its end
};

/*
With `bend` = 0 it's a straight line, and close to that a circle can have a radius of thousands of kilometers, which is
too much for 32 bits. So everything here is multiplied by 4 * bend, and then nothing gets large.

	x, y:    along the straight line from a to b, and to the left of it
	circle:  bend * (x² - L * x + y²) * 4 - 2 * (1 - bend²) * L * y = 0
*/
public On_Road on_arc(float2 p, float4 ends, float bend) {
	float2 chord = ends.zw - ends.xy;
	float  size  = max(length(chord), 1e-3);
	float2 along = chord / size, left = float2(-along.y, along.x);
	float2 q     = float2(dot(p - ends.xy, along), dot(p - ends.xy, left));
	float  square = bend * bend;
	// The direction of the road at `a` is (c, -s), and at `b` it's (c, s).
	float  c = (1 - square) / (1 + square), s = 2 * bend / (1 + square);
	float  after = q.x * c - q.y * s, before = (size - q.x) * c - q.y * s;

	On_Road on;
	float2 out_;
	on.beyond = after < 0 || before < 0;
	if (on.beyond) {
		// The ends are round.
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
