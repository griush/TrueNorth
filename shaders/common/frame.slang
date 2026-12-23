module frame;

public static const int SHADOW_LEVELS = 4;
public static const int SHADOW_PIXELS = 1024; // width and height of the textures below

// A square of land. Its textures are explained in shaders/shadow.slang.
public struct Shadow_Level {
	public float3 center; // relative to the camera
	public float  size;   // meters
	public uint   heights;
	public uint   shadow;
};

// Must match shadows.odin.
public struct Shadows {
	// The squares are all on the same flat plane, and heights are measured from it.
	public float3 east;
	public float3 north;
	public float3 up;
	public float2 sun_across;   // direction to the Sun on that plane, east and north
	public float2 sun_slopes;   // meters that light goes down for each meter across, from the top and the bottom of the Sun
	public Shadow_Level levels[SHADOW_LEVELS];

	public float3 plane_center; // relative to the camera
	public float3 plane_right;  // these two are at right angles to the direction of the Sun
	public float3 plane_up;
	public float  plane_radius; // meters, of a ball around the plane
	public uint   plane_map;

	public uint   show_terrain;
	public uint   show_plane;
};

// What all shaders need to know about this frame. Must match Frame_Constants in scene.odin.
// All positions are relative to the camera, and all directions are in Earth-fixed axes.
public struct Frame_Constants {
	public float4x4 camera;
	public float4   stars_rotation; // quaternion, from the star catalog's axes to ours
	public float3   right;          // to the right edge of the screen, at 1 meter from the camera
	public float    near;
	public float3   up;             // to the top edge
	public float    height;         // of the camera above sea level
	public float3   forward;
	public float    screen_height;  // pixels
	public float2   screen_size;

	// See atmosphere.slang and earth.slang for what these are.
	public float3   stretched_up;
	public float    stretched_radius;
	public float    stretched_height;
	public float    surface_term;

	// The camera's place on the map, for the grid.
	public float3   east;
	public float3   local_up;
	public float3   from_axis;      // direction away from the Earth's axis
	public float    axis_distance;  // of the point at sea level below the camera
	public float    normal_radius;
	public float    sin_latitude;
	public float    cos_latitude;
	public float2   map_fine;       // longitude and latitude in degrees, within a square of 0.01 degrees
	public float2   map_coarse;     // the same, within 10 degrees

	public float3   sun_direction;
	public float    moon_light;     // compared to sunlight
	public float3   moon_direction;
	public float    moon_size;      // sine of its radius as an angle
	public float4   moon_rotation;  // to the Moon's own axes
	public uint     moon_map;       // texture: longitude goes right, latitude up
	public float    moon_brightness;

	public float    season;         // 1 when the north has most snow (February), -1 when the south has (August)
	public float3   noise_offset;   // the camera's position, within one period of noise.slang

	public float2   place;          // longitude and latitude of the camera, in degrees
	public uint     colors;         // texture, see terrain/colors.odin

	public float3  *sunlight;       // table, see sunlight_at in atmosphere.slang
	public float3  *skylight;       // the same, for sky_at
	public uint     sea_grid;       // draw lines on it
	public Shadows *shadows;        // see `sun_visible` in shadow.slang
};

// Rotates `v` by quaternion `q`: the usual q * v * conjugate(q), simplified.
public float3 rotate(float4 q, float3 v) {
	float3 t = 2 * cross(q.xyz, v);
	return v + q.w * t + cross(q.xyz, t);
}
