#!/bin/sh
# Usage: ./build.sh [release] [run]     (build/fsim-dev)
#        ./build.sh test
#        ./build.sh terrain             (the generator: build/terrain)
#        ./build.sh bundle [--tools]    (build/fsim/: all that somebody needs to play. With --tools, the generator too)
#        ./build.sh install [--tools]   (makes a bundle and installs it in PREFIX, which is ~/.local)
#        ./build.sh uninstall
#
# For the whole system: `./build.sh bundle`, and then `sudo PREFIX=/usr/local ./build.sh install`. As root it installs the bundle that
# is there, instead of building. Packages can use DESTDIR too.
set -eu
cd "$(dirname "$0")"

compile_shader() {
	# Scalar layout packs structs the same way as Odin does for GPU data.
	# Without entrypoint-name, Slang would rename the entry points to "main".
	# The -I are for `import`. Warning 41012 is about using any texture at all in a fragment shader.
	slangc "$1" -o "$2" -I forge/gpu -I shaders/common \
		-target spirv -profile spirv_1_6 \
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major \
		-warnings-as-errors all -warnings-disable 41012
}

# From the submodule in assets/. The game works without them, but there isn't much to see then.
ASSETS="earth/world.terrain earth/world_colors.bin earth/world_lights.bin earth/airports.txt earth/plants.txt earth/timezones.txt sky/stars.bin sky/moon.jpg packs/default.pack"

# What the game reads when it starts, in this folder. Terrain is generated, see the README.
make_data() {
	mkdir -p "$1/devices" "$1/earth" "$1/sky" "$1/packs"
	cp devices/*.ini "$1/devices/"
	missing=""
	for file in $ASSETS; do
		# Without Git LFS, git leaves a small text instead of our large files.
		if [ ! -f "assets/$file" ] || head -c 40 "assets/$file" | grep -aq "^version https://git-lfs"; then
			missing="$missing $file"
		else
			cp "assets/$file" "$1/$file"
		fi
	done
	if [ -n "$missing" ]; then
		echo "Not in assets/:$missing" >&2
		echo "To get them, install git-lfs, and then: git lfs install && git submodule update --init && git -C assets lfs pull" >&2
	fi
}

# build_game FILE FLAGS...
build_game() {
	out="$1"
	shift
	mkdir -p build/shaders
	for shader in shaders/*.slang; do
		compile_shader "$shader" "build/shaders/$(basename "$shader" .slang).spv"
	done
	forge/build.sh # has shaders too
	odin build . -collection:forge=forge -out:"$out" -vet -strict-style "$@"
}

# build_tools FILE
build_tools() {
	odin build tools/terrain -out:"$1" -vet -strict-style -o:speed -define:MAX_DIMENSIONS=100000000 # the image of the Earth at night is large
}

read_tools_flag() {
	tools=""
	for arg in "$@"; do
		case "$arg" in
			--tools) tools=1 ;;
			*)       echo "unknown argument: $arg" >&2; exit 1 ;;
		esac
	done
}

bundle() {
	if [ -f build/fsim ]; then rm build/fsim; fi # the game was here before there were bundles
	# Only replaces our own files: somebody may have played in it, and have terrain there.
	rm -f build/fsim/fsim build/fsim/terrain
	rm -rf build/fsim/data/devices
	for file in $ASSETS; do rm -f "build/fsim/data/$file"; done
	make_data build/fsim/data
	if [ -n "$missing" ]; then exit 1; fi # others should get all of it
	cp README.md build/fsim/
	build_game build/fsim/fsim -o:speed -define:BUNDLE=true
	if [ -n "$tools" ]; then build_tools build/fsim/terrain; fi
	echo "The bundle is in build/fsim. To play without installing it: FSIM_DATA=\"$PWD/build/fsim\" build/fsim/fsim"
	for folder in build/fsim/data/*/; do
		case "$(basename "$folder")" in
			devices|earth|sky|packs) ;;
			*) echo "It also has $folder from before. Remove that if you want to share it." ;;
		esac
	done
}

