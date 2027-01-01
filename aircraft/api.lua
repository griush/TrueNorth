---@meta

-- Interface for aircraft, version 1. This file is not executed: it documents the format, and provides completion in editors with the Lua language
-- server. To use it, add to .luarc.json in the directory of the aircraft:
--
--     { "runtime.version": "Lua 5.4", "workspace.library": ["/path/to/TrueNorth/aircraft/api.lua"] }
--
-- The files are executed once, when the aircraft is read. The functions of string, table, math and utf8 are available, and most basic ones, but no files,
-- modules or metatables. print writes to the terminal.

-- The files that describe an aircraft. All are .lua files. All paths, in any file, are relative to the directory of the aircraft. Only aircraft.lua,
-- the exterior, the airframe, the mass, the engine and the controls are read for now, so the contents of the others are not defined yet, but those listed must exist.
---@class Files
---@field airframe? string wings, fuselage and landing gear, see Airframe. Requires mass.
---@field mass? string mass and balance, see Mass_And_Balance
---@field engine? string engine, see Engine. Gliders have none.
---@field controls? string controls other than those that all aircraft have, see Controls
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
--         moving = {
--             Rudder = { surface = "rudder", axis = "z" },
--             Left_Wheel = { wheel = "main", axis = "x", side = "left" },
--             Blades = { propeller = true, axis = "y", blurred = true },
--         },
--     }
--     return exterior
--
-- In Blender, the nose points to +Y, up is +Z, and the units are meters. Export with "+Y Up" and "Apply Modifiers". Materials can
-- have a color, roughness, metalness and normal map, as PNG or JPEG of up to 4096 pixels. The color is multiplied by that of the material, so several
-- materials can share the maps. A material with an alpha below 1, or with transmission, is glass.
---@class Exterior
---@field model string path of the .glb file
---@field moving? table<string, Moving> parts that move. The keys are the names of the objects in Blender.

-- An object that turns around its origin, which must be on the hinge or axle. It moves with exactly one of surface, wheel, steering, propeller and control. Children
-- move along with their parent, such as a nose wheel with its fork.
---@class Moving
---@field surface? string name of a surface in the airframe, which defines how far it turns
---@field wheel? string name of a wheel in the airframe, to roll with it
---@field steering? string name of a wheel in the airframe, to turn left and right with it, such as its fork
---@field propeller? boolean turns with the propeller, such as its blades and spinner
---@field control? string name of a control in the controls file, such as a door
---@field angle? number degrees that it turns with the control at 1. Required with it. Seen with the axis pointing at you, positive is counterclockwise.
---@field axis "x"|"y"|"z"|"-x"|"-y"|"-z" the local axis of the object along the hinge. It must point to the right for wings and wheels, up for a rudder and steering, and forward for a propeller. If it is opposite, add the minus. Any for a control.
---@field side? "left"|"right" required if both sides move differently, such as ailerons and mirrored wheels
---@field blurred? boolean for blades: when they turn fast, they are drawn as a transparent disc. Not for the spinner, so it must be another object.

-- A position or size in meters, as { x, y, z }: x is right, y is forward and z is up, from the same origin as the exterior.
---@alias Vector number[]

-- The table that the airframe file returns. Flight characteristics are derived from it. F1 can draw it over the exterior, with "Geometry and masses".
--
-- Angles are in degrees. With mirrored = true, a wing or wheel on the right also exists on the left.
---@class Airframe
---@field wings table<string, Wing> all lifting surfaces, including the tail. "main" is required, and the others can have any name.
---@field fuselage Fuselage
---@field wheels table<string, Wheel> with any names. At least 3, including mirrored ones.
---@field full_control_speed? number m/s, above this the controls no longer deflect fully, as the forces on them are too high. Unlimited by default.
---@field flaps_time? number s, for full extension. 5 by default.

-- A surface between two edges. A vertical tail has its tip above the root.
--
-- Wings continue through the fuselage, as it carries part of their lift. So extend the edges of the visible part to x = 0, which is required for the main
-- wing. With a gap, each side would be a wing of its own, with strong vortices in the middle, in front of the tail.
---@class Wing
---@field root Wing_End
---@field tip Wing_End
---@field profile Profile
---@field surfaces? table<string, Surface> up to 4, with any names, such as "rudder"
---@field mirrored? boolean adds the left side. Required for the main wing. false by default, as for a vertical tail.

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

