module frame;

public static const int SHADOW_LEVELS = 4;
public static const int SHADOW_PIXELS = 1024; // size of the textures below

// One terrain shadow cascade. For the textures see shaders/shadow.slang.
public struct Shadow_Level {
	public float3 center; // camera-relative
	public float  size;   // m
	public uint   heights; // height, and signed distance to the coastline in m, negative in the sea
	public uint   shadow;
};

// Texture coordinates. `at` is -0.5 to 0.5, east and north.
public float2 level_uv(float2 at) { return float2(0.5 + at.x, 0.5 - at.y); }

// Must match shadows.odin.
public struct Shadows {
	// All cascades share a tangent plane, which is the reference for heights.
	public float3 east;
	public float3 north;
	public float3 up;
	public float2 sun_across;   // horizontal direction to the Sun on that plane, east and north
	public float2 sun_slopes;   // descent of the light per horizontal meter, for the upper and the lower limb of the Sun
	public Shadow_Level levels[SHADOW_LEVELS];

	public float3 plane_center; // of the aircraft, camera-relative
	public float3 plane_right;  // basis perpendicular to the direction of the Sun
	public float3 plane_up;
	public float  plane_radius; // m, bounding sphere of the aircraft
	public uint   plane_map;

	public uint   show_terrain;
	public uint   show_plane;
};

public static const int WAVE_SQUARES = 3;
public static const int WAVE_PIXELS  = 256; // size of the textures below

// One periodic ocean cascade. For the textures see shaders/waves.slang.
public struct Wave_Square {
	public float2 start;   // camera position in the cascade, 0 to 1
	public float  size;    // m
	public uint   offsets;
	public uint   slopes;
};

// Must match Sea in sea.odin.
public struct Sea {
	public Wave_Square squares[WAVE_SQUARES];
	public float  time;        // s
	public float  wave_height; // m, significant wave height: mean height of the highest third of the waves
	public float  roughness;   // slope variance of ripples below the resolution of the cascades, as in Wave_Surface
	public float  reach;       // m, extent of the displaced mesh. Beyond it, water is shaded on the terrain.
	public uint   mirror;      // sky reflection texture, see shaders/sky_mirror.slang
	public float  use_mirror;  // 0 in space, where the reflection image is not applicable
	public float2 foam_start;  // m, camera position in the foam pattern, see `foam_nets`
};

// Weather in one cell of the map. Must match clouds.odin.
public struct Cloud_Cell {
	public float cover;
	public float thickness; // m
	public float layered;   // stratus fraction
	public float flat;      // stratocumulus fraction of the remainder
};

// Cloud state, see cloud_field.slang. Must match Clouds_Data in clouds.odin.
public struct Clouds {
	public float4x4 last_camera; // Frame_Constants.camera of the previous frame
	public Cloud_Cell *cells;    // CLOUD_CELLS², periodic
	public uint   *planet;       // PLANET_SIZE, from the north to the south pole: cover, stratus fraction, thickness and cirrus, 8 bits each
	public float2 place;      // camera position on the map
	public int2   square;     // the same, as a cell of the thermal grid
	public float2 in_square;  // position within that cell, in m
	public float  lives;      // elapsed weather time, in thermal life cycles
	public float  cover;      // 0 to 1
	public float  base;       // m MSL
	public float  thickness;  // m, maximum
	public float  rough;      // noise amplitude
	public float  overcast;   // 0 for direct sunlight on most of the ground, 1 for a closed layer
	public float  rising;     // m, vertical noise offset
	public float  high;       // cirrus cover at 9 km, 0 to 1
	public float2 high_moved; // m
	public float2 high_wind;  // wind direction
	public uint   map;        // texture indices
	public uint   shadow;
	public uint   shape;      // 3D
	public uint   detail;
	public float3 camera_moved; // since the previous frame, relative to the air mass
};

// Must match air.odin.
public static const int3 AIR_GRID  = int3(240, 135, 32);
public static const int2 AIR_TILES = int2(8, 4); // atlas layout of the depth slices
public static const int2 SKY_SIZE  = int2(384, 192);

// Must match Ground_Material in materials.odin.
public struct Material {
	public float3 average;    // mean albedo
	public uint   color;      // texture indices
	public uint   normal;
	public float  repeats;    // per quad of 19 m
	public float  largest;    // maximum scale level, see `sample_material`
	public uint   orm;        // occlusion, roughness and metalness, or 0xFFFFFFFF if they are constant
	public float3 average_orm;
	public uint   _;
};

// Cascaded shadow maps for trees and buildings: orthographic depth from the direction of the Sun. The first cascade is centered at the camera, and each of
// the others covers a larger area at a lower resolution. See near_shadows.odin.
public struct Near_Shadow {
	public float3 center; // camera-relative
	public float  half_size;
	public uint   map;
};
public static const float NEAR_SHADOW_DEPTH = 9000; // m, half depth range

public struct Near_Shadows {
	public uint        show;
	public float3      right, up; // basis of the maps
	public Near_Shadow maps[3];
};

// Cascaded top-view maps of street lamp illuminance. The first is centered at the camera, and each of the others covers a larger area at a lower
// resolution. See lights.odin.
public struct Lamp_Map {
	public float3 center; // camera-relative
	public float3 east, north, up; // basis of the map
	public float  half_size; // m
	public uint   texture;   // illuminance of white and of sodium lamps, and `LAMP_HEIGHTS` times the height of the lit surface
};
public static const int   LAMP_MAPS       = 3;
public static const float LAMP_MAP_PIXELS = 1024;