find_prefix() {
	PREFIX="${PREFIX:-$HOME/.local}"
	case "$PREFIX" in
		/*) ;;
		*)  echo "PREFIX must start with /: $PREFIX" >&2; exit 1 ;;
	esac
	to="${DESTDIR:-}$PREFIX"
}

install_bundle() {
	mkdir -p "$to/bin" "$to/share/fsim/data/devices" "$to/share/fsim/data/earth" "$to/share/fsim/data/sky" "$to/share/fsim/data/packs" "$to/share/applications" "$to/share/icons/hicolor/scalable/apps"
	install -m 755 build/fsim/fsim "$to/bin/fsim"
	rm -f "$to/bin/fsim-terrain" # it could be older than the game
	if [ -f build/fsim/terrain ]; then install -m 755 build/fsim/terrain "$to/bin/fsim-terrain"; fi
	install -m 644 build/fsim/data/devices/*.ini "$to/share/fsim/data/devices/"
	for file in $ASSETS; do install -m 644 "build/fsim/data/$file" "$to/share/fsim/data/$file"; done
	# With the whole path, as many desktops don't look in ~/.local/bin.
	sed "s|@PREFIX@|$PREFIX|" linux/fsim.desktop > "$to/share/applications/fsim.desktop"
	chmod 644 "$to/share/applications/fsim.desktop"
	install -m 644 linux/fsim.svg "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	echo "Installed in $to"
	case "$PREFIX" in
		"$HOME/.local"|/usr/local|/usr) ;;
		*) echo "The game doesn't look for its data in $PREFIX/share/fsim, so it only starts with FSIM_DATA=\"$PREFIX/share/fsim\"." >&2 ;;
	esac
	case ":$PATH:" in
		*":$PREFIX/bin:"*) ;;
		*) echo "$PREFIX/bin is not in your PATH. The menu of your desktop finds the game anyway." ;;
	esac
}

# Only what we installed. Terrain and settings stay.
uninstall() {
	rm -f "$to/bin/fsim" "$to/bin/fsim-terrain" "$to/share/applications/fsim.desktop" "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	for file in devices/*.ini; do rm -f "$to/share/fsim/data/devices/$(basename "$file")"; done
	for file in $ASSETS; do rm -f "$to/share/fsim/data/$file"; done
	for folder in fsim/data/devices fsim/data/earth fsim/data/sky fsim/data/packs fsim/data fsim; do rmdir "$to/share/$folder" 2>/dev/null || true; done # if they are empty
	echo "Uninstalled from $to"
	if [ -d "$to/share/fsim" ]; then echo "$to/share/fsim is still there, as it has files that are yours."; fi
}

case "${1:-}" in
	test)
		mkdir -p build
		for package in flight earth astronomy terrain airports roads buildings weather vegetation folders source pack; do
			odin test $package -collection:forge=forge -out:"build/$(basename $package)_test" -vet -strict-style
		done
		exec forge/build.sh test ;;
	terrain)
		mkdir -p build data/terrain
		make_data data # the generator finds the data folder by it, with FSIM_DATA
		build_tools build/terrain
		exit ;;
	bundle)
		shift
		read_tools_flag "$@"
		bundle
		exit ;;
	install)
		shift
		read_tools_flag "$@"
		find_prefix
		if [ "$(id -u)" != 0 ]; then
			bundle
		elif [ ! -f build/fsim/fsim ] || { [ -n "$tools" ] && [ ! -f build/fsim/terrain ]; }; then
			echo "There is no such bundle yet. Make it first, not as root: ./build.sh bundle $*" >&2
			exit 1
		fi
		install_bundle
		exit ;;
	uninstall)
		find_prefix
		uninstall
		exit ;;
esac

flags="-debug"
run=""
for arg in "$@"; do
	case "$arg" in
		release) flags="-o:speed" ;;
		run)     run=1 ;;
		*)       echo "unknown argument: $arg" >&2; exit 1 ;;
	esac
done

mkdir -p data/terrain
make_data data
build_game build/fsim-dev $flags

if [ -n "$run" ]; then
	export FSIM_DATA="$PWD" # our data folder, and not that of an installed game
	exec ./build/fsim-dev
fi
