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
	rm -f build/fsim/fsim build/fsim/terrain # the second is the former standalone generator
	mkdir -p build/fsim
	cp README.md build/fsim/
	build_game build/fsim/fsim -o:speed -define:BUNDLE=true
	echo "Bundle created in build/fsim. To run it without installation: FSIM_DATA=\"$PWD/build/fsim\" build/fsim/fsim"
	if [ -d build/fsim/data ]; then echo "build/fsim/data contains installed assets and user data. Remove it before distribution."; fi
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
	mkdir -p "$to/bin" "$to/share/applications" "$to/share/icons/hicolor/scalable/apps"
	install -m 755 build/fsim/fsim "$to/bin/fsim"
	rm -f "$to/bin/fsim-terrain" # former standalone generator
	# Absolute path, as ~/.local/bin is not in the search path of all desktop environments.
	sed "s|@PREFIX@|$PREFIX|" linux/fsim.desktop > "$to/share/applications/fsim.desktop"
	chmod 644 "$to/share/applications/fsim.desktop"
	install -m 644 linux/fsim.svg "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	echo "Installed in $to"
	case ":$PATH:" in
		*":$PREFIX/bin:"*) ;;
		*) echo "$PREFIX/bin is not in PATH. The desktop entry is not affected." ;;
	esac
}

# Assets, generated terrain and settings are preserved.
uninstall() {
	rm -f "$to/bin/fsim" "$to/bin/fsim-terrain" "$to/share/applications/fsim.desktop" "$to/share/icons/hicolor/scalable/apps/fsim.svg"
	echo "Uninstalled from $to"
	if [ -d "$to/share/fsim" ]; then echo "$to/share/fsim was preserved. It contains installed assets and generated terrain."; fi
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
build_game build/fsim-dev $flags

if [ -n "$run" ]; then
	export FSIM_DATA="$PWD" # use the data directory of the repository
	exec ./build/fsim-dev
fi
