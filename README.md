# TrueNorth

An open source flight simulator for Linux and Windows, written in Odin.

Requirements: [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), GLFW (included with Odin on Windows), and a GPU with Vulkan 1.3. On Windows, Odin also requires the Microsoft C++ build tools.

The engine, [Forge](https://github.com/griush/forge), is a git submodule in `forge/`:

```sh
git submodule update --init   # after cloning, and after pulling submodule updates
```

Global terrain, celestial data, 3D models and input device profiles are in a separate repository, [essentials](https://github.com/griush/essentials), and are installed at runtime with the Asset Manager (F8) or `truenorth assets install all`. They are optional. Without them, the planet is rendered as sea only, without stars, and joysticks and gamepads have no default bindings.

## Building

```sh
./build.sh run           # debug build, and run
./build.sh release run   # optimized build
./build.sh test          # run the tests
```

To create a distribution, without assets:

```sh
./build.sh bundle    # in build/truenorth
```

Installation on Linux includes a desktop entry. The default `PREFIX` is `~/.local`. To run a bundle without installation, set `TRUENORTH_DATA` to its directory.

```sh
./build.sh install
./build.sh uninstall    # preserves assets, generated terrain and settings
```

On Windows, `build.bat` accepts the same arguments, except for `install` and `uninstall`: the bundle is portable, and stores all data in its own directory. To upgrade, copy `data\terrain` and `data\settings` to the new bundle.

## Command line

```sh
truenorth                  # start the simulator
truenorth terrain ...      # generate detailed terrain, see below
truenorth assets ...       # manage assets, see below
truenorth help
```

The development executable is `build/truenorth-dev`.

## Data directory

`data/` is not part of the repository. It is optional: without it, no assets are loaded, and the Asset Manager (F8) creates it on installation, on Linux in `~/.local/share/truenorth`. It is resolved in this order:

1. `$TRUENORTH_DATA/data`. If `TRUENORTH_DATA` is set, no other location is searched. `./build.sh run` sets it to the source directory.
2. On Windows, `data` next to the executable. On Linux, `~/.local/share/truenorth/data`, `/usr/local/share/truenorth/data` and `/usr/share/truenorth/data`.

Contents:

- `data/devices`: default input bindings of joysticks and gamepads. Each device is a separate asset. Those of the keyboard are embedded in the executable, from `keyboard.ini`. Bindings saved in the simulator are written to `~/.config/truenorth/devices` (`data/settings/devices` on Windows), and take precedence.
- `data/packs`: ground materials and 3D models with their textures. All `.pack` files are loaded. `default.pack` is overwritten by updates, so custom models should use a separate pack. Contents are selected only by their tags, never by name, so any pack can replace the default one. Packs can be inspected and edited with F7, including glTF import. Materials are physically based: albedo, normals, occlusion, roughness and metalness. Meshes without a material get a gray one. Materials with alpha are imported as foliage if "Foliage" is checked. Otherwise, the glTF alpha mode `MASK` is a cutout, and `BLEND` or `KHR_materials_transmission` is glass. Models with only opaque materials get continuous LOD, computed on import. If `TRUENORTH_ESSENTIALS` is set, changes are also written to that checkout.
- `data/earth` and `data/sky`: global terrain, vegetation zones, star catalogue and lunar map.
- `data/index.txt`: installed asset versions, used by the Asset Manager.
- `data/terrain`: detailed terrain regions, see below. On Linux, `~/.local/share/truenorth/terrain` is also searched, and is the output directory of installed builds.
- `data/cache`: download cache of the terrain generator (`~/.cache/truenorth` for installed builds). It can be deleted safely.

## Assets

The Asset Manager (F8) installs and updates the files of [essentials](https://github.com/griush/essentials) without git. It requires `curl`. "Fetch" retrieves the index and compares it to the installed files, which can then be installed, updated or removed individually or in bulk. Changes are applied at runtime, including those of input devices. Locally modified files are never overwritten by updates, only by an explicit replacement. If the data directory is not writable, authentication is requested through polkit on Linux.

The same functionality is available on the command line:

```sh
truenorth assets                       # list assets and their status
truenorth assets install stars.bin     # or: install all
truenorth assets update
truenorth assets remove stars.bin
```

`TRUENORTH_ASSETS_URL` overrides the source, for example with a local mirror (`file:///...`).

To modify the essentials, clone the repository separately (requires [Git LFS](https://git-lfs.com)), and set `TRUENORTH_ESSENTIALS` to its path. The model editor (F7), the generators of global data and `truenorth assets index` write to this checkout. To install from it:

```sh
export TRUENORTH_ESSENTIALS=/path/to/essentials
TRUENORTH_ASSETS_URL="file://$TRUENORTH_ESSENTIALS" ./build.sh run
```

## Terrain

Detailed terrain is generated per region, and requires `curl`. In the simulator, use "Terrain generation" in the World panel (F2). It runs in the background, and the result is loaded on completion. On the command line, for Catalonia:

```sh
export TRUENORTH_DATA="$PWD"  # use the data directory of the repository. On Windows: set TRUENORTH_DATA=%cd%
truenorth terrain 40.5 0.15 42.9 3.35 catalonia.terrain   # south west north east, in degrees
truenorth terrain info catalonia.terrain
truenorth terrain check catalonia.terrain    # check for OpenStreetMap changes since generation
truenorth terrain update catalonia.terrain   # regenerate if there are changes, or if the format version is outdated
```

The requested area is covered entirely at full detail. An additional margin of 10 km on each side is used for the transition to the global terrain. Airports within the margin are not detailed, and are listed in the log. Files generated before the margin was introduced don't include it, and `update` preserves their extent, so they must be generated again with the first command.

Generating Catalonia requires about 3 GB of downloads, of which 1.2 GB are satellite imagery and 1.2 GB road, building and parking data, and 12 GB of memory.

### Data sources

| Data | Source |
| ---- | ------ |
| Elevation | [Copernicus GLO-30](https://registry.opendata.aws/copernicus-dem/), with buildings removed by the generator |
| Land cover | [ESA WorldCover](https://esa-worldcover.org) |
| Surface albedo | [Sentinel-2 composites](https://registry.opendata.aws/esa-worldcover-vito-composites/) |
| Coastlines, runways, roads, buildings, parking lots | [OpenStreetMap](https://www.openstreetmap.org/copyright), roads, buildings and parking lots through [Geofabrik](https://download.geofabrik.de) |
| Global elevation | [ETOPO 2022](https://www.ncei.noaa.gov/products/etopo-global-relief-model) by NOAA, with coastlines from [Natural Earth](https://www.naturalearthdata.com) |
| Global albedo | [NASA Blue Marble](https://science.nasa.gov/earth/earth-observatory/blue-marble-next-generation/) |
| Global night lights | [NASA Black Marble](https://science.nasa.gov/earth/earth-observatory/earth-at-night/maps) |
| Lunar map | [NASA CGI Moon Kit](https://svs.gsfc.nasa.gov/4720), by NASA's Scientific Visualization Studio |

OpenStreetMap data is © OpenStreetMap contributors, under the Open Database License. The license also applies to the coastlines, airports, roads, buildings and parking lots in distributed `.terrain` files.

The global data sets are included in the essentials. With `TRUENORTH_ESSENTIALS` set, they are regenerated with `truenorth terrain world` (requires `unzip`) and `lights`, and the ground materials, low vegetation and roof equipment in `default.pack` with `truenorth terrain materials`, `plants` and `props`.

### Buildings

Buildings are from OpenStreetMap, with these tags: `building` (including `greenhouse`, `barn`, `silo`, `storage_tank` and `ruins`), `building:part`, `height`, `min_height`, `building:levels`, `building:min_level`, `roof:levels`, `building:material`, `building:colour`, `roof:shape`, `roof:orientation`, `roof:direction`, `roof:material` and `roof:colour`. If `building` has no specific value, the use is derived from `amenity`, `healthcare`, `leisure`, `tourism`, `shop`, `man_made` or `historic`, and for large buildings from the surrounding `landuse=industrial`, `port` or `retail`. `man_made=storage_tank`, `silo`, `gasometer` and `water_tower` don't require a `building` tag. Houses without `roof:shape` get the proportion of pitched roofs of the tagged houses nearby, and their entrance faces the nearest street. Without tags, the roof material and all colors are derived from the satellite imagery, and the type of the walls from the size and use of the building. Terminals depend on whether the airport is international. Roof equipment is procedural. Reflections in windows are screen-space, and require anti-aliasing.

### Vegetation

Forests are placed according to the WorldCover land cover. Species are selected by matching the tags of each model against the vegetation zones in `earth/plants.txt` of the essentials. The draw distance is set in the Graphics panel (F5).

### Airports

Runways are only rendered in regions with detailed terrain. Boundaries, taxiways, aprons, stands, holding positions, windsocks, hangars, radio beacons and many runway lights are from OpenStreetMap. Airports are stored in the region files, so only those in detailed terrain are listed. Runways without the tag `lit` are assumed to be lit if they are paved, and either at least 1500 m long, or at least 1000 m with an IATA code. Missing lights are generated according to FAA AC 150/5340-30 and ICAO standards.
