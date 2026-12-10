#!/usr/bin/env bash
# Build the native libraries Julia's Base links, for wasm64, from the upstream sources
# of the versions the Julia release pins (deps/*.version; here releases/<minor>.env):
#   pcre2        regular expressions (Base uses one while initializing)
#   utf8proc     Unicode character properties and case mapping
#   suitesparse  the fill-reducing orderings AMD, CAMD, COLAMD and CCOLAMD
#   blis         BLAS and CBLAS (Julia's own BLAS, OpenBLAS, has no wasm target)
#   lapack       the reference LAPACK, in the C translation OpenBLAS ships
#   freetype     font loading and glyph rendering (FreeType2_jll)
#   gmp, mpfr    integers and floating-point numbers of any size (BigInt, BigFloat)
#   cxx          what C++ libraries need: the headers of libc++ and a little of its runtime
#   earcut       triangulation of polygons (EarCut_jll; Makie's legends, filled contours)
#   zlib, libpng compression and PNG images (Zlib_jll, libpng_jll; PNGFiles, Makie's icons)
#   zstd         compression (Zstd_jll; CodecZstd), and decompression of a compressed
#                system image (from Julia 1.13 on)
# Output: <sysroot>/lib/wasm64-wasip1/lib<name>.a, the headers other builds need, and
# lib<name>.variadic for a library with variadic functions.
# Modules only contain what they call: the linker drops the rest.
#
#   ./build-deps.sh              all the release has (LIBRARIES in releases/<minor>.env)
#   ./build-deps.sh gmp mpfr     these only
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"          # the versions: releases/<minor>.env
LIB="$WHISK_SYSROOT/lib/wasm64-wasip1"
INC="$WHISK_SYSROOT/include/wasm64-wasip1"
SRC="$WORK/deps-src"
LIBCXX_VERSION="$LLVM_VERSION"   # the LLVM of the toolchain
mkdir -p "$SRC"

cc() {
  LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_CLANG" --target=wasm64-wasip1 --sysroot="$WHISK_SYSROOT" \
    -O2 $WHISK_FEATURES "$@"
}
archive() {   # archive <lib.a> <objdir>
  rm -f "$1"
  LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" rcs "$1" "$2"/*.o
  echo "$1: $(ls "$2"/*.o | wc -l) objects"
}

wait_for_compiles() {
  local pid failed=0
  for pid in "$@"; do
    wait "$pid" || failed=1
  done
  return "$failed"
}

# --- tools for builds that bring their own build system ---------------------------------
# A compiler, an archiver and a linker under the names such build systems call them by.
# The compiler links as well, which a `configure` script needs to find out what the C
# library has: the linker is Julia's lld, the libraries are named in full because clang
# looks for its runtime library elsewhere.
TOOLS="$SRC/tools"; mkdir -p "$TOOLS"
printf '#!/bin/bash\nPATH="%s:$PATH" LD_LIBRARY_PATH="%s" exec "%s" --target=wasm64-wasip1 --sysroot="%s" %s -msimd128 "$@"\n' \
  "$TOOLS" "$TOOL_LIBPATH" "$WHISK_CLANG" "$WHISK_SYSROOT" "$WHISK_FEATURES" > "$TOOLS/cc"
for tool in ar ranlib nm; do
  printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s/llvm-%s" "$@"\n' "$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS" "$tool" > "$TOOLS/$tool"
done
printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s" -flavor wasm "$@"\n' "$TOOL_LIBPATH" "$WHISK_LLD" > "$TOOLS/wasm-ld"
chmod +x "$TOOLS"/{cc,ar,ranlib,nm,wasm-ld}
# (as a linker flag: libtool would pack an archive named among the libraries into the
# library it builds)
LINK_FLAGS="-nodefaultlibs -Wl,$LIB/libclang_rt.builtins.a"
LINK_LIBS="-lc -lwasi-emulated-signal"

