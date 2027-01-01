---@meta

-- Interface for aircraft, version 1. This file is not executed: it documents the format, and provides completion in editors with the Lua language
-- server. To use it, add to .luarc.json in the directory of the aircraft:
--
--     { "runtime.version": "Lua 5.4", "workspace.library": ["/path/to/TrueNorth/aircraft/api.lua"] }
--
-- The files are executed once, when the aircraft is read. The functions of string, table, math and utf8 are available, and most basic ones, but no files,
-- modules or metatables. print writes to the terminal.

-- The files that describe an aircraft. All are .lua files. All paths, in any file, are relative to the directory of the aircraft. Only aircraft.lua,
-- the exterior, the airframe, the mass and the engine are read for now, so the contents of the others are not defined yet, but those listed must exist.
---@class Files
---@field airframe? string wings, fuselage and landing gear, see Airframe. Requires mass.
---@field mass? string mass and balance, see Mass_And_Balance
---@field engine? string engine, see Engine. Gliders have none.
---@field controls? string input actions
---@field systems? string electrical system, fuel and others
---@field exterior? string exterior model, see Exterior
---@field interior? string cockpit model and its switches

-- A variant has all files of the aircraft, except for those that it replaces.
---@class Variant: Files
---@field name string name in the menu, such as "DA40 NG"

-- The table that aircraft.lua returns:
--
--     ---@type Aircraft
--     local aircraft = {
--         api = 1,
--         name = "Diamond DA40",
--         variants = {
--             ng = { name = "DA40 NG" },
--         },
--     }
--     return aircraft
--
---@class Aircraft: Files
---@field api integer version of this interface, 1
---@field name string name of the family, such as "Diamond DA40"
---@field variants table<string, Variant> at least one. The keys identify them, and should not change.

-- The table that the exterior file returns:
--
--     ---@type Exterior
--     local exterior = {
--         model = "exterior.glb",
--     }
--     return exterior
--
-- In Blender, the nose points to +Y, up is +Z, and the units are meters. Export with "+Y Up" and "Apply Modifiers". Textures are not supported yet, only
-- the color, roughness and metalness of the materials.
---@class Exterior
---@field model string path of the .glb file

-- A position or size in meters, as { x, y, z }: x is right, y is forward and z is up, from the same origin as the exterior.
---@alias Vector number[]

-- The table that the airframe file returns. Flight characteristics are derived from it. F1 can draw it over the exterior, with "Geometry and masses".
--
-- Angles are in degrees. Only the right side is described: anything with x > 0 also exists on the left.
---@class Airframe
---@field wings table<string, Wing> all lifting surfaces, including the tail. "main" is required, and the others can have any name.
---@field fuselage Fuselage
---@field wheels table<string, Wheel> with any names. At least 3, including those on the left.
---@field full_control_speed? number m/s, above this the controls no longer deflect fully, as the forces on them are too high. Unlimited by default.
---@field flaps_time? number s, for full extension. 5 by default.

-- A surface between two edges. A vertical tail has its tip above the root.
---@class Wing
---@field root Wing_End
---@field tip Wing_End
---@field profile Profile
---@field surfaces? Surfaces up to 2

---@class Wing_End
---@field position Vector of the leading edge
---@field chord number m, from the leading to the trailing edge
---@field incidence? number angle to the fuselage, positive is leading edge up. 0 by default.

-- Of the airfoil, without the effects of the wing, which are computed.
---@class Profile
---@field max_lift number lift coefficient at the stall, without flaps
---@field drag number drag coefficient without lift
---@field zero_lift_angle? number angle of attack without lift, negative for cambered airfoils. 0 by default.
---@field lift_slope? number per radian. 6 by default.
---@field lift_drag? number additional drag coefficient per lift coefficient squared. 0.006 by default.
---@field pitching_moment? number coefficient at the quarter chord, negative is nose down. 0 by default.

---@class Surfaces
---@field aileron? Surface
---@field elevator? Surface
---@field rudder? Surface
---@field flaps? Surface

---@class Surface
---@field from number where it starts, from 0 at the root to 1 at the tip
---@field to number where it ends
---@field chord number fraction of the chord of the wing
---@field up? number largest deflection of the trailing edge upward, or to one side for a rudder. 0 by default.
---@field down? number the same downward, or to the other side
---@field slotted? boolean for slotted flaps, which stall later

---@class Fuselage
---@field drag_area Vector m², drag coefficient times area, for air from the side, the front and below. Includes the landing gear.
---@field drag_center? Vector where that drag acts. By default the center of the side view.
---@field sections Section[] 2 to 16, from front to back. They only affect stability.

---@class Section
---@field y number
---@field bottom number z of the lowest point
---@field top number z of the highest point
---@field width number m
---@field roundness? number 2 is an ellipse, which is the default. Higher values approach a rectangle.

---@class Wheel
---@field position Vector of the axle, without load
---@field radius number m
---@field travel number m, of the suspension. Its stiffness follows from the load: a third is used when standing.
---@field steering? number largest angle, with full rudder. 0 by default.
---@field brake? boolean

-- The table that the mass file returns.
---@class Mass_And_Balance
---@field masses table<string, Mass> up to 15, with any names. With the engine, they must add up to the whole aircraft, including people and fuel.

-- A box with uniform density.
---@class Mass
---@field mass number kg
---@field position Vector of its center
---@field size Vector

-- The table that the engine file returns. Only its mass is used for now.
---@class Engine: Mass
