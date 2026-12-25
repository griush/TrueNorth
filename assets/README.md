# Assets

Everything that comes with the game but isn't code. What you generate yourself, such as detailed terrain, goes to `data/` instead.

| Folder    | What it is                                              | Where it ends up                  |
| --------- | ------------------------------------------------------- | --------------------------------- |
| `earth`   | the coarse Earth, all airports, and what grows where    | built into the game               |
| `sky`     | the stars and the Moon                                  | built into the game               |
| `devices` | what keyboards, joysticks and gamepads control          | copied to `data/devices`          |
| `packs`   | 3D models and materials, ready for the game: see `pack/` | copied to `data/packs`            |
| `linux`   | the icon, and how it appears in the menu of the desktop | copied when installing            |
| `models`  | 3D models as their authors made them. Not in git: 176 MB. | in `packs`                        |

`earth/plants.txt` is written by hand, and explains itself. Don't edit the other files in `earth`, `sky` and `packs`, as tools make them from public data:

| File                     | Made by                     | Source                                                              |
| ------------------------ | --------------------------- | ------------------------------------------------------------------- |
| `earth/world.terrain`    | `build/terrain world`       | Copernicus, ESA WorldCover and OpenStreetMap, see the main README   |
| `earth/world_colors.bin` | `build/terrain world`       | NASA's Blue Marble                                                  |
| `earth/airports.txt`     | `build/terrain airports`    | OurAirports, public domain                                          |
| `sky/stars.bin`          | `odin run tools/stars`      | Yale Bright Star Catalogue, 5th edition                             |
| `sky/moon.jpg`           | downloaded                  | NASA's CGI Moon Kit                                                 |
| `packs/ground.pack`      | `build/terrain materials`   | Poly Haven, CC0. The pack says which one each material is.          |
| `packs/trees.pack`       | `./build.sh packs`          | Poly Haven, CC0. By Rob Tuytel and Rico Cilliers.                   |

To make the trees again, download [the fir](https://polyhaven.com/a/fir_tree_01), [the pine](https://polyhaven.com/a/pine_tree_01) and [the jacaranda](https://polyhaven.com/a/jacaranda_tree) as glTF, and unzip each to a folder with its name in `models/vegetation`. The list of models and their tags is in `tools/packs/main.odin`. For a tree, the tag `tree` puts it in forests, and the others say where: they are those of `earth/plants.txt`.
