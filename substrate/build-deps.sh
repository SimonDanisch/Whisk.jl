#!/usr/bin/env bash
# Build the native libraries Julia's Base links, for wasm64, from the upstream sources
# of the versions the Julia release pins (deps/*.version):
#   PCRE2        regular expressions (Base uses one while initializing)
#   utf8proc     Unicode character properties and case mapping
#   SuiteSparse  the fill-reducing orderings AMD, CAMD, COLAMD and CCOLAMD
#   BLIS         BLAS and CBLAS (Julia's own BLAS, OpenBLAS, has no wasm target)
#   LAPACK       the reference LAPACK, in the C translation OpenBLAS ships
#   FreeType     font loading and glyph rendering (FreeType2_jll)
# Output: <sysroot>/lib/wasm64-wasip1/lib{pcre2-8,utf8proc,suitesparse,blis,lapack,freetype}.a
# and the utf8proc header.
# Modules only contain what they call: the linker drops the rest.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/toolchain.env"
TOOL_LIBPATH="$WHISK_TOOL_LIBPATH:$WHISK_LLVM_TOOLS/../lib"
LIB="$WHISK_SYSROOT/lib/wasm64-wasip1"
INC="$WHISK_SYSROOT/include/wasm64-wasip1"
SRC="$HERE/deps-src"
PCRE2_VERSION=10.44
UTF8PROC_VERSION=2.10.0
SUITESPARSE_VERSION=7.8.3
BLIS_VERSION=2.1
OPENBLAS_VERSION=0.3.29
FREETYPE_VERSION=2.15.0
mkdir -p "$SRC"

cc() {
  LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_CLANG" --target=wasm64-wasip1 --sysroot="$WHISK_SYSROOT" \
    -O2 -mtail-call -msign-ext -mbulk-memory -mmutable-globals -mnontrapping-fptoint "$@"
}
archive() {   # archive <lib.a> <objdir>
  rm -f "$1"
  LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" rcs "$1" "$2"/*.o
  echo "$1: $(ls "$2"/*.o | wc -l) objects"
}

# --- PCRE2 (8-bit code units, Unicode, no JIT: sljit has no wasm backend) ---------------
P="$SRC/pcre2-$PCRE2_VERSION"
if [ ! -d "$P" ]; then
  curl -fsSL "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.bz2" | tar -xj -C "$SRC"
fi
O="$SRC/pcre2-obj"; rm -rf "$O"; mkdir -p "$O"
cp "$P/src/config.h.generic" "$O/config.h"
cp "$P/src/pcre2.h.generic" "$O/pcre2.h"
cp "$P/src/pcre2_chartables.c.dist" "$O/pcre2_chartables.c"
for f in auto_possess chkdint compile config context convert dfa_match error extuni find_bracket \
         jit_compile maketables match match_data newline ord2utf pattern_info script_run \
         serialize string_utils study substitute substring tables ucd valid_utf xclass; do
  cc -DHAVE_CONFIG_H -DPCRE2_CODE_UNIT_WIDTH=8 -DSUPPORT_UNICODE -DPCRE2_STATIC \
     -DHAVE_MEMMOVE=1 -DHAVE_STDINT_H=1 -DHAVE_INTTYPES_H=1 \
     -I"$O" -I"$P/src" -c "$P/src/pcre2_$f.c" -o "$O/pcre2_$f.o" &
done
cc -DHAVE_CONFIG_H -DPCRE2_CODE_UNIT_WIDTH=8 -DSUPPORT_UNICODE -DPCRE2_STATIC \
   -I"$O" -I"$P/src" -c "$O/pcre2_chartables.c" -o "$O/pcre2_chartables.o" &
wait
archive "$LIB/libpcre2-8.a" "$O"

# --- utf8proc -----------------------------------------------------------------------
U="$SRC/utf8proc-$UTF8PROC_VERSION"
if [ ! -d "$U" ]; then
  curl -fsSL "https://github.com/JuliaStrings/utf8proc/archive/refs/tags/v$UTF8PROC_VERSION.tar.gz" | tar -xz -C "$SRC"
