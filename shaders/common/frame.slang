module frame;

public static const int SHADOW_LEVELS = 4;
public static const int SHADOW_PIXELS = 1024; // width and height of the textures below

// A square of land. Its textures are explained in shaders/shadow.slang.
public struct Shadow_Level {
	public float3 center; // relative to the camera
	public float  size;   // meters
	public uint   heights; // and how far each point is from the coast, in meters: negative is in the sea
	public uint   shadow;
};

// Where in those textures. `at` is from -0.5 to 0.5, to the east and north.
public float2 level_uv(float2 at) { return float2(0.5 + at.x, 0.5 - at.y); }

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

public static const int WAVE_SQUARES = 3;
public static const int WAVE_PIXELS  = 256; // width and height of the textures below

// A square of water that repeats forever. Its textures are explained in shaders/waves.slang.
public struct Wave_Square {
	public float2 start;   // where the camera is in it, from 0 to 1
	public float  size;    // meters
	public uint   offsets;
	public uint   slopes;
};

// Must match Sea in sea.odin.
public struct Sea {
	public Wave_Square squares[WAVE_SQUARES];
	public float  time;        // s
	public float  wave_height; // m, from trough to crest, of the highest third of the waves: the usual way to say it
	public float  roughness;   // of the ripples that are too small for the squares, as in Wave_Surface
	public float  reach;       // m. Until there, the water is a real surface with waves. Beyond, it's only a color on the terrain.
	public uint   mirror;      // texture: the sky, see shaders/sky_mirror.slang
	public float  use_mirror;  // 0 in space, where the sky above the water isn't what is above the camera
	public float2 foam_start;  // m, where the camera is in the pattern of the foam, see `foam_nets`
};

// The weather in one square of the map. Must match clouds.odin.
public struct Cloud_Cell {
	public float cover;
	public float thickness; // m
	public float layered;   // how much of it is stratus,
	public float flat;      // and how much of the rest stratocumulus instead of cumulus
};

// Where the clouds are, explained in cloud_field.slang. Must match Clouds_Data in clouds.odin.
public struct Clouds {
	public float4x4 last_camera; // Frame_Constants.camera of the last frame
	public Cloud_Cell *cells;    // CLOUD_CELLS² of them, that repeat like the map
	public uint   *planet;       // PLANET_SIZE, from the north pole to the south pole: cover, layered, thickness and thin ones, 8 bits each
	public float2 place;      // of the camera on the map
	public int2   square;     // the same, as a square of the grid of thermals
	public float2 in_square;  // and meters in that one
	public float  lives;      // how long the weather exists, in lives of a thermal
	public float  cover;      // 0 to 1
	public float  base;       // m above the sea
	public float  thickness;  // m, of the tallest
	public float  rough;      // how much the noise changes their shape
	public float  overcast;   // 0 when most of the ground is in the light, 1 when the whole sky is gray
	public float  rising;     // m, how far the noise moved up
	public float  high;       // how many thin clouds there are at 9 km, 0 to 1
	public float2 high_moved; // m
	public float2 high_wind;  // direction
	public uint   map;        // textures
	public uint   shadow;
	public uint   shape;      // 3D
	public uint   detail;
	public float3 camera_moved; // since the last frame, relative to the clouds
};

// Must match air.odin.
public static const int3 AIR_GRID  = int3(240, 135, 32);
public static const int2 AIR_TILES = int2(8, 4); // how its layers are next to each other in a texture
public static const int2 SKY_SIZE  = int2(384, 192);

// Must match Ground_Material in ground.odin.
public struct Material {
	public float3 average;    // color
	public uint   color;      // textures
	public uint   normal;
	public float  repeats;    // for each quad of 19 m
	public float  largest;    // see `sample_material`
	public uint   _;
};

// The shadows of trees and buildings: how far each point is from the Sun, in a square that faces it. The first is around the camera, and each
// of the others is larger, with less detail. See near_shadows.odin.
public struct Near_Shadow {
	public float3 center; // relative to the camera
	public float  half_size;
	public uint   map;
};
public static const float NEAR_SHADOW_DEPTH = 9000; // m, from the center to both sides

public struct Near_Shadows {
	public uint        show;
	public float3      right, up; // of the maps
	public Near_Shadow maps[3];
};

// How much light street lamps give to the ground, as seen from above. The first is around the camera, and each of the others is larger, with
// less detail. See lights.odin.
public struct Lamp_Map {
	public float3 center; // relative to the camera
	public float3 east, north, up; // of the map
	public float  half_size; // m
	public uint   texture;   // light of white lamps, of orange ones, and `LAMP_HEIGHTS` times the height of what they light up
};
public static const int   LAMP_MAPS       = 3;
public static const float LAMP_MAP_PIXELS = 1024;

