#!/bin/sh
# Builds ./seoritsu (needs odin, zig for build/libts*.a, wayland-client, wayland-cursor, xkbcommon, freetype)
set -e
cd "$(dirname "$0")"
# $ODIN, else an odin on PATH that runs, else the newest working one ame-shell's installer built
# (an Odin built against an older LLVM stops running after an LLVM upgrade, so check that it runs)
if [ -z "${ODIN:-}" ]; then
	ODIN=odin
	if ! odin version >/dev/null 2>&1; then
		for o in $(ls -d "$HOME"/.cache/ame-shell/toolchain/odin-*/odin 2>/dev/null | sort -r); do
			"$o" version >/dev/null 2>&1 && { ODIN=$o; break; }
		done
	fi
fi
[ -f build/libts.a ] && [ -f build/libtsw.a ] || ./wasm/build.sh # tree-sitter + wasm runtime (needs zig)
"$ODIN" build src -out:seoritsu -o:speed
[ "$1" = test ] && "$ODIN" test src -define:ODIN_TEST_THREADS=1 # tests share the app state
echo "built ./seoritsu"
