#!/bin/sh
# Usage: ./build.sh [release] [run]
#        ./build.sh test
#        ./build.sh terrain     (the generator: build/terrain)
set -eu
cd "$(dirname "$0")"

if [ "${1:-}" = test ]; then
	mkdir -p build
	for package in flight earth astronomy terrain airports forge/input; do
		odin test $package -collection:forge=forge -out:"build/$(basename $package)_test" -vet -strict-style
	done
	exit
fi

if [ "${1:-}" = terrain ]; then
	mkdir -p build
	exec odin build tools/terrain -out:build/terrain -vet -strict-style -o:speed
fi

flags="-debug"
run=""
for arg in "$@"; do
	case "$arg" in
		release) flags="-o:speed" ;;
		run)     run=1 ;;
		*)       echo "unknown argument: $arg" >&2; exit 1 ;;
	esac
done

compile_shader() {
	# Scalar layout packs structs the same way as Odin does for GPU data.
	# Without entrypoint-name, Slang would rename the entry points to "main".
	# The -I are for `import`. Warning 41012 is about using any texture at all in a fragment shader.
	slangc "$1" -o "$2" -I forge/gpu -I shaders/common \
		-target spirv -profile spirv_1_6 \
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major \
		-warnings-as-errors all -warnings-disable 41012
}

mkdir -p build/shaders
for shader in shaders/*.slang; do
	compile_shader "$shader" "build/shaders/$(basename "$shader" .slang).spv"
done
# Next to its source, so that games can use the package without knowing about this.
compile_shader forge/debug_ui/debug_ui.slang forge/debug_ui/debug_ui.spv
compile_shader forge/debug_draw/debug_draw.slang forge/debug_draw/debug_draw.spv

odin build . -collection:forge=forge -out:build/fsim -vet -strict-style $flags

if [ -n "$run" ]; then
	exec ./build/fsim
fi