fi
O="$SRC/utf8proc-obj"; rm -rf "$O"; mkdir -p "$O"
cc -DUTF8PROC_STATIC -c "$U/utf8proc.c" -o "$O/utf8proc.o"
archive "$LIB/libutf8proc.a" "$O"
cp "$U/utf8proc.h" "$INC/utf8proc.h"

# --- SuiteSparse orderings ----------------------------------------------------------
# Natively four shared libraries (libamd, libcamd, libcolamd, libccolamd) on top of
# libsuitesparseconfig; one archive here. Each source file is its `int` version, and
# the `*_l*` files next to it compile the same code for 64-bit integers.
S="$SRC/SuiteSparse-$SUITESPARSE_VERSION"
if [ ! -d "$S" ]; then
  curl -fsSL "https://github.com/DrTimothyAldenDavis/SuiteSparse/archive/refs/tags/v$SUITESPARSE_VERSION.tar.gz" | tar -xz -C "$SRC"
fi
O="$SRC/suitesparse-obj"; rm -rf "$O"; mkdir -p "$O"
for f in "$S"/SuiteSparse_config/SuiteSparse_config.c "$S"/{AMD,CAMD,COLAMD,CCOLAMD}/Source/*.c; do
  cc -I"$S/SuiteSparse_config" -I"$S"/AMD/Include -I"$S"/CAMD/Include -I"$S"/COLAMD/Include -I"$S"/CCOLAMD/Include \
     -c "$f" -o "$O/$(basename "${f%.c}").o" &
done
wait
archive "$LIB/libsuitesparse.a" "$O"

# --- BLAS ---------------------------------------------------------------------------
# Julia calls BLAS with 64-bit integers under the names libblastrampoline exports:
# the standard name plus `64_` (dgemm_64_, cblas_ddot64_). A wasm module links its
# BLAS directly, so the library is built with exactly those names: a header of
# `#define dgemm_ dgemm_64_` lines, one per symbol the installed libblastrampoline
# exports, is included into every source file. It also serves the LAPACK build.
BLAS="$SRC/blas-build"; mkdir -p "$BLAS"
# cblas_?gemmt are left alone: BLIS defines their aliases cblas_?gemmtr by name string
nm -D --defined-only "$WHISK_JULIA_LIB"/libblastrampoline.so.5 | awk '$3 ~ /64_$/ {print $3}' | sort -u \
  | grep -v -E '^cblas_[sdcz]gemmtr?64_$' \
  | awk '{print "#define " substr($1, 1, length($1) - 3) " " $1}' > "$BLAS/blas64_names.h"
printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s" --target=wasm64-wasip1 --sysroot="%s" -mtail-call -msign-ext -mbulk-memory -mmutable-globals -mnontrapping-fptoint -msimd128 "$@"\n' \
  "$TOOL_LIBPATH" "$WHISK_CLANG" "$WHISK_SYSROOT" > "$BLAS/cc"
for tool in ar ranlib; do
  printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s/llvm-%s" "$@"\n' "$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS" "$tool" > "$BLAS/$tool"
done
chmod +x "$BLAS/cc" "$BLAS/ar" "$BLAS/ranlib"

# BLIS: portable C kernels ("generic"), no threads, no operating system services.
if [ ! -d "$SRC/blis-$BLIS_VERSION" ]; then
  curl -fsSL "https://github.com/flame/blis/archive/refs/tags/$BLIS_VERSION.tar.gz" | tar -xz -C "$SRC"
fi
rm -rf "$BLAS/blis"; mkdir -p "$BLAS/blis"
( cd "$BLAS/blis"
  "$SRC/blis-$BLIS_VERSION/configure" --disable-system --disable-shared --enable-static --disable-threading \
    --int-size=64 --blas-int-size=64 --enable-cblas \
    CC="$BLAS/cc" AR="$BLAS/ar" RANLIB="$BLAS/ranlib" CFLAGS="-include $BLAS/blas64_names.h" generic > configure.log
  make -j"$(nproc)" V=0 > make.log 2>&1 || { tail -30 make.log; exit 1; } )
cp "$BLAS/blis/lib/generic/libblis.a" "$LIB/libblis.a"
echo "$LIB/libblis.a: $(LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" t "$LIB/libblis.a" | wc -l) objects"

# --- LAPACK -------------------------------------------------------------------------
# Reference LAPACK is Fortran. OpenBLAS carries a C translation of it (made with f2c,
# for builds without a Fortran compiler), which is compiled here for 64-bit integers
# and with the names libblastrampoline exports, like the BLAS it calls. Left out:
# the `*_extended` refinement routines, which need the extended-precision XBLAS.
#
# This step only produces LLVM bitcode. The translation declares the routines it calls
# inconsistently from file to file, which the wasm linker rejects; unify-lapack.jl
# (run from Julia, with Whisk loaded) makes the calls agree and writes liblapack.a.
if [ ! -d "$SRC/OpenBLAS-$OPENBLAS_VERSION" ]; then
  curl -fsSL "https://github.com/OpenMathLib/OpenBLAS/archive/refs/tags/v$OPENBLAS_VERSION.tar.gz" | tar -xz -C "$SRC"
fi
L="$SRC/OpenBLAS-$OPENBLAS_VERSION/lapack-netlib"
O="$SRC/lapack-bc"; rm -rf "$O"; mkdir -p "$O"
ls "$L"/SRC/*.c "$L"/INSTALL/{dlamch,slamch,ilaver,droundup_lwork,sroundup_lwork,dsecnd_NONE,second_NONE}.c \
  | grep -v '_extended\.c$' \
  | xargs -P "$(nproc)" -I{} sh -c '"$0" -O2 -w -DLAPACK_ILP64 -include "$1" -emit-llvm -c "$3" -o "$2/$(basename "${3%.c}").bc"' \
      "$BLAS/cc" "$BLAS/blas64_names.h" "$O" {}
echo "$O: $(ls "$O"/*.bc | wc -l) bitcode modules; now run unify-lapack.jl"

# --- FreeType -----------------------------------------------------------------------
# Its own configuration-free build: one source file per module, with the default
# options (the bundled zlib for compressed fonts; no libpng, bzip2, HarfBuzz or
# Brotli). The rasterizer uses setjmp, hence the wasm setjmp option.
FT_TAG="VER-${FREETYPE_VERSION//./-}"
T="$SRC/freetype-$FT_TAG"
if [ ! -d "$T" ]; then
  curl -fsSL "https://github.com/freetype/freetype/archive/refs/tags/$FT_TAG.tar.gz" | tar -xz -C "$SRC"
fi
O="$SRC/freetype-obj"; rm -rf "$O"; mkdir -p "$O"
for f in base/ftsystem base/ftinit base/ftdebug base/ftbase base/ftbbox base/ftglyph base/ftbdf base/ftbitmap \
         base/ftcid base/ftfstype base/ftgasp base/ftgxval base/ftmm base/ftotval base/ftpatent base/ftpfr \
         base/ftstroke base/ftsynth base/fttype1 base/ftwinfnt bdf/bdf cff/cff cid/type1cid hvf/hvf pcf/pcf \
         pfr/pfr sfnt/sfnt truetype/truetype type1/type1 type42/type42 winfonts/winfnt raster/raster sdf/sdf \
         smooth/smooth svg/svg autofit/autofit cache/ftcache gzip/ftgzip lzw/ftlzw bzip2/ftbzip2 \
         gxvalid/gxvalid otvalid/otvalid psaux/psaux pshinter/pshinter psnames/psnames; do
  cc -mllvm -wasm-enable-sjlj -DFT2_BUILD_LIBRARY -I"$T/include" -c "$T/src/$f.c" -o "$O/$(basename "$f").o" &
done
wait
archive "$LIB/libfreetype.a" "$O"
