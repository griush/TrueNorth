#!/bin/sh
# Usage: ./build.sh [release] [run]     (build/fsim-dev)
#        ./build.sh test
#        ./build.sh terrain             (the generator: build/terrain)
#        ./build.sh packs               (makes the packs in assets/packs again, from assets/models)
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

# What the game reads when it starts, in this folder. Terrain is generated, see the README.
make_data() {
	check_large_files
	mkdir -p "$1/devices" "$1/packs"
	cp assets/devices/*.ini "$1/devices/"
	cp assets/packs/*.pack "$1/packs/"
}

# Without Git LFS, git leaves a small text instead of our large files.
check_large_files() {
	for file in assets/packs/*.pack; do
		if [ "$(head -c 4 "$file")" = vers ]; then
			echo "$file is not here yet. Install git-lfs, and then: git lfs install && git lfs pull" >&2
			exit 1
		fi
	done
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
	odin build tools/terrain -out:"$1" -vet -strict-style -o:speed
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
	rm -rf build/fsim/data/devices build/fsim/data/packs/ground.pack build/fsim/data/packs/trees.pack
	make_data build/fsim/data
	cp README.md build/fsim/
	build_game build/fsim/fsim -o:speed -define:BUNDLE=true
	if [ -n "$tools" ]; then build_tools build/fsim/terrain; fi
	echo "The bundle is in build/fsim"
	for folder in build/fsim/data/*/; do
		if [ "$folder" != build/fsim/data/devices/ ] && [ "$folder" != build/fsim/data/packs/ ]; then echo "It also has $folder from before. Remove that if you want to share it."; fi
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
	mkdir -p "$to/bin" "$to/share/fsim/data/devices" "$to/share/fsim/data/packs" "$to/share/applications" "$to/share/icons/hicolor/scalable/apps"
	install -m 755 build/fsim/fsim "$to/bin/fsim"
	rm -f "$to/bin/fsim-terrain" # it could be older than the game
	if [ -f build/fsim/terrain ]; then install -m 755 build/fsim/terrain "$to/bin/fsim-terrain"; fi
	install -m 644 build/fsim/data/devices/*.ini "$to/share/fsim/data/devices/"
	install -m 644 build/fsim/data/packs/ground.pack build/fsim/data/packs/trees.pack "$to/share/fsim/data/packs/"
	# With the whole path, as many desktops don't look in ~/.local/bin.
	sed "s|@PREFIX@|$PREFIX|" assets/linux/fsim.desktop > "$to/share/applications/fsim.desktop"
	chmod 644 "$to/share/applications/fsim.desktop"
	install -m 644 assets/linux/fsim.svg "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	echo "Installed in $to"
	case ":$PATH:" in
		*":$PREFIX/bin:"*) ;;
		*) echo "$PREFIX/bin is not in your PATH. The menu of your desktop finds the game anyway." ;;
	esac
}

# Only what we installed. Terrain and settings stay.
uninstall() {
	rm -f "$to/bin/fsim" "$to/bin/fsim-terrain" "$to/share/applications/fsim.desktop" "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	for file in assets/devices/*.ini; do rm -f "$to/share/fsim/data/devices/$(basename "$file")"; done
	rm -f "$to/share/fsim/data/packs/ground.pack" "$to/share/fsim/data/packs/trees.pack"
	for folder in fsim/data/devices fsim/data/packs fsim/data fsim; do rmdir "$to/share/$folder" 2>/dev/null || true; done # if they are empty
	echo "Uninstalled from $to"
	if [ -d "$to/share/fsim" ]; then echo "$to/share/fsim is still there, as it has files that are yours."; fi
}

case "${1:-}" in
	test)
		mkdir -p build
		for package in flight earth astronomy terrain airports weather vegetation folders pack; do
			odin test $package -collection:forge=forge -out:"build/$(basename $package)_test" -vet -strict-style
		done
		exec forge/build.sh test ;;
	packs)
		mkdir -p build
		odin build tools/packs -out:build/packs -vet -strict-style -o:speed
		exec build/packs ;;
	terrain)
		mkdir -p build data/terrain
		make_data data # the generator finds the data folder by it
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
	exec ./build/fsim-dev
fi
