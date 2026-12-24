# fsim

An open source flight simulator, written in Odin. For Linux and Windows.

Needs [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), GLFW (on Windows it comes with Odin) and a GPU with Vulkan 1.3.

The engine, [Forge](https://github.com/griush/forge), is a git submodule in `forge/`. Get it with:

```sh
git submodule update --init   # after cloning, and whenever `git pull` brings a newer one
```

Then:

```sh
./build.sh run           # build and run
./build.sh release run   # the same, optimized
./build.sh test          # run the tests
```

On Windows, use `build.bat` instead of `./build.sh`, with the same words after it. Odin also needs Microsoft's C++ build tools there.

## The data folder

`data/` is not in the repository. The game finds it from where the executable is, so you can start it from anywhere.

- `data/devices`: what the keyboard, joysticks and gamepads control. The build copies them from `assets/devices`, so change them there. What you save in the game goes to `~/.config/fsim/devices` (on Windows `data/settings/devices`) and wins.
- `data/terrain`: detailed terrain, see below. On Linux the game also looks in `~/.local/share/fsim/terrain`.
- `data/cache`: downloads of the terrain generator. Safe to delete.

## Terrain

Detailed terrain is not in the repository: you generate the parts of the world you want. This needs `curl`. For Catalonia:

```sh
./build.sh terrain       # build the generator
build/terrain 40.5 0.1 42.9 3.4 data/terrain/catalonia.terrain   # south west north east, in degrees
build/terrain info data/terrain/catalonia.terrain
```

Heights come from [Copernicus](https://registry.opendata.aws/copernicus-dem/), and what is on the ground (forest, fields, towns, water...) from [ESA WorldCover](https://esa-worldcover.org). Coastlines and runways come from [OpenStreetMap](https://www.openstreetmap.org/copyright), © OpenStreetMap contributors, under the Open Database License. If you share a `.terrain` file, that license also applies to the coastlines and airports in it. Downloads stay in `data/cache`: about 530 MB for Catalonia.

The whole Earth is built into the game, with little detail (`build/terrain world` makes it again, and needs `unzip`). Its colors come from [NASA's Blue Marble](https://science.nasa.gov/earth/earth-observatory/blue-marble-next-generation/). For real detail, it loads every `.terrain` file in `data/terrain/`.

The map of the Moon is from [NASA's CGI Moon Kit](https://svs.gsfc.nasa.gov/4720), by NASA's Scientific Visualization Studio.

The list of all airports is also built in. It comes from [OurAirports](https://ourairports.com/data/), and `build/terrain airports` makes it again. Runways are only visible where there is detailed terrain.