# The variadic functions of a library, written next to it as lib<name>.variadic: one line
# "name fixed-parameters" for each one its headers declare and the archive defines. A
# function's wasm type does not tell whether it is variadic, and whoever calls it has to
# know (Whisk's src/ccall.jl); clang's syntax tree of the headers does tell.
library_variadic() {   # library_variadic <lib.a> <header or -I flag>...
  local library="$1" flags=() headers=() argument; shift
  for argument in "$@"; do
    case "$argument" in -*) flags+=("$argument");; *) headers+=("$argument");; esac
  done
  { printf '#include <stdio.h>\n#include <stdarg.h>\n'; printf '#include "%s"\n' "${headers[@]}"; } \
    | cc "${flags[@]}" -x c -fsyntax-only -Xclang -ast-dump - 2>/dev/null | awk '
        function flush() { if (name != "") print name, count; name = ""; count = 0 }
        /^[|`]-FunctionDecl / {
          flush()
          if ($0 ~ /, \.\.\.\)/) { n = split($0, part, " "); for (i = 1; i <= n; i++) if (part[i] ~ /^\x27/) { name = part[i - 1]; break } }
          next }
        /^[|`]-/ { flush(); next }
        name != "" && /^[| ] [|`]-ParmVarDecl / { count++ }
        END { flush() }' | sort -u \
    | awk 'NR == FNR { defined[$1]; next } $1 in defined' \
        <("$TOOLS/nm" --defined-only --format=just-symbols "$library" 2>/dev/null) - > "${library%.a}.variadic"
  echo "${library%.a}.variadic: $(wc -l < "${library%.a}.variadic") variadic functions"
}

# Julia calls BLAS with 64-bit integers under the names libblastrampoline exports:
# the standard name plus `64_` (dgemm_64_, cblas_ddot64_). A wasm module links its
# BLAS directly, so the library is built with exactly those names: a header of
# `#define dgemm_ dgemm_64_` lines, one per symbol the installed libblastrampoline
# exports, is included into every source file of BLIS and of LAPACK.
BLAS="$SRC/blas-build"; mkdir -p "$BLAS"
# cblas_?gemmt are left alone: BLIS defines their aliases cblas_?gemmtr by name string
nm -D --defined-only "$WHISK_JULIA_LIB"/libblastrampoline.so.5 | awk '$3 ~ /64_$/ {print $3}' | sort -u \
  | grep -v -E '^cblas_[sdcz]gemmtr?64_$' \
  | awk '{print "#define " substr($1, 1, length($1) - 3) " " $1}' > "$BLAS/blas64_names.h"

# PCRE2: 8-bit code units, Unicode, no JIT (sljit has no wasm backend)
build_pcre2() {
  local pids=()
  P="$SRC/pcre2-$PCRE2_VERSION"
  if [ ! -d "$P" ]; then
    curl -fsSL "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.bz2" | tar -xj -C "$SRC"
  fi
  O="$SRC/pcre2-obj"; rm -rf "$O"; mkdir -p "$O"
  cp "$P/src/config.h.generic" "$O/config.h"
  cp "$P/src/pcre2.h.generic" "$O/pcre2.h"
  cp "$P/src/pcre2_chartables.c.dist" "$O/pcre2_chartables.c"
  # the library's source files: all but the table generator, the test programs and
  # (up to 10.44) the parts that other files include
  for source in "$P"/src/pcre2_*.c; do
    f="$(basename "$source" .c)"
    case "$f" in pcre2_dftables|pcre2_fuzzsupport|pcre2_jit_test|pcre2_jit_match|pcre2_jit_misc|pcre2_printint|pcre2_ucptables) continue;; esac
    cc -DHAVE_CONFIG_H -DPCRE2_CODE_UNIT_WIDTH=8 -DSUPPORT_UNICODE -DPCRE2_STATIC \
       -DHAVE_MEMMOVE=1 -DHAVE_STDINT_H=1 -DHAVE_INTTYPES_H=1 \
       -I"$O" -I"$P/src" -c "$source" -o "$O/$f.o" &
    pids+=("$!")
  done
  cc -DHAVE_CONFIG_H -DPCRE2_CODE_UNIT_WIDTH=8 -DSUPPORT_UNICODE -DPCRE2_STATIC \
     -I"$O" -I"$P/src" -c "$O/pcre2_chartables.c" -o "$O/pcre2_chartables.o" &
  pids+=("$!")
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libpcre2-8.a" "$O"
}

