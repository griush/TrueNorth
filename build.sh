#!/bin/sh
# Usage: ./build.sh [release] [run]
set -eu
cd "$(dirname "$0")"

flags="-debug"
run=""
for arg in "$@"; do
	case "$arg" in
		release) flags="-o:speed" ;;
		run)     run=1 ;;
		*)       echo "unknown argument: $arg" >&2; exit 1 ;;
	esac
done

mkdir -p build/shaders
for shader in shaders/*.slang; do
	# Scalar layout packs structs the same way as Odin does for GPU data.
	# Without entrypoint-name, Slang would rename the entry points to "main".
	slangc "$shader" -o "build/shaders/$(basename "$shader" .slang).spv" \
		-target spirv -profile spirv_1_6 \
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major \
		-warnings-as-errors all
done

odin build . -collection:forge=forge -out:build/fsim -vet -strict-style $flags

if [ -n "$run" ]; then
	exec ./build/fsim
fi
