# fsim

An open source flight simulator, written in Odin. For Linux and Windows.

Needs [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), [Git LFS](https://git-lfs.com) (for a large file), GLFW (on Windows it comes with Odin) and a GPU with Vulkan 1.3.

The engine, [Forge](https://github.com/griush/forge), is a git submodule in `forge/`. Get it and the large file with:

```sh
git submodule update --init   # after cloning, and whenever `git pull` brings a newer one
git lfs install && git lfs pull
```

Then:

```sh
./build.sh run           # build and run
./build.sh release run   # the same, optimized
./build.sh test          # run the tests
```

To play it, or to give it to somebody, make a bundle. It's a folder that works anywhere:

```sh
./build.sh bundle            # in build/fsim
./build.sh bundle --tools    # with the terrain generator
```

On Linux you can also install it. That goes in `~/.local`, or in another `PREFIX`, and puts the game in the menu of your desktop. The generator is called `fsim-terrain` there.

```sh
./build.sh install --tools
./build.sh uninstall         # your terrain and settings stay
```

On Windows, use `build.bat` instead of `./build.sh`, with the same words after it. There is no install: put the bundle where you like, and it keeps everything in its folder. For a new version, copy `data\terrain` and `data\settings` to it. Odin also needs Microsoft's C++ build tools there.

## The data folder

`data/` is not in the repository. The game finds it from where the executable is, so you can start it from anywhere.

- `data/devices`: what the keyboard, joysticks and gamepads control. The build copies them from `assets/devices`, so change them there. What you save in the game goes to `~/.config/fsim/devices` (on Windows `data/settings/devices`) and wins.
- `data/packs`: the materials of the ground, and 3D models such as trees, with their textures. The build copies those of the game from `assets/packs`, and the game loads every `.pack` file there. Look at them with F7.
- `data/terrain`: detailed terrain, see below. On Linux the game also looks in `~/.local/share/fsim/terrain`, which is where an installed generator puts it.
- `data/cache`: downloads of the terrain generator (`~/.cache/fsim` when it's installed). Safe to delete.

## Terrain

Detailed terrain is not in the repository: you generate the parts of the world you want. This needs `curl`. For Catalonia:

```sh
./build.sh terrain       # build the generator
build/terrain 40.5 0.1 42.9 3.4 catalonia.terrain   # south west north east, in degrees
build/terrain info catalonia.terrain
build/terrain check catalonia.terrain    # did anybody change OpenStreetMap there since then?
build/terrain update catalonia.terrain   # if so, make it again. Also for files of an older version of the game.
```

Heights come from [Copernicus](https://registry.opendata.aws/copernicus-dem/), and what is on the ground (forest, fields, towns, water...) from [ESA WorldCover](https://esa-worldcover.org), as do the colors, which are [Sentinel-2 satellite images](https://registry.opendata.aws/esa-worldcover-vito-composites/). Coastlines and runways come from [OpenStreetMap](https://www.openstreetmap.org/copyright), © OpenStreetMap contributors, under the Open Database License. If you share a `.terrain` file, that license also applies to the coastlines and airports in it. The downloads are about 1.8 GB for Catalonia, of which 1.2 GB for the colors, and making it needs 6 GB of memory.

The whole Earth is built into the game, with little detail (`build/terrain world` makes it again, and needs `unzip`). Its colors come from [NASA's Blue Marble](https://science.nasa.gov/earth/earth-observatory/blue-marble-next-generation/). For real detail, it loads every `.terrain` file in `data/terrain/`.

Up close, the ground is made of materials from [Poly Haven](https://polyhaven.com) (CC0), in `data/packs/ground.pack`. The satellite only changes their colors a little, except in towns. `build/terrain materials` makes them again.

Trees stand where WorldCover says that there is forest. Which ones depends on the place: `assets/earth/plants.txt` has areas of the Earth with tags, and trees have tags in their pack. How far away you see them is in the graphics panel (F5).

The map of the Moon is from [NASA's CGI Moon Kit](https://svs.gsfc.nasa.gov/4720), by NASA's Scientific Visualization Studio.

The list of all airports is also built in. It comes from [OurAirports](https://ourairports.com/data/), and `build/terrain airports` makes it again. Runways are only visible where there is detailed terrain.
