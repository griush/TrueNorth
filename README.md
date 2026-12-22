# fsim

An open source flight simulator, written in Odin. Linux only for now.

Needs [Odin](https://odin-lang.org), [slangc](https://github.com/shader-slang/slang), GLFW and a GPU with Vulkan 1.3.

```sh
./build.sh run           # build and run
./build.sh release run   # the same, optimized
./build.sh test          # run the tests
```

## Terrain

Terrain is not in the repository: you generate the parts of the world you want. This needs `curl`. For Catalonia:

```sh
./build.sh terrain       # build the generator
build/terrain 40.5 0.1 42.9 3.4 data/catalonia.terrain   # south west north east, in degrees
build/terrain info data/catalonia.terrain
```

The game loads every `.terrain` file in `data/`. Run it from this directory.
