#!/bin/sh
# Usage: ./build.sh [release] [run]     (build/fsim-dev)
#        ./build.sh test
#        ./build.sh bundle              (self-contained distribution in build/fsim/)
#        ./build.sh install             (builds the bundle and installs it to PREFIX, default ~/.local)
#        ./build.sh uninstall
#
# System-wide installation: `./build.sh bundle`, followed by `sudo PREFIX=/usr/local ./build.sh install`. As root, the existing bundle is
# installed without building. DESTDIR is supported for packaging.
set -eu
cd "$(dirname "$0")"

compile_shader() {
	# Scalar layout matches the struct layout of Odin.
	# -fvk-use-entrypoint-name preserves the entry point names, which Slang otherwise renames to "main".
	# -I sets the module search paths. Warning 41012 is emitted for any texture sampling in fragment shaders.
	slangc "$1" -o "$2" -I forge/gpu -I shaders/common \
		-target spirv -profile spirv_1_6 \
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major \
		-warnings-as-errors all -warnings-disable 41012
}

# Provided by the submodule in assets/. Optional at runtime.
ASSETS="devices/logitech_x52_pro.ini devices/sony_gamepad.ini earth/world.terrain earth/world_colors.bin earth/world_lights.bin earth/airports.txt earth/plants.txt earth/timezones.txt sky/stars.bin sky/moon.jpg packs/default.pack"

# Creates the data directory. Regional terrain is generated separately, see the README.
make_data() {
	mkdir -p "$1/devices" "$1/earth" "$1/sky" "$1/packs"
	rm -f "$1/devices/keyboard.ini" # embedded in the executable since
	missing=""
	for file in $ASSETS; do
		# Without Git LFS, large files are pointer files.
		if [ ! -f "assets/$file" ] || head -c 40 "assets/$file" | grep -aq "^version https://git-lfs"; then
			missing="$missing $file"
		else
			cp "assets/$file" "$1/$file"
		fi
	done
	if [ -z "$missing" ]; then
		cp assets/index.txt "$1/index.txt" # installed versions, for `fsim assets`
	else
		echo "Missing in assets/:$missing" >&2
		echo "Install git-lfs, then run: git lfs install && git submodule update --init && git -C assets lfs pull" >&2
		echo "Alternatively, install them at runtime with the Asset Manager (F8)." >&2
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
	forge/build.sh # engine shaders
	# MAX_DIMENSIONS is raised for the generator, as the night lights image exceeds the default limit.
	odin build . -collection:forge=forge -out:"$out" -vet -strict-style -define:MAX_DIMENSIONS=100000000 "$@"
}

no_arguments() {
	if [ $# -gt 0 ]; then echo "unknown argument: $1" >&2; exit 1; fi
}

bundle() {
	if [ -f build/fsim ]; then rm build/fsim; fi # executable of the previous layout
	# Only replaces distributed files, and preserves user data such as terrain.
	rm -f build/fsim/fsim build/fsim/terrain # the second is the former standalone generator
	for file in $ASSETS index.txt; do rm -f "build/fsim/data/$file"; done
	make_data build/fsim/data
	if [ -n "$missing" ]; then exit 1; fi # a distribution must be complete
	cp README.md build/fsim/
	build_game build/fsim/fsim -o:speed -define:BUNDLE=true
	echo "Bundle created in build/fsim. To run it without installation: FSIM_DATA=\"$PWD/build/fsim\" build/fsim/fsim"
	for folder in build/fsim/data/*/; do
		case "$(basename "$folder")" in
			devices|earth|sky|packs) ;;
			*) echo "The bundle contains user data in $folder. Remove it before distribution." ;;
		esac
	done
}

find_prefix() {
	PREFIX="${PREFIX:-$HOME/.local}"
	case "$PREFIX" in
		/*) ;;
		*)  echo "PREFIX must be an absolute path: $PREFIX" >&2; exit 1 ;;
	esac
	to="${DESTDIR:-}$PREFIX"
}

install_bundle() {
	mkdir -p "$to/bin" "$to/share/fsim/data/devices" "$to/share/fsim/data/earth" "$to/share/fsim/data/sky" "$to/share/fsim/data/packs" "$to/share/applications" "$to/share/icons/hicolor/scalable/apps"
	install -m 755 build/fsim/fsim "$to/bin/fsim"
	rm -f "$to/bin/fsim-terrain" # former standalone generator
	rm -f "$to/share/fsim/data/devices/keyboard.ini" # embedded in the executable since
	for file in $ASSETS index.txt; do install -m 644 "build/fsim/data/$file" "$to/share/fsim/data/$file"; done
	# Absolute path, as ~/.local/bin is not in the search path of all desktop environments.
	sed "s|@PREFIX@|$PREFIX|" linux/fsim.desktop > "$to/share/applications/fsim.desktop"
	chmod 644 "$to/share/applications/fsim.desktop"
	install -m 644 linux/fsim.svg "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	echo "Installed in $to"
	case "$PREFIX" in
		"$HOME/.local"|/usr/local|/usr) ;;
		*) echo "$PREFIX/share/fsim is not a default data location. Set FSIM_DATA=\"$PREFIX/share/fsim\"." >&2 ;;
	esac
	case ":$PATH:" in
		*":$PREFIX/bin:"*) ;;
		*) echo "$PREFIX/bin is not in PATH. The desktop entry is not affected." ;;
	esac
}

# Removes installed files only. Generated terrain and settings are preserved.
uninstall() {
	rm -f "$to/bin/fsim" "$to/bin/fsim-terrain" "$to/share/applications/fsim.desktop" "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	rm -f "$to/share/fsim/data/devices/keyboard.ini" # of previous versions
	for file in $ASSETS index.txt; do rm -f "$to/share/fsim/data/$file"; done
	for folder in fsim/data/devices fsim/data/earth fsim/data/sky fsim/data/packs fsim/data fsim; do rmdir "$to/share/$folder" 2>/dev/null || true; done # only if empty
	echo "Uninstalled from $to"
	if [ -d "$to/share/fsim" ]; then echo "$to/share/fsim was preserved, as it contains user files."; fi
}

case "${1:-}" in
	test)
		mkdir -p build
		for package in flight earth astronomy terrain airports roads buildings weather vegetation folders source pack asset_manager; do
			odin test $package -collection:forge=forge -out:"build/$(basename $package)_test" -vet -strict-style
		done
		exec forge/build.sh test ;;
	bundle)
		shift
		no_arguments "$@"
		bundle
		exit ;;
	install)
		shift
		no_arguments "$@"
		find_prefix
		if [ "$(id -u)" != 0 ]; then
			bundle
		elif [ ! -f build/fsim/fsim ]; then
			echo "No bundle found. Create it without root privileges: ./build.sh bundle" >&2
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
	export FSIM_DATA="$PWD" # use the data directory of the repository
	exec ./build/fsim-dev
fi
