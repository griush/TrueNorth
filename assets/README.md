# Assets

Everything that comes with the game but isn't code. What you generate yourself, such as detailed terrain, goes to `data/` instead.

| Folder    | What it is                                              | Where it ends up                  |
| --------- | ------------------------------------------------------- | --------------------------------- |
| `earth`   | the coarse Earth, all airports, and ground materials    | built into the game               |
| `sky`     | the stars and the Moon                                  | built into the game               |
| `devices` | what keyboards, joysticks and gamepads control          | copied to `data/devices`          |
| `linux`   | the icon, and how it appears in the menu of the desktop | copied when installing            |
| `models`  | 3D models as their authors made them. Not in git: 2 GB. | nowhere yet                       |

Don't edit the files in `earth` and `sky`, as tools make them from public data:

| File                     | Made by                     | Source                                                              |
| ------------------------ | --------------------------- | ------------------------------------------------------------------- |
| `earth/world.terrain`    | `build/terrain world`       | Copernicus, ESA WorldCover and OpenStreetMap, see the main README   |
| `earth/world_colors.bin` | `build/terrain world`       | NASA's Blue Marble                                                  |
| `earth/airports.txt`     | `build/terrain airports`    | OurAirports, public domain                                          |
| `earth/materials.bin`    | `build/terrain materials`   | Poly Haven, CC0. Forests seen from above are our own.               |
| `sky/stars.bin`          | `odin run tools/stars`      | Yale Bright Star Catalogue, 5th edition                             |
| `sky/moon.jpg`           | downloaded                  | NASA's CGI Moon Kit                                                 |

The trees in `models/vegetation` are from Poly Haven (CC0), by Rob Tuytel and Rico Cilliers.
