#!/usr/bin/env bash
# Build Julia's C runtime (types, GC, dispatch, interpreter, intrinsics, system-image
# restore) to wasm64 objects: the runtime every Whisk module links against.
#
# Sources, in priority order:
#   work/<release>/julia-src/src
#                   stock Julia sources of the SAME version as the Julia that builds
#                   the images, plus patches/julia-<minor>.patch (fetch-julia-src.sh)
#   src/            Whisk's wasm platform layer: what libuv, the OS, the JIT and the
#                   dynamic linker provide natively
#   jlgen/          stand-ins for libraries that are not linked
#   include/        stand-ins for C library headers that the build of LLVM uses as well
#   work/<release>/gen
#                   headers generated from Julia's sources (jlgen/gen.sh)
#
# Environment: OPT (default -O2), ASSERTS=1 keeps Julia's runtime assertions (bring-up).
# Every file is attempted; failing files are listed at the end (logs next to the objects).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"
GEN="$WORK/gen"
JULIA_SRC="${JULIA_SRC:-$WORK/julia-src/src}"
SYSROOT="${SYSROOT:-$WHISK_SYSROOT}"
OUT="${OUT:-$WHISK_SUBOBJ}"
OPT="${OPT:--O2}"
# a release build of Julia turns off both C's assertions and its own (julia_assert.h)
NDEBUG_FLAG="-DNDEBUG -DJL_NDEBUG"; [ "${ASSERTS:-0}" = "1" ] && NDEBUG_FLAG=""
mkdir -p "$OUT"
"$HERE/jlgen/gen.sh" >/dev/null

# One response file holds the flags, so quoting is written once and every compile
# (and any manual re-run of a single file) uses exactly the same command line.
#
# -mllvm -wasm-enable-sjlj  setjmp/longjmp via wasm exception handling; the sysroot's
#                           libsetjmp.a supplies __wasm_setjmp/__wasm_longjmp.
# JL_BUILD_UNAME/ARCH       name the HOST that serialized the image: an incremental
#                           image's header check compares these strings.
# JL_STACK_SIZE             the C stack of a task in linear memory. It holds only what
#                           has its address taken (the rest is on the engine's stack),
#                           and linear memory is never given back, so it is 2 MB
#                           rather than the 8 MB of native 64-bit builds.
cat > "$OUT/cflags.rsp" <<EOF
--target=wasm64-wasip1 --sysroot=$SYSROOT
-mllvm -wasm-enable-sjlj
$WHISK_FEATURES -msimd128
-D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_MMAN -D_WASI_EMULATED_PROCESS_CLOCKS
-DJL_LIBRARY_EXPORTS_INTERNAL -DJL_DISABLE_LIBUNWIND -DUTF8PROC_STATIC $NDEBUG_FLAG
-DJL_BUILD_UNAME=\"Linux\" -DJL_BUILD_ARCH=\"x86_64\"
-DJL_SYSTEM_IMAGE_PATH=\"/dev/null\"
-DJL_STACK_SIZE=2097152
-include stdint.h -include limits.h
-I$HERE/include -I$HERE/jlgen -I$GEN -I$JULIA_SRC -I$JULIA_SRC/support -I$JULIA_SRC/flisp
$OPT -fno-strict-aliasing
-Wno-macro-redefined -Wno-nullability-completeness -Wno-address-of-packed-member
-ferror-limit=8
EOF

# Julia runtime core. Not compiled (the platform layer in src/ stands in):
# signal handling, dlload, and everything C++ (codegen, JIT, debuginfo, processor
# detection, the inference engine, APInt-C). precompile.c is compiled: a module can
# write cache files, as Julia's precompile process does.
CORE="jl_uv jltypes subtype datatype typemap builtins rtutils symbol array genericmemory
 simplevector smallintset module method interpreter gc-stock gc-common gc-pages
 gc-stacks gc-debug gc-page-profiler safepoint task gf toplevel ircode
 runtime_intrinsics opaque_closure mtarraylist codegen-stubs threading jloptions
 staticdata crc32c timing jlapi stackwalk scheduler init sys ast precompile"

JOBS="$OUT/jobs.txt"; : > "$JOBS"
for f in $CORE; do
  echo "$JULIA_SRC/$f.c $OUT/$f.o" >> "$JOBS"
done
# libsupport: Julia's support/Makefile SRCS (asprintf/strptime are Windows-only)
SUPPORT="hashing timefuncs ptrhash operators utf8 ios htable bitvector int2str
 libsupportinit arraylist strtod rle"
for f in $SUPPORT; do
  echo "$JULIA_SRC/support/$f.c $OUT/sup_$f.o" >> "$JOBS"