-- How much the inputs of the pilot move a surface, from -1 to 1. 1 is the usual direction: trailing edge up for pitch, up on the side of the turn for roll,
-- towards the turn for yaw, and down for flaps. Several are added:
--
--     elevator        { pitch = 1 }
--     aileron         { roll = 1 }
--     rudder          { yaw = 1 }
--     V-tail          { pitch = 1, yaw = 1 }
--     elevon          { pitch = 1, roll = 1 }
--     flaperon        { roll = 1, flaps = 0.5 }
--     canard          { pitch = -1 }, as its trailing edge goes down to raise the nose
---@class Inputs
---@field pitch? number including the trim
---@field roll? number
---@field yaw? number
---@field flaps? number

---@class Surface
---@field inputs Inputs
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
---@field travel number m, of the suspension. Its stiffness follows from the load: a third is used when standing, or less by a nose wheel, which must also carry the load of braking.
---@field steering? number largest angle, with full rudder. 0 by default.
---@field caster? number largest angle of a wheel that turns freely, instead of steering. The pilot then steers with the brakes, and the rudder when fast enough.
---@field brake? boolean Left and right wheels have separate brakes.
---@field mirrored? boolean adds a left wheel. false by default.

-- The table that the mass file returns.
---@class Mass_And_Balance
---@field masses table<string, Mass> up to 15, with any names. With the engine, they must add up to the whole aircraft, including people and fuel.

-- A box with uniform density.
---@class Mass
---@field mass number kg
---@field position Vector of its center
---@field size Vector

-- The table that the engine file returns: a piston engine with a fixed-pitch propeller. Without a propeller, only the mass is used.
--
-- The torque and the slipstream of a propeller pull the aircraft to one side. Real ones are rigged to fly straight in cruise, for example with a bent tab on
-- the rudder. Likewise, the deflections of ailerons and rudder for straight and level flight at cruise_speed, at 1000 m, are computed once and always added to
-- the controls. At other speeds or power settings, the pilot has to correct the rest. It doesn't affect performance or the elevator trim.
---@class Engine: Mass
---@field max_power? number W, at sea level and max_speed. Required with a propeller.
---@field max_speed? number rpm of the propeller, also if the engine has a gearbox. Required with a propeller.
---@field cruise_speed? number m/s, only for the trim of ailerons and rudder, see above. Without it, there is none.
---@field propeller? Propeller

-- It turns clockwise, as seen by the pilot.
---@class Propeller
---@field position Vector of its center
---@field blades integer
---@field radius number m
---@field pitch number m, how far it would advance per revolution without slip. Low is better for the climb, and high for the cruise.
---@field blade_chord number m, the largest
---@field inertia number kg m², including the rotating parts of the engine

-- The table that the controls file returns. All aircraft have pitch, roll, yaw, throttle, trim, brakes and flaps, so that the same settings of a joystick
-- work in all of them. This file adds others:
--
--     ---@type Controls
--     local controls = {
--         flaps = { 0, 0.5, 1 },
--         controls = {
--             door = { time = 2, keys = "L" },
--             cabin_heat = { kind = "lever", keys = "Page_Up - Page_Down rate 0.5" },
--         },
--     }
--     return controls
--
-- Pilots can bind them to any device in the Controls panel (F4), and save that for this aircraft. For now, controls only move objects of the exterior.
---@class Controls
---@field flaps? number[] positions of the flaps lever in ascending order, as a fraction of the full deflection. Thirds by default.
---@field controls? table<string, Control> up to 64. The names have only letters, digits and _, and should not change, as the settings of pilots refer to them.

-- It has a value from 0 to 1.
---@class Control
---@field kind? "switch"|"button"|"lever" a switch goes to the other end each time it is pressed, which is the default. A button returns when released. A lever stays anywhere.
---@field time? number s, to move from one end to the other. At once by default.
---@field start? number initial value. 0 by default.
---@field keys? string default keys, until the pilot saves others. For a lever, two keys for up and down, and the change per second.
