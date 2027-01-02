# TrueNorth

An open source flight simulator for Linux and Windows, written in Odin.

Global terrain, celestial data, 3D models and input device profiles are in a separate repository, [essentials](https://github.com/griush/essentials), and are installed at runtime with the Asset Manager (F8) or `truenorth assets install all`. They are optional. Without them, the planet is rendered as sea only, without stars, and joysticks and gamepads have no default bindings.

To build it, run `./build.sh run`, or `build.bat run` on Windows. The Lua library comes with Odin, but is stored with Git LFS. In a git checkout of Odin without it, linking fails with "file format not recognized", and `git lfs pull --include="vendor/lua/5.4/**"` there downloads it.

## Data directory

`data/` is not part of the repository. It is optional: without it, no assets are loaded, and the Asset Manager (F8) creates it on installation, on Linux in `~/.local/share/truenorth`. It is resolved in this order:

1. `$TRUENORTH_DATA/data`. If `TRUENORTH_DATA` is set, no other location is searched. `./build.sh run` sets it to the source directory.
2. On Windows, `data` next to the executable. On Linux, `~/.local/share/truenorth/data`, `/usr/local/share/truenorth/data` and `/usr/share/truenorth/data`.

Contents:

- `data/devices`: default input bindings of joysticks and gamepads. Each device is a separate asset. Those of the keyboard are embedded in the executable, from `keyboard.ini`. Bindings saved in the simulator are written to `~/.config/truenorth/devices` (`data/settings/devices` on Windows), and take precedence. Those saved for a single aircraft are in a subdirectory with the name of its directory, with one file per device, and take precedence over both.
- `data/aircraft`: aircraft, each in its own directory with an `aircraft.lua`, in the format documented in `aircraft/api.lua`. They are installed by copying them here, and F1 lists those found with their variants, or the error in their files. Selecting a variant there puts it at the start position. The Diamond DA40 NG is selected at the start, if installed. With an airframe and masses it has physics. Otherwise it is only parked, with a free camera: WASD and QE to move, Left Shift to go faster, and the right mouse button to look around. C switches between the camera that follows the aircraft, the cockpit, if it has an interior, and the free one. In the cockpit, the right mouse button looks around, the wheel zooms, and Backspace resets both.
- `data/packs`: ground materials and 3D models with their textures. All `.pack` files are loaded. `default.pack` is overwritten by updates, so custom models should use a separate pack. Contents are selected only by their tags, never by name, so any pack can replace the default one. Packs can be inspected and edited with F7, including glTF import. Materials are physically based: albedo, normals, occlusion, roughness and metalness. Meshes without a material get a gray one. Materials with alpha are imported as foliage if "Foliage" is checked. Otherwise, the glTF alpha mode `MASK` is a cutout, and `BLEND` or `KHR_materials_transmission` is glass. Models with only opaque materials get continuous LOD, computed on import. If `TRUENORTH_ESSENTIALS` is set, changes are also written to that checkout.
- `data/earth` and `data/sky`: global terrain, vegetation zones, star catalogue and lunar map.
- `data/index.txt`: installed asset versions, used by the Asset Manager.
- `data/terrain`: detailed terrain regions, see below. On Linux, `~/.local/share/truenorth/terrain` is also searched, and is the output directory of installed builds.
- `data/cache`: download cache of the terrain generator (`~/.cache/truenorth` for installed builds). It can be deleted safely.
