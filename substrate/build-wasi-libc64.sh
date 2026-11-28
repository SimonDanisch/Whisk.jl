#!/usr/bin/env bash
# Build the wasm64 WASI libc sysroot the substrate links against.
#
# Upstream wasi-libc is wasm32-only (WASI preview1 structs are 32-bit). The wasm64
# port lives in trcrsired/wasi-libc (WebAssembly/wasi-libc PR #444); its imports carry
# a `_wasm64` suffix (fd_write_wasm64, …) which the Whisk JS host provides.
#
# Must be built with the SAME LLVM as Julia's codegen (toolchain.env → Clang 18):
# LLVM 18 emits 32-bit function tables for wasm64, newer LLVMs emit table64, and the
# two cannot be linked into one module.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"
SRC="${SRC:-$WORK/wasi-libc-src}"
SYSROOT="${SYSROOT:-$WHISK_SYSROOT}"
REV=33983baf671eaa50da2ec0f7c9e9eeceb1f089b1   # trcrsired/wasi-libc main == PR #444 head

if [ ! -d "$SRC/.git" ]; then
  git clone https://github.com/trcrsired/wasi-libc "$SRC"
fi
git -C "$SRC" checkout -q "$REV"

# `check-symbols` (part of the default target) compares against an expected-symbols
# list that the fork does not keep current for wasm64; the libraries are complete
# before it runs, so build the `finish` target's prerequisites and skip the check.
# (the tools' libraries are Julia's: only for the build, git must not load them)
LD_LIBRARY_PATH="$TOOL_LIBPATH${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" make -C "$SRC" -j"$(nproc)" WASM64=yes \
  CC="$WHISK_CLANG" AR="$WHISK_LLVM_TOOLS/llvm-ar" NM="$WHISK_LLVM_TOOLS/llvm-nm" \
  SYSROOT="$SYSROOT" finish

echo "wasm64 sysroot: $SYSROOT"
ls "$SYSROOT/lib/wasm64-wasip1"