done
# flisp, the interpreter Julia's front end runs on: flisp/Makefile SRCS (the other
# files of that directory are included by flisp.c)
FLISP="flisp builtins string equalhash table iostream julia_extensions"
for f in $FLISP; do
  echo "$JULIA_SRC/flisp/$f.c $OUT/flisp_$f.o" >> "$JOBS"
done
for src in "$GEN"/*.c "$HERE"/src/*.c "$HERE"/src/*.s; do
  [ -f "$src" ] && echo "$src $OUT/$(basename "${src%.*}").o" >> "$JOBS"
done

# Any header newer than the last full build, or changed flags, rebuilds everything
# (no per-file dependency tracking; a full build takes seconds).
STAMP="$OUT/build.stamp"
if [ ! -f "$STAMP" ] || ! cmp -s "$OUT/cflags.rsp" "$OUT/cflags.rsp.prev" \
   || [ -n "$(find "$HERE/include" "$HERE/jlgen" "$GEN" "$HERE/src" "$JULIA_SRC" \( -name '*.h' -o -name '*.inc' \) -newer "$STAMP" -print -quit)" ]; then
  rm -f "$OUT"/*.o; cp "$OUT/cflags.rsp" "$OUT/cflags.rsp.prev"; touch "$STAMP"
fi

compile_one() {
  local src="$1" obj="$2" extra=()
  # the fallbacks of codegen-stubs.c are compiled under the public names (see gen.sh)
  [ "$(basename "$src")" = "codegen-stubs.c" ] && extra=(-include "$GEN/codegen_fallback_names.h")
  # skip up-to-date objects (flags or any header change → touch cflags.rsp / rm objs)
  if [ -f "$obj" ] && [ "$obj" -nt "$src" ] && [ "$obj" -nt "$STAMP" ]; then return 0; fi
  # assembly takes the target only; the C flags name headers to include
  local flags=("@$OUT/cflags.rsp" "${extra[@]}")
  [ "${src##*.}" = "s" ] && flags=(--target=wasm64-wasip1)
  if LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_CLANG" "${flags[@]}" -c "$src" -o "$obj" 2> "$obj.log"; then
    return 0
  fi
  rm -f "$obj"; echo "FAILED $src  (log: $obj.log)"; return 1
}
export -f compile_one; export OUT TOOL_LIBPATH WHISK_CLANG STAMP HERE GEN

xargs -P "$(nproc)" -L1 bash -c 'compile_one "$0" "$1"' < "$JOBS" | sort > "$OUT/failed.txt"
nfail=$(wc -l < "$OUT/failed.txt")
echo "substrate objects: $(ls "$OUT"/*.o 2>/dev/null | wc -l) of $(wc -l < "$JOBS") in $OUT"
if [ "$nfail" -gt 0 ]; then cat "$OUT/failed.txt"; exit 1; fi

# Assemble what linking a Whisk module needs into one directory: the runtime archive
# and the libraries. This directory is the complete, host-independent product of the
# runtime build. Whisk indexes its symbols on first use (`Whisk.index_runtime`).
LIB="$SYSROOT/lib/wasm64-wasip1"
mkdir -p "$DIST"
rm -f "$DIST/libwhiskrt.a"
# whisk_interpreter.o is linked only into modules with an untrimmed image, and
# codegen-stubs.o into those without Julia's code generator (build-llvm.sh codegen)
cp "$OUT/whisk_interpreter.o" "$DIST/interpreter.o"
cp "$OUT/codegen-stubs.o" "$DIST/nocompiler.o"
LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" rcs "$DIST/libwhiskrt.a" \
  $(ls "$OUT"/*.o | grep -v -e '/whisk_interpreter\.o$' -e '/codegen-stubs\.o$')
cp "$LIB"/crt1-reactor.o "$LIB"/libc.a "$LIB"/libclang_rt.builtins.a \
   "$LIB"/libwasi-emulated-signal.a "$LIB"/libwasi-emulated-process-clocks.a "$DIST/"
# longjmp for LLVM 18's setjmp lowering; for later LLVMs src/whisk_sjlj.c has all of it
rm -f "$DIST/libsetjmp.a"
[ "${LLVM_VERSION%%.*}" -ge 19 ] || cp "$LIB/libsetjmp.a" "$DIST/"
for archive in $RUNTIME_ARCHIVES; do      # the release's libraries: releases/<minor>.env
  cp "$LIB/$archive" "$DIST/"
done
rm -f "$DIST/libwasi-emulated-mman.a"       # mmap comes from src/whisk_posix.c
# which functions of the libraries are variadic (build-deps.sh, library_variadic)
cat "$LIB"/*.variadic 2>/dev/null | sort -u > "$DIST/variadic.txt"
rm -f "$DIST/symbols.txt"
echo "runtime: $DIST ($(du -sh "$DIST" | cut -f1))"
