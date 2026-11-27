#!/usr/bin/env bash
# Build LLVM's compiler-rt builtins for wasm64 → <sysroot>/lib/wasm64-wasip1/libclang_rt.builtins.a
#
# Clang lowers 128-bit integer arithmetic, `long double` (binary128 on wasm), Float16
# conversions, powi and out-of-line atomics to calls into this library. Neither the
# sysroot nor Clang_jll ships it for wasm64, so it is built from the compiler-rt
# sources of the same LLVM release as the compiler.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/toolchain.env"
TOOL_LIBPATH="$WHISK_TOOL_LIBPATH:$WHISK_LLVM_TOOLS/../lib"
SRC="$HERE/compiler-rt-src"
TAG=llvmorg-18.1.7
OUT="$HERE/build-compiler-rt"
LIB="$WHISK_SYSROOT/lib/wasm64-wasip1/libclang_rt.builtins.a"

if [ ! -d "$SRC/.git" ]; then
  git clone -q --depth 1 --filter=blob:none --sparse --branch "$TAG" https://github.com/llvm/llvm-project "$SRC"
  git -C "$SRC" sparse-checkout set compiler-rt/lib/builtins
fi
# Two functions are declared with types that only wasm64 tells apart from what the
# compiler calls them with (patches/compiler-rt-wasm64.patch): the size argument of the
# generic __atomic_* entry points (size_t per the libatomic ABI, `int` in compiler-rt),
# and the result of the floating point comparisons (i32 in LLVM's wasm lowering,
# `long` in compiler-rt). Native ABIs tolerate both; a wasm call must match exactly.
git -C "$SRC" checkout -q -- compiler-rt/lib/builtins
patch -s -d "$SRC" -p1 < "$HERE/patches/compiler-rt-wasm64.patch"
B="$SRC/compiler-rt/lib/builtins"
rm -rf "$OUT"; mkdir -p "$OUT"

# The generic (pure C) builtins. Left out: what needs an OS or an unwinder
# (executable stacks, cache flushing, emulated TLS, the gcc personality, eprintf),
# CPU feature detection, and the Apple/ARM-only files.
SKIP="enable_execute_stack clear_cache emutls gcc_personality_v0 eprintf os_version_check
 trampoline_setup cpu_model fp_mode aarch64 apple_versioning atomic_flag_clear
 atomic_flag_clear_explicit atomic_flag_test_and_set atomic_flag_test_and_set_explicit
 atomic_signal_fence atomic_thread_fence truncdfbf2 truncsfbf2 extendbfsf2
 divsc3 divdc3 divtc3 divxc3 mulsc3 muldc3 multc3 mulxc3
 crtbegin crtend floatdixf floatundixf fixxfdi fixxfti fixunsxfdi fixunsxfsi fixunsxfti floattixf floatuntixf powixf2"
jobs=()
for src in "$B"/*.c; do
  b=$(basename "$src" .c)
  case " $(echo $SKIP) " in *" $b "*) continue;; esac
  echo "$src $OUT/$b.o"
done > "$OUT/jobs.txt"

compile_one() {
  LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_CLANG" --target=wasm64-wasip1 --sysroot="$WHISK_SYSROOT" \
    -O2 -fno-builtin -fvisibility=hidden -DVISIBILITY_HIDDEN -std=c11 \
    -mtail-call -msign-ext -mbulk-memory -mmutable-globals -mnontrapping-fptoint \
    -c "$1" -o "$2" 2> "$2.log" || { rm -f "$2"; echo "FAILED $1"; }
}
export -f compile_one; export TOOL_LIBPATH WHISK_CLANG WHISK_SYSROOT
xargs -P "$(nproc)" -L1 bash -c 'compile_one "$0" "$1"' < "$OUT/jobs.txt" | sort > "$OUT/failed.txt"
if [ -s "$OUT/failed.txt" ]; then cat "$OUT/failed.txt"; exit 1; fi
rm -f "$LIB"
LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" rcs "$LIB" "$OUT"/*.o
echo "$LIB: $(ls "$OUT"/*.o | wc -l) objects"