// A landing or taxi light, see `beams_at` in lamps.slang.
public struct Beam {
	public float3 position; // camera-relative
	public float3 forward, right;
	public float2 spread;   // tangents of half the width and height, where a tenth of the intensity remains
	public float3 candela;  // in the middle
};
public static const int MOST_BEAMS = 8;

public struct Lamps {
	public uint     show;
	public Lamp_Map maps[LAMP_MAPS];
	public uint     beam_count;
	public Beam     beams[MOST_BEAMS];
};

// The previous frame, for screen-space reflections. See reflections.odin.
public struct Reflections {
	public float4x4 last_camera; // Frame_Constants.camera of that frame, without jitter
	public float3   moved;       // of the camera since then
	public float    near;
	public uint     image, depth, adapted; // texture indices
	public uint     valid;
};

// Per-frame constants for all shaders. Must match Frame_Constants in scene.odin. Positions are camera-relative, and directions are in Earth-fixed axes.
public struct Frame_Constants {
	public float4x4 camera;
	public float4   stars_rotation; // quaternion, from J2000 to Earth-fixed axes
	public float3   right;          // extent to the right edge of the screen at a depth of 1 m
	public float    near;
	public float3   up;             // extent to the top edge
	public float    height;         // m MSL, of the camera
	public float3   forward;
	public float    screen_height;  // px
	public float2   screen_size;

	// See atmosphere.slang.
	public float3   stretched_up;
	public float    stretched_radius;
	public float    stretched_height;
	public float    surface_term;

	// Local basis at the camera, and its geographic position. See `map_offset` in map.slang.
	public float3   east;
	public float3   local_up;
	public float3   north;
	public float3   from_axis;      // pointing away from the Earth's axis
	public float    axis_distance;  // of the point at sea level below the camera
	public float    normal_radius;
	public float    sin_latitude;
	public float    cos_latitude;

	public float3   sun_direction;
	public float    moon_light;     // relative to sunlight
	public float3   moon_direction;
	public float    moon_size;      // sine of the angular radius
	public float4   moon_rotation;  // to selenographic axes
	public uint     moon_map;       // texture: longitude to the right, latitude up
	public float    moon_brightness;
	public float3   moon_place;     // m, camera-relative
	public float    sun_size;       // radians, angular radius
	public uint     eclipse;        // 1 during a solar eclipse anywhere on Earth, see `sun_left` in atmosphere.slang
	public float3   shadow_moon;     // lunar eclipse: from the shadow axis to the center of the Moon, in m
	public float    shadow_umbra;    // m, radius of the umbra at the distance of the Moon
	public float    shadow_penumbra; // m, radius of the penumbra, or 0 without an eclipse

	public float    season;         // 1 at the maximum snowpack in the north (February), -1 at that in the south (August)
	public float3   noise_offset;   // camera position within one period of noise.slang

	public float2   place;          // longitude and latitude of the camera, in degrees
	public uint     colors;         // texture index, see terrain/colors.odin
	public uint     city_lights;    // night lights texture, see `city_light` in atmosphere.slang

	public float3  *sunlight;       // lookup table, see sunlight_at in atmosphere.slang
	public float3  *skylight;       // lookup table for sky_at
	public float3  *shadow_light;   // lookup table, see `earth_shadow` in sky.slang
	public Shadows *shadows;        // see `sun_visible` in shadow.slang
	public Sea     *sea;
	public Clouds  *clouds;

	// Precomputed aerial perspective, see atmosphere.slang.
	public float    air_reach;      // m, or 0 if disabled, as in space
	public uint     air_light;      // texture indices
	public uint     air_passed;
	public uint     air_sky;
	public float    air_scale;      // scale factor for the in-scattering images, as night radiance is below the 16-bit range
	public float    view_middle;    // azimuth of the camera, in radians from north to east
	public float    view_width;     // horizontal half-angle of the view
	public float    beams;          // strength of crepuscular rays below clouds
	public float    haze;           // aerosol density, 1 is a very clear day
	public uint     adapted;        // texture index, see exposure.slang
	public float2   shift;          // TAA jitter in screen units, 0 if disabled. See antialias.slang.
	public float   *snow;           // see snow_line in ground_color.slang
	public float    snow_shift;     // m
	public uint     noise;          // 3D texture index, see noise.slang
	public uint     tile_colors;    // atlas of tile albedos, see `tile_color` in terrain.slang
	public Material *materials;     // see ground_material.slang
	public Near_Shadows *near_shadows;
	public Lamps *lamps;            // see lamps.slang
	public float    lamp_reach;     // m, see `lamp_part`
	public float    tree_reach;     // m, draw distance of trees. Beyond it, only the terrain color is visible.
	public float    homes_lit, offices_lit; // lit fraction of the windows, 0 to 1
	public float    seconds;        // for blinking lights, periodic with one hour
	public float    tint;           // weight of the satellite albedo on materials, 0 to 1
	public Reflections *reflections; // see reflections.slang
};

// For shaders without other constants.
public struct Only_Frame {
	public Frame_Constants *frame;
};

public static const float EARTH_RADIUS = 6371000; // m, mean radius
public static const float SUN_SIZE     = 0.00465; // radians, mean angular radius

// Rotates `v` by the unit quaternion `q`: q * v * conjugate(q), simplified.
public float3 rotate(float4 q, float3 v) {
	float3 t = 2 * cross(q.xyz, v);
	return v + q.w * t + cross(q.xyz, t);
}