public struct Lamps {
	public uint     show;
	public Lamp_Map maps[LAMP_MAPS];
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

	// See atmosphere.slang for what these are.
	public float3   stretched_up;
	public float    stretched_radius;
	public float    stretched_height;
	public float    surface_term;

	// Directions at the camera, and its place on the map. See `map_offset` in map.slang.
	public float3   east;
	public float3   local_up;
	public float3   north;
	public float3   from_axis;      // direction away from the Earth's axis
	public float    axis_distance;  // of the point at sea level below the camera
	public float    normal_radius;
	public float    sin_latitude;
	public float    cos_latitude;

	public float3   sun_direction;
	public float    moon_light;     // compared to sunlight
	public float3   moon_direction;
	public float    moon_size;      // sine of its radius as an angle
	public float4   moon_rotation;  // to the Moon's own axes
	public uint     moon_map;       // texture: longitude goes right, latitude up
	public float    moon_brightness;
	public float3   moon_place;     // relative to the camera, in meters
	public float    sun_size;       // radians, from the center to the edge
	public uint     eclipse;        // 1 if the Moon hides the Sun somewhere on the Earth, see `sun_left` in atmosphere.slang
	public float3   shadow_moon;     // in a lunar eclipse: from the middle of the Earth's shadow to the center of the Moon, in meters
	public float    shadow_umbra;    // m, from the middle to the edge of the part where the Earth hides all of the Sun
	public float    shadow_penumbra; // the same for where it hides a piece, or 0 without an eclipse

	public float    season;         // 1 when the north has most snow (February), -1 when the south has (August)
	public float3   noise_offset;   // the camera's position, within one period of noise.slang

	public float2   place;          // longitude and latitude of the camera, in degrees
	public uint     colors;         // texture, see terrain/colors.odin
	public uint     city_lights;    // the same for the night, see `city_light` in atmosphere.slang

	public float3  *sunlight;       // table, see sunlight_at in atmosphere.slang
	public float3  *skylight;       // the same, for sky_at
	public float3  *shadow_light;   // table, see `earth_shadow` in sky.slang
	public Shadows *shadows;        // see `sun_visible` in shadow.slang
	public Sea     *sea;
	public Clouds  *clouds;

	// The air in front of what is on the screen, explained in atmosphere.slang.
	public float    air_reach;      // m, or 0 if there is no such thing in this frame, as in space
	public uint     air_light;      // textures
	public uint     air_passed;
	public uint     air_sky;
	public float    air_scale;      // light in the first and the last is this many times as bright, as nights are too dark for 16 bits
	public float    view_middle;    // direction where the camera looks, in radians from north to east
	public float    view_width;     // and how far the screen goes to both sides
	public float    beams;          // how much humid air below clouds shows the beams of sunlight in it
	public float    haze;           // how much dust and droplets there are, 1 is a very clear day
	public uint     adapted;        // texture, see exposure.slang
	public float2   shift;          // of the camera for smooth edges, as a part of the screen. 0 without them. See antialias.slang.
	public float   *snow;           // see snow_line in ground_color.slang
	public float    snow_shift;     // m
	public uint     noise;          // 3D texture, see noise.slang
	public uint     tile_colors;    // texture with the colors of all tiles, see `tile_color` in terrain.slang
	public Material *materials;     // see ground_material.slang
	public Near_Shadows *near_shadows;
	public Lamps *lamps;            // see lamps.slang
	public float    lamp_reach;     // m, see `lamp_part`
	public float    tree_reach;     // m. Further away there are no trees, only their color.
	public float    homes_lit, offices_lit; // how many of their windows, from 0 to 1
	public float    seconds;        // for what blinks. Starts again every hour.
	public float    tint;           // how much the satellite changes the color of materials, from 0 to 1
};

// For shaders that need nothing else.
public struct Only_Frame {
	public Frame_Constants *frame;
};

public static const float EARTH_RADIUS = 6371000; // meters, on average
public static const float SUN_SIZE     = 0.00465; // radians, from the center to the edge, on average

// Rotates `v` by quaternion `q`: the usual q * v * conjugate(q), simplified.
public float3 rotate(float4 q, float3 v) {
	float3 t = 2 * cross(q.xyz, v);
	return v + q.w * t + cross(q.xyz, t);
}
