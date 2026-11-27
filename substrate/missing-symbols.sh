#!/usr/bin/env bash
# List symbols the runtime objects reference that nothing linked into a module defines
# (runtime objects + libc + compiler-rt). Empty output = the runtime is self-contained.
# Extra objects (e.g. an image kernel.o) can be passed as arguments.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/toolchain.env"
NM() { LD_LIBRARY_PATH="$WHISK_TOOL_LIBPATH:$WHISK_LLVM_TOOLS/../lib" "$WHISK_LLVM_TOOLS/llvm-nm" "$@" 2>/dev/null; }
L="$WHISK_SYSROOT/lib/wasm64-wasip1"
T="$(mktemp -d)"
NM --defined-only "$WHISK_SUBOBJ"/*.o "$@" "$L"/libc.a "$L"/libsetjmp.a "$L"/libclang_rt.builtins.a \
   "$L"/libwasi-emulated-mman.a "$L"/libwasi-emulated-signal.a "$L"/libwasi-emulated-process-clocks.a "$L"/libdl.a \
   | awk 'NF==3 {print $3}' | sort -u > "$T/def"
NM --undefined-only "$WHISK_SUBOBJ"/*.o "$@" | awk 'NF==2 && $1=="U" {print $2}' | sort -u > "$T/undef"
comm -23 "$T/undef" "$T/def" | grep -vx '__stack_pointer\|__indirect_function_table\|__memory_base\|__table_base' || true
rm -rf "$T"
