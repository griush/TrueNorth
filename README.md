# fsim

An open source flight simulator, written in Odin. For Linux and Windows.

Needs [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), [Git LFS](https://git-lfs.com) (for large files), GLFW (on Windows it comes with Odin) and a GPU with Vulkan 1.3.

The engine, [Forge](https://github.com/griush/forge), is a git submodule in `forge/`. The Earth, the sky and the 3D models are another one, [fsim-assets](https://github.com/griush/fsim-assets), in `assets/`. Get them with:

```sh
git lfs install               # once
git submodule update --init   # after cloning, and whenever `git pull` brings newer ones
```

The game also builds and runs without the assets, but then the planet is only sea and the sky has no stars. For that, only get the engine: `git submodule update --init forge`.

Then:

```sh
./build.sh run           # build and run
./build.sh release run   # the same, optimized
./build.sh test          # run the tests
```

To play it, or to give it to somebody, make a bundle. It's a folder with all of it:

```sh
./build.sh bundle            # in build/fsim
./build.sh bundle --tools    # with the terrain generator
```

On Linux, install it. That goes in `~/.local`, or in another `PREFIX` (`/usr/local` or `/usr`, as the game doesn't look for its data in others), and puts the game in the menu of your desktop. The generator is called `fsim-terrain` there. To play a bundle without installing it, set `FSIM_DATA` to its folder.

```sh
./build.sh install --tools
./build.sh uninstall         # your terrain and settings stay
```

On Windows, use `build.bat` instead of `./build.sh`, with the same words after it. There is no install: put the bundle where you like, and it keeps everything in its folder. For a new version, copy `data\terrain` and `data\settings` to it. Odin also needs Microsoft's C++ build tools there.

## The data folder

`data/` is not in the repository. The game uses the first of these, and doesn't start without it:

1. `$FSIM_DATA/data`. If `FSIM_DATA` is set, it looks nowhere else. `./build.sh run` sets it to the folder of the source code.
2. On Windows, `data` next to the executable. On Linux, `~/.local/share/fsim/data`, `/usr/local/share/fsim/data` and then `/usr/share/fsim/data`.

What is in it:

- `data/devices`: what the keyboard, joysticks and gamepads control. The build copies them from `devices/`, so change them there. What you save in the game goes to `~/.config/fsim/devices` (on Windows `data/settings/devices`) and wins.
- `data/packs`: the materials of the ground, and 3D models such as trees, with their textures. `default.pack` is the one of the game, and the build copies it from `assets/packs`. The game loads every `.pack` file there, so put your own models in a pack of your own, as a new version of the game replaces its pack. With F7 you can look at them, add models from glTF files, and change or remove what is there. While developing, that also changes `assets/packs`.
- `data/earth` and `data/sky`: the coarse Earth, all airports, what grows where, the stars and the Moon. Also from `assets/`.
- `data/terrain`: detailed terrain, see below. On Linux the game also looks in `~/.local/share/fsim/terrain`, which is where an installed generator puts it.
- `data/cache`: downloads of the terrain generator (`~/.cache/fsim` when it's installed). Safe to delete.

## Terrain

Detailed terrain is not in the repository: you generate the parts of the world you want. This needs `curl`. For Catalonia:

```sh
./build.sh terrain       # build the generator
export FSIM_DATA="$PWD"  # so that it uses the data folder here. On Windows: set FSIM_DATA=%cd%
build/terrain 40.5 0.15 42.9 3.35 catalonia.terrain   # south west north east, in degrees
build/terrain info catalonia.terrain
build/terrain check catalonia.terrain    # did anybody change OpenStreetMap there since then?
build/terrain update catalonia.terrain   # if so, make it again. Also for files of an older version of the game.
```

All of the area that you ask for gets full detail. The file has 10 km more on each side, where the game gradually changes to the coarse Earth. Airports there have no detail, and the game says which ones in its log. Files from before this don't have that margin, and `update` keeps their area, so make those again with the first command.

Heights come from [Copernicus](https://registry.opendata.aws/copernicus-dem/) (the generator takes the buildings out of them), and what is on the ground (forest, fields, towns, water...) from [ESA WorldCover](https://esa-worldcover.org), as do the colors, which are [Sentinel-2 satellite images](https://registry.opendata.aws/esa-worldcover-vito-composites/). Coastlines, runways, roads and buildings come from [OpenStreetMap](https://www.openstreetmap.org/copyright), © OpenStreetMap contributors, under the Open Database License (roads and buildings through the files of [Geofabrik](https://download.geofabrik.de)). If you share a `.terrain` file, that license also applies to the coastlines, airports, roads and buildings in it. The downloads are about 3 GB for Catalonia, of which 1.2 GB for the colors and 1.2 GB for the roads and buildings, and making it needs 12 GB of memory.

The whole Earth comes with the game, with little detail (`build/terrain world` makes it again, and needs `unzip`). Its colors come from [NASA's Blue Marble](https://science.nasa.gov/earth/earth-observatory/blue-marble-next-generation/), and the lights of its cities from [NASA's Black Marble](https://science.nasa.gov/earth/earth-observatory/earth-at-night/maps) (`build/terrain lights`). For real detail, it loads every `.terrain` file in `data/terrain/`.

Up close, the ground is made of materials from [Poly Haven](https://polyhaven.com) (CC0), in `data/packs/default.pack`. The satellite only changes their colors a little, except in towns. `build/terrain materials` makes them again.

Trees stand where WorldCover says that there is forest. Which ones depends on the place: `assets/earth/plants.txt` has areas of the Earth with tags, and trees have tags in their pack. How far away you see them is in the graphics panel (F5).

The map of the Moon is from [NASA's CGI Moon Kit](https://svs.gsfc.nasa.gov/4720), by NASA's Scientific Visualization Studio.

The list of all airports comes from [OurAirports](https://ourairports.com/data/), and `build/terrain airports` makes it again. Runways are only visible where there is detailed terrain. There, the outlines of airports, taxiways, aprons, stands, holding positions, windsocks, hangars, radio beacons and many runway lights come from OpenStreetMap, and the other lights are where the rules of the FAA (AC 150/5340-30) and the ICAO want them.