build_utf8proc() {
  U="$SRC/utf8proc-$UTF8PROC_VERSION"
  if [ ! -d "$U" ]; then
    curl -fsSL "https://github.com/JuliaStrings/utf8proc/archive/refs/tags/v$UTF8PROC_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  O="$SRC/utf8proc-obj"; rm -rf "$O"; mkdir -p "$O"
  cc -DUTF8PROC_STATIC -c "$U/utf8proc.c" -o "$O/utf8proc.o"
  archive "$LIB/libutf8proc.a" "$O"
  cp "$U/utf8proc.h" "$INC/utf8proc.h"
}

# SuiteSparse orderings.
# Natively four shared libraries (libamd, libcamd, libcolamd, libccolamd) on top of
# libsuitesparseconfig; one archive here. Each source file is its `int` version, and
# the `*_l*` files next to it compile the same code for 64-bit integers.
build_suitesparse() {
  local pids=()
  S="$SRC/SuiteSparse-$SUITESPARSE_VERSION"
  if [ ! -d "$S" ]; then
    curl -fsSL "https://github.com/DrTimothyAldenDavis/SuiteSparse/archive/refs/tags/v$SUITESPARSE_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  O="$SRC/suitesparse-obj"; rm -rf "$O"; mkdir -p "$O"
  for f in "$S"/SuiteSparse_config/SuiteSparse_config.c "$S"/{AMD,CAMD,COLAMD,CCOLAMD}/Source/*.c; do
    cc -I"$S/SuiteSparse_config" -I"$S"/AMD/Include -I"$S"/CAMD/Include -I"$S"/COLAMD/Include -I"$S"/CCOLAMD/Include \
       -c "$f" -o "$O/$(basename "${f%.c}").o" &
    pids+=("$!")
  done
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libsuitesparse.a" "$O"
}

# BLIS: portable C kernels ("generic"), no threads, no operating system services.
build_blis() {
  if [ ! -d "$SRC/blis-$BLIS_VERSION" ]; then
    curl -fsSL "https://github.com/flame/blis/archive/refs/tags/$BLIS_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  rm -rf "$BLAS/blis"; mkdir -p "$BLAS/blis"
  ( cd "$BLAS/blis"
    "$SRC/blis-$BLIS_VERSION/configure" --disable-system --disable-shared --enable-static --disable-threading \
      --int-size=64 --blas-int-size=64 --enable-cblas \
      CC="$TOOLS/cc" AR="$TOOLS/ar" RANLIB="$TOOLS/ranlib" CFLAGS="-include $BLAS/blas64_names.h" generic > configure.log
    make -j"$(nproc)" V=0 > make.log 2>&1 || { tail -30 make.log; exit 1; } )
  cp "$BLAS/blis/lib/generic/libblis.a" "$LIB/libblis.a"
  echo "$LIB/libblis.a: $(LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" t "$LIB/libblis.a" | wc -l) objects"
}

# LAPACK.
# Reference LAPACK is Fortran. OpenBLAS carries a C translation of it (made with f2c,
# for builds without a Fortran compiler), which is compiled here for 64-bit integers
# and with the names libblastrampoline exports, like the BLAS it calls. Left out:
# the `*_extended` refinement routines, which need the extended-precision XBLAS.
#
# This step only produces LLVM bitcode. The translation declares the routines it calls
# inconsistently from file to file, which the wasm linker rejects; unify-lapack.jl
# (run from Julia, with Whisk loaded) makes the calls agree and writes liblapack.a.
build_lapack() {
  if [ ! -d "$SRC/OpenBLAS-$OPENBLAS_VERSION" ]; then
    curl -fsSL "https://github.com/OpenMathLib/OpenBLAS/archive/refs/tags/v$OPENBLAS_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  L="$SRC/OpenBLAS-$OPENBLAS_VERSION/lapack-netlib"
  O="$SRC/lapack-bc"; rm -rf "$O"; mkdir -p "$O"
  ls "$L"/SRC/*.c "$L"/INSTALL/{dlamch,slamch,ilaver,droundup_lwork,sroundup_lwork,dsecnd_NONE,second_NONE}.c \
    | grep -v '_extended\.c$' \
    | xargs -P "$(nproc)" -I{} sh -c '"$0" -O2 -w -DLAPACK_ILP64 -include "$1" -emit-llvm -c "$3" -o "$2/$(basename "${3%.c}").bc"' \
        "$TOOLS/cc" "$BLAS/blas64_names.h" "$O" {}
  echo "$O: $(ls "$O"/*.bc | wc -l) bitcode modules; now run unify-lapack.jl"
}

# FreeType.
# Its own configuration-free build: one source file per module, with the default
# options (the bundled zlib for compressed fonts; no libpng, bzip2, HarfBuzz or
# Brotli). The rasterizer uses setjmp, hence the wasm setjmp option.
build_freetype() {
  local pids=()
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
    pids+=("$!")
  done
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libfreetype.a" "$O"
}

# GMP: its portable C code, without the assembly it has for other processors. Its
# `configure` compiles small generators for the machine doing the build (CC_FOR_BUILD).
build_gmp() {
  G="$SRC/gmp-$GMP_VERSION"
  if [ ! -d "$G" ]; then
    curl -fsSL "https://ftp.gnu.org/gnu/gmp/gmp-$GMP_VERSION.tar.xz" | tar -xJ -C "$SRC"
  fi
  O="$SRC/gmp-build"; rm -rf "$O"; mkdir -p "$O"
  ( cd "$O"
    "$G/configure" --build="$("$G/config.guess")" --host=none --disable-assembly --disable-shared \
      --enable-static --disable-cxx --prefix="$O/install" \
      CC="$TOOLS/cc" CC_FOR_BUILD="${CC_FOR_BUILD:-cc}" AR="$TOOLS/ar" RANLIB="$TOOLS/ranlib" NM="$TOOLS/nm" \
      CFLAGS="-O2 -D_WASI_EMULATED_SIGNAL" LDFLAGS="$LINK_FLAGS" LIBS="$LINK_LIBS" > configure.log 2>&1 \
      || { tail -30 configure.log; exit 1; }
    make -j"$(nproc)" > make.log 2>&1 || { tail -30 make.log; exit 1; }
    make install > install.log 2>&1 || { tail -30 install.log; exit 1; } )
  cp "$O/install/lib/libgmp.a" "$LIB/libgmp.a"
  cp "$O/install/include/gmp.h" "$INC/gmp.h"
  library_variadic "$LIB/libgmp.a" "$INC/gmp.h"
  echo "$LIB/libgmp.a: $(LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" t "$LIB/libgmp.a" | wc -l) objects"
}

# MPFR, on the GMP built above. One thread, so no thread-local state.
build_mpfr() {
  M="$SRC/mpfr-$MPFR_VERSION"
  if [ ! -d "$M" ]; then
    curl -fsSL "https://ftp.gnu.org/gnu/mpfr/mpfr-$MPFR_VERSION.tar.xz" | tar -xJ -C "$SRC"
  fi
  O="$SRC/mpfr-build"; rm -rf "$O"; mkdir -p "$O"
  ( cd "$O"
    "$M/configure" --build="$("$M/config.guess")" --host=wasm64-unknown-wasi --disable-shared --enable-static \
      --disable-thread-safe --with-gmp-include="$INC" --with-gmp-lib="$LIB" --prefix="$O/install" \
      CC="$TOOLS/cc" AR="$TOOLS/ar" RANLIB="$TOOLS/ranlib" NM="$TOOLS/nm" \
      CFLAGS="-O2 -D_WASI_EMULATED_SIGNAL" LDFLAGS="$LINK_FLAGS" LIBS="$LINK_LIBS" > configure.log 2>&1 \
      || { tail -30 configure.log; exit 1; }
    make -j"$(nproc)" > make.log 2>&1 || { tail -30 make.log; exit 1; }
    make install > install.log 2>&1 || { tail -30 install.log; exit 1; } )
  cp "$O/install/lib/libmpfr.a" "$LIB/libmpfr.a"
  library_variadic "$LIB/libmpfr.a" "$O/install/include/mpfr.h" -I"$INC"
  echo "$LIB/libmpfr.a: $(LD_LIBRARY_PATH="$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS/llvm-ar" t "$LIB/libmpfr.a" | wc -l) objects"
}

# C++. The libraries built here use the standard library through its headers only
# (containers, algorithms), so libc++ itself is not built: its headers are configured
# for a system without threads, files or locales, and libwhiskcxx.a has what such code
# still calls at run time. That is allocation, and the function a failed check ends in:
# the libraries are compiled without exceptions, so an error that would throw aborts.
build_cxx() {
  X="$SRC/libcxx-$LIBCXX_VERSION.src"
  if [ ! -d "$X" ]; then
    curl -fsSL "https://github.com/llvm/llvm-project/releases/download/llvmorg-$LIBCXX_VERSION/libcxx-$LIBCXX_VERSION.src.tar.xz" \
      | tar -xJ -C "$SRC" "libcxx-$LIBCXX_VERSION.src/include" "libcxx-$LIBCXX_VERSION.src/vendor"
  fi
  CXXINC="$INC/c++/v1"
  rm -rf "$CXXINC"; mkdir -p "$(dirname "$CXXINC")"
  cp -r "$X/include" "$CXXINC"
  # the two headers libc++'s own build generates
  cp "$X/vendor/llvm/default_assertion_handler.in" "$CXXINC/__assertion_handler"
  # (libc++ 20 states each setting as 0 or 1; before, a setting was a macro that is
  # defined or not)
  if grep -q 'cmakedefine01 _LIBCPP_HAS_THREADS' "$X/include/__config_site.in"; then
    cat > "$CXXINC/__config_site" <<'CONFIG'
#ifndef _LIBCPP___CONFIG_SITE
#define _LIBCPP___CONFIG_SITE
#define _LIBCPP_ABI_VERSION 1
#define _LIBCPP_ABI_NAMESPACE __1
#define _LIBCPP_ABI_FORCE_ITANIUM 0
#define _LIBCPP_ABI_FORCE_MICROSOFT 0
#define _LIBCPP_HAS_MUSL_LIBC 1
#define _LIBCPP_HAS_THREADS 0
#define _LIBCPP_HAS_THREAD_API_PTHREAD 0
#define _LIBCPP_HAS_THREAD_API_EXTERNAL 0
#define _LIBCPP_HAS_THREAD_API_WIN32 0
#define _LIBCPP_HAS_THREAD_API_C11 0
#define _LIBCPP_HAS_MONOTONIC_CLOCK 0
#define _LIBCPP_HAS_TERMINAL 0
#define _LIBCPP_HAS_FILESYSTEM 0
#define _LIBCPP_HAS_RANDOM_DEVICE 0
#define _LIBCPP_HAS_LOCALIZATION 0
#define _LIBCPP_HAS_UNICODE 1
#define _LIBCPP_HAS_WIDE_CHARACTERS 0
#define _LIBCPP_HAS_TIME_ZONE_DATABASE 0
#define _LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS 0
#define _LIBCPP_INSTRUMENTED_WITH_ASAN 0
#define _LIBCPP_PSTL_BACKEND_SERIAL
#define _LIBCPP_HARDENING_MODE_DEFAULT _LIBCPP_HARDENING_MODE_NONE
#endif
CONFIG
  else
    cat > "$CXXINC/__config_site" <<'CONFIG'
#ifndef _LIBCPP___CONFIG_SITE
#define _LIBCPP___CONFIG_SITE
#define _LIBCPP_ABI_VERSION 1
#define _LIBCPP_ABI_NAMESPACE __1
#define _LIBCPP_HAS_MUSL_LIBC
#define _LIBCPP_HAS_NO_THREADS
#define _LIBCPP_HAS_NO_MONOTONIC_CLOCK
#define _LIBCPP_HAS_NO_FILESYSTEM
#define _LIBCPP_HAS_NO_RANDOM_DEVICE
#define _LIBCPP_HAS_NO_LOCALIZATION
#define _LIBCPP_HAS_NO_WIDE_CHARACTERS
#define _LIBCPP_HAS_NO_VENDOR_AVAILABILITY_ANNOTATIONS
#define _LIBCPP_PSTL_CPU_BACKEND_SERIAL
#define _LIBCPP_HARDENING_MODE_DEFAULT _LIBCPP_HARDENING_MODE_NONE
#endif
CONFIG
  fi
  O="$SRC/cxx-obj"; rm -rf "$O"; mkdir -p "$O"
  cat > "$O/support.cpp" <<'SUPPORT'
#include <cstdlib>
#include <new>
void *operator new(std::size_t size) {
    void *memory = std::malloc(size ? size : 1);
    if (memory == nullptr) std::abort();
    return memory;
}
void *operator new[](std::size_t size) { return ::operator new(size); }
void operator delete(void *memory) noexcept { std::free(memory); }
void operator delete[](void *memory) noexcept { std::free(memory); }
void operator delete(void *memory, std::size_t) noexcept { std::free(memory); }
void operator delete[](void *memory, std::size_t) noexcept { std::free(memory); }
// (declared `noexcept` from libc++ 19 on, through this macro)
#ifndef _LIBCPP_VERBOSE_ABORT_NOEXCEPT
#define _LIBCPP_VERBOSE_ABORT_NOEXCEPT
#endif
namespace std { inline namespace __1 {
[[noreturn]] void __libcpp_verbose_abort(const char *, ...) _LIBCPP_VERBOSE_ABORT_NOEXCEPT { std::abort(); }
} }
SUPPORT
  cxx -c "$O/support.cpp" -o "$O/support.o"
  archive "$LIB/libwhiskcxx.a" "$O"
}
cxx() {   # the C++ compiler for libraries; build_cxx provides its headers
  cc -x c++ -std=c++17 -fno-exceptions -fno-rtti -nostdinc++ -isystem "$INC/c++/v1" "$@"
}

# EarCut: mapbox's earcut.hpp behind the C functions EarCut_jll exports.
build_earcut() {
  E="$SRC/earcut-$EARCUT_VERSION"
  if [ ! -d "$E" ]; then
    mkdir -p "$E"
    curl -fsSL "https://raw.githubusercontent.com/mapbox/earcut.hpp/v$EARCUT_VERSION/include/mapbox/earcut.hpp" -o "$E/earcut.h"
    curl -fsSL "https://raw.githubusercontent.com/JuliaPackaging/Yggdrasil/$EARCUT_WRAPPER/E/EarCut/bundled/cwrapper.cpp" -o "$E/cwrapper.cpp"
  fi
  O="$SRC/earcut-obj"; rm -rf "$O"; mkdir -p "$O"
  cxx -c "$E/cwrapper.cpp" -o "$O/cwrapper.o"
  archive "$LIB/libearcut.a" "$O"
}

# zlib: compression (Zlib_jll), and what libpng reads and writes its images with.
build_zlib() {
  local pids=()
  Z="$SRC/zlib-$ZLIB_VERSION"
  if [ ! -d "$Z" ]; then
    curl -fsSL "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  O="$SRC/zlib-obj"; rm -rf "$O"; mkdir -p "$O"
  for f in adler32 compress crc32 deflate gzclose gzlib gzread gzwrite infback inffast inflate inftrees trees uncompr zutil; do
    cc -DHAVE_UNISTD_H -c "$Z/$f.c" -o "$O/$f.o" &
    pids+=("$!")
  done
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libz.a" "$O"
  cp "$Z/zlib.h" "$Z/zconf.h" "$INC/"
  library_variadic "$LIB/libz.a" "$INC/zlib.h"
}

# libpng: PNG images (libpng_jll), which PNGFiles reads and writes. Makie loads its icons
# with it while it is precompiled. Its errors are longjmps; no SIMD of any processor.
build_libpng() {
  local pids=()
  P="$SRC/libpng-$LIBPNG_VERSION"
  if [ ! -d "$P" ]; then
    curl -fsSL "https://github.com/pnggroup/libpng/archive/refs/tags/v$LIBPNG_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  cp "$P/scripts/pnglibconf.h.prebuilt" "$P/pnglibconf.h"
  O="$SRC/libpng-obj"; rm -rf "$O"; mkdir -p "$O"
  for f in "$P"/png*.c; do
    [ "$(basename "$f")" = "pngtest.c" ] && continue
    cc -mllvm -wasm-enable-sjlj -DPNG_ARM_NEON_OPT=0 -DPNG_INTEL_SSE_OPT=0 -DPNG_POWERPC_VSX_OPT=0 \
       -DPNG_MIPS_MSA_OPT=0 -DPNG_LOONGARCH_LSX_OPT=0 -DPNG_RISCV_RVV_OPT=0 \
       -I"$P" -I"$INC" -c "$f" -o "$O/$(basename "${f%.c}").o" &
    pids+=("$!")
  done
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libpng16.a" "$O"
  cp "$P/png.h" "$P/pngconf.h" "$P/pnglibconf.h" "$INC/"
  # (png.h includes setjmp.h, which wants the lowering of setjmp named)
  library_variadic "$LIB/libpng16.a" -mllvm -wasm-enable-sjlj -I"$INC" "$INC/png.h"
}

# zstd: compression (Zstd_jll, which CodecZstd calls while it is loaded) and
# decompression (from Julia 1.13 on a system image may be stored compressed).
build_zstd() {
  local pids=()
  Z="$SRC/zstd-$ZSTD_VERSION"
  if [ ! -d "$Z" ]; then
    curl -fsSL "https://github.com/facebook/zstd/releases/download/v$ZSTD_VERSION/zstd-$ZSTD_VERSION.tar.gz" | tar -xz -C "$SRC"
  fi
  O="$SRC/zstd-obj"; rm -rf "$O"; mkdir -p "$O"
  for f in "$Z"/lib/common/*.c "$Z"/lib/compress/*.c "$Z"/lib/decompress/*.c; do
    # (its assembly is for x86-64)
    cc -DZSTD_DISABLE_ASM -c "$f" -o "$O/$(basename "${f%.c}").o" &
    pids+=("$!")
  done
  wait_for_compiles "${pids[@]}"
  archive "$LIB/libzstd.a" "$O"
  cp "$Z/lib/zstd.h" "$Z/lib/zstd_errors.h" "$INC/"
}

[ $# -gt 0 ] || set -- $LIBRARIES
for library in "$@"; do
  "build_$library"
done
