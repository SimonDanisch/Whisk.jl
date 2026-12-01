#!/usr/bin/env bash
# Build LLVM, with the WebAssembly backend only, and Julia's code generator for wasm64:
# the compiler of a module that compiles at run time. A module that only runs what it
# was built with needs none of this.
#
#   ./build-llvm.sh              all steps
#   ./build-llvm.sh cxx llvm     these only
#
# Steps, each skipped when its product is there:
#   source   the LLVM of the Julia release (Julia's fork, releases/<minor>.env), with
#            the changes its support library needs on WASI (patches/llvm-<major>-wasi.patch,
#            from the YoWASP project's LLVM, see THIRD_PARTY.md) and with the WebAssembly
#            target registered as one that has a JIT (patches/llvm-wasm-jit.patch)
#   native   the table generators, for the host: the build of LLVM runs them
#   cxx      libc++ and libc++abi for wasm64, without exceptions, on the C library's
#            stand-in for threads (LLVM is C++ throughout; the runtime itself only
#            needs libc++'s headers, build-deps.sh cxx)
#   llvm     the libraries of LLVM
#   codegen  Julia's code generator, built against them, with Whisk's linker of the
#            code it compiles (compiler/), and all of it as one object. That object also
#            has LLVM's C interface and LLVM.jl's additions to it (LLVMExtra): what
#            LLVM.jl in a module calls, and through it the packages that compile for
#            other targets than the module (GPUCompiler)
# Output: dist/<release>/compiler/compiler.o. On the way: work/<release>/llvm-wasm (the
# libraries in lib/, the headers in include/ and in the source), and libc++ in
# work/<release>/llvm-cxx/install.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"
SRC="$WORK/llvm-src"
NATIVE="$WORK/llvm-native"
CXX="$WORK/llvm-cxx"
# ASSERTS=1: a second build of LLVM that checks its own invariants (bring-up)
ASSERTS="${ASSERTS:-0}"
OUT="$WORK/llvm-wasm"; [ "$ASSERTS" = "1" ] && OUT="$WORK/llvm-wasm-assert"
TOOLS="$WORK/llvm-tools"
EXTRA="$WORK/llvmjl-src/deps/LLVMExtra"
JOBS="$(nproc)"
TARGET=wasm64-wasip1
LIB="$WHISK_SYSROOT/lib/$TARGET"

# Only what is built is checked out: LLVM itself and the C++ library, without their
# tests. The whole repository is 150 000 files, more than half of them tests.
fetch_source() {
  [ -d "$SRC/llvm" ] && return 0
  rm -rf "$SRC"
  git clone --quiet --depth 1 --branch "$LLVM_BRANCH" --filter=blob:none --no-checkout \
    https://github.com/JuliaLang/llvm-project.git "$SRC"
  git -C "$SRC" sparse-checkout set --no-cone \
    '/llvm/' '/libcxx/' '/libcxxabi/' '/libc/' '/runtimes/' '/cmake/' '/third-party/' \
    '!/llvm/test/' '!/llvm/unittests/' '!/llvm/docs/' '!/llvm/benchmarks/' '!/llvm/examples/' \
    '!/libcxx/test/' '!/libcxxabi/test/' '!/libc/test/'
  git -C "$SRC" checkout --quiet
  # (the WASI patch also changes clang, which is not checked out)
  git -C "$SRC" apply --exclude='clang/*' "$HERE/patches/llvm-${LLVM_VERSION%%.*}-wasi.patch"
  git -C "$SRC" apply "$HERE/patches/llvm-wasm-jit.patch"
}

# LLVM.jl's additions to LLVM's C interface, of the LLVM.jl version that is named in
# env.sh: its Julia half looks functions up by name and expects those of its own version.
fetch_llvmextra() {
  [ -f "$EXTRA/include/LLVMExtra.h" ] && return 0
  rm -rf "$WORK/llvmjl-src"
  git clone --quiet --depth 1 --branch "v$LLVMJL_VERSION" --no-checkout \
    https://github.com/JuliaLLVM/LLVM.jl.git "$WORK/llvmjl-src"
  git -C "$WORK/llvmjl-src" sparse-checkout set --no-cone '/deps/LLVMExtra/'
  git -C "$WORK/llvmjl-src" checkout --quiet
}

build_native() {
  [ -x "$NATIVE/bin/llvm-tblgen" ] && return 0
  # (a host compiler newer than this LLVM misses <cstdint> in some of its headers)
  cmake -S "$SRC/llvm" -B "$NATIVE" -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS="-include cstdint" -DLLVM_TARGETS_TO_BUILD=WebAssembly -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF > "$WORK/llvm-native-configure.log" 2>&1 \
    || { tail -30 "$WORK/llvm-native-configure.log"; exit 1; }
  make -C "$NATIVE" -j"$JOBS" llvm-tblgen llvm-min-tblgen > "$WORK/llvm-native-build.log" 2>&1 \
    || { tail -30 "$WORK/llvm-native-build.log"; exit 1; }
  ls -l "$NATIVE/bin"
}

# A compiler and a linker under the names CMake calls them by. Clang comes from Clang_jll
# and finds its own libraries through LD_LIBRARY_PATH; it links with Julia's lld, which
# it looks for as `wasm-ld`.
make_tools() {
  mkdir -p "$TOOLS"
  local flags="--target=$TARGET --sysroot=\"$WHISK_SYSROOT\" $WHISK_FEATURES"
  printf '#!/bin/bash\nPATH="%s:$PATH" LD_LIBRARY_PATH="%s" exec "%s" %s "$@"\n' \
    "$TOOLS" "$TOOL_LIBPATH" "$WHISK_CLANG" "$flags" > "$TOOLS/cc"
  printf '#!/bin/bash\nPATH="%s:$PATH" LD_LIBRARY_PATH="%s" exec "%s" --driver-mode=g++ %s "$@"\n' \
    "$TOOLS" "$TOOL_LIBPATH" "$WHISK_CLANG" "$flags" > "$TOOLS/c++"
  for tool in ar ranlib nm; do
    printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s/llvm-%s" "$@"\n' "$TOOL_LIBPATH" "$WHISK_LLVM_TOOLS" "$tool" > "$TOOLS/$tool"
  done
  printf '#!/bin/bash\nLD_LIBRARY_PATH="%s" exec "%s" -flavor wasm "$@"\n' "$TOOL_LIBPATH" "$WHISK_LLD" > "$TOOLS/wasm-ld"
  chmod +x "$TOOLS"/{cc,c++,ar,ranlib,nm,wasm-ld}
}

# The CMake toolchain of a build for wasm64: toolchain_file <name> <C++ flags> <C++ libraries>.
# The C library's stand-ins for signals, memory mapping, process times and threads are
# what LLVM's support library and libc++ expect of a POSIX system. Programs are linked
# for real in the checks of what the C library has, with the libraries named in full
# (clang looks for its runtime library elsewhere).
# (llvm/stdint64.h: the constants of 64-bit integers with the types of those integers;
# include/: resource limits, which the C library does not declare)
EMULATED="-D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_MMAN -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_PTHREAD -include $HERE/llvm/stdint64.h -I$HERE/include"
EMULATED_LIBS="-lc -lwasi-emulated-signal -lwasi-emulated-mman -lwasi-emulated-process-clocks -lwasi-emulated-pthread"
toolchain_file() {
  local file="$WORK/llvm-toolchain-$1.cmake"
  {
    echo "set(CMAKE_SYSTEM_NAME WASI)"
    echo "set(CMAKE_SYSTEM_VERSION 1)"
    echo "set(CMAKE_SYSTEM_PROCESSOR wasm64)"
    echo "set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)"
    echo "set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)"
    echo "set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)"
    echo "set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)"
    echo "set(CMAKE_C_COMPILER $TOOLS/cc)"
    echo "set(CMAKE_CXX_COMPILER $TOOLS/c++)"
    echo "set(CMAKE_AR $TOOLS/ar)"
    echo "set(CMAKE_RANLIB $TOOLS/ranlib)"
    echo "set(CMAKE_NM $TOOLS/nm)"
    echo "set(CMAKE_C_FLAGS_INIT \"$EMULATED\")"
    echo "set(CMAKE_CXX_FLAGS_INIT \"$EMULATED $2\")"
    echo "set(CMAKE_EXE_LINKER_FLAGS_INIT \"-nodefaultlibs -Wl,$LIB/libclang_rt.builtins.a\")"
    echo "set(CMAKE_C_STANDARD_LIBRARIES \"$EMULATED_LIBS\")"
    echo "set(CMAKE_CXX_STANDARD_LIBRARIES \"$3 $EMULATED_LIBS\")"
  } > "$file"
  echo "$file"
}

# libc++ is built from its own headers and installed apart from the sysroot, whose
# libc++ headers are configured for the little the runtime needs of them.
build_cxx() {
  [ -f "$CXX/install/lib/libc++.a" ] && [ -f "$CXX/install/lib/libc++abi.a" ] && return 0
  make_tools
  local toolchain; toolchain="$(toolchain_file cxx "" "")"
  rm -rf "$CXX"
  cmake -S "$SRC/runtimes" -B "$CXX/build" -G "Unix Makefiles" \
    -DCMAKE_TOOLCHAIN_FILE="$toolchain" -DCMAKE_BUILD_TYPE=Release \
    -DLLVM_ENABLE_RUNTIMES="libcxx;libcxxabi" -DLLVM_INCLUDE_TESTS=OFF \
    -DCMAKE_CXX_COMPILER_WORKS=ON -DCMAKE_INSTALL_PREFIX="$CXX/install" \
    -DLIBCXX_ENABLE_THREADS=ON -DLIBCXX_HAS_PTHREAD_API=ON -DLIBCXX_HAS_EXTERNAL_THREAD_API=OFF \
    -DLIBCXX_HAS_WIN32_THREAD_API=OFF -DLIBCXX_ENABLE_SHARED=OFF -DLIBCXX_ENABLE_EXPERIMENTAL_LIBRARY=OFF \
    -DLIBCXX_ENABLE_EXCEPTIONS=OFF -DLIBCXX_ENABLE_FILESYSTEM=ON \
    -DLIBCXX_ENABLE_ABI_LINKER_SCRIPT=OFF -DLIBCXX_CXX_ABI=libcxxabi \
    -DLIBCXX_CXX_ABI_INCLUDE_PATHS="$SRC/libcxxabi/include" -DLIBCXX_HAS_MUSL_LIBC=ON \
    -DLIBCXX_INCLUDE_BENCHMARKS=OFF -DLIBCXX_INCLUDE_TESTS=OFF \
    -DLIBCXXABI_ENABLE_EXCEPTIONS=OFF -DLIBCXXABI_ENABLE_SHARED=OFF -DLIBCXXABI_SILENT_TERMINATE=ON \
    -DLIBCXXABI_ENABLE_THREADS=ON -DLIBCXXABI_HAS_PTHREAD_API=ON -DLIBCXXABI_HAS_EXTERNAL_THREAD_API=OFF \
    -DLIBCXXABI_HAS_WIN32_THREAD_API=OFF -DLIBCXXABI_USE_LLVM_UNWINDER=OFF -DLIBCXXABI_INCLUDE_TESTS=OFF \
    > "$WORK/llvm-cxx-configure.log" 2>&1 || { tail -40 "$WORK/llvm-cxx-configure.log"; exit 1; }
  make -C "$CXX/build" -j"$JOBS" install-cxx install-cxxabi > "$WORK/llvm-cxx-build.log" 2>&1 \
    || { grep -n "error" "$WORK/llvm-cxx-build.log" | head -30; tail -5 "$WORK/llvm-cxx-build.log"; exit 1; }
  ls -l "$CXX/install/lib"
}

build_llvm() {
  [ -f "$OUT/lib/libLLVMOrcJIT.a" ] && return 0
  make_tools
  local toolchain
  toolchain="$(toolchain_file llvm "-nostdinc++ -isystem $CXX/install/include/c++/v1" "$CXX/install/lib/libc++.a $CXX/install/lib/libc++abi.a")"
  cmake -S "$SRC/llvm" -B "$OUT" -G "Unix Makefiles" \
    -DCMAKE_TOOLCHAIN_FILE="$toolchain" -DCMAKE_BUILD_TYPE=Release \
    -DLLVM_NATIVE_TOOL_DIR="$NATIVE/bin" -DLLVM_TABLEGEN="$NATIVE/bin/llvm-tblgen" \
    -DLLVM_TARGETS_TO_BUILD=WebAssembly \
    -DLLVM_DEFAULT_TARGET_TRIPLE=wasm64-unknown-wasi -DLLVM_HOST_TRIPLE=wasm64-unknown-wasi \
    -DLLVM_BUILD_SHARED_LIBS=OFF -DLLVM_ENABLE_PIC=OFF -DLLVM_ENABLE_THREADS=OFF \
    -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TOOLS=ON -DLLVM_BUILD_UTILS=OFF -DLLVM_INCLUDE_UTILS=OFF \
    -DLLVM_INCLUDE_RUNTIMES=OFF -DLLVM_BUILD_RUNTIME=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_BACKTRACES=OFF \
    -DLLVM_ENABLE_CRASH_OVERRIDES=OFF -DLLVM_ENABLE_PLUGINS=OFF -DLLVM_ENABLE_BINDINGS=OFF \
    -DLLVM_ENABLE_ASSERTIONS="$([ "$ASSERTS" = "1" ] && echo ON || echo OFF)" -DLLVM_ENABLE_RTTI=OFF -DLLVM_ENABLE_EH=OFF \
    > "$WORK/llvm-wasm-configure.log" 2>&1 || { tail -40 "$WORK/llvm-wasm-configure.log"; exit 1; }
  # every library of LLVM (Julia's code generator uses most of them); -k: all the
  # errors of a first build at once
  make -C "$OUT" -k -j"$JOBS" llvm-libraries \
    > "$WORK/llvm-wasm-build.log" 2>&1 \
    || { grep -n "error:" "$WORK/llvm-wasm-build.log" | head -40; tail -5 "$WORK/llvm-wasm-build.log"; exit 1; }
  ls "$OUT/lib" | wc -l
  du -sh "$OUT/lib"
}

# Julia's code generator (natively libjulia-codegen) and Whisk's own part of the compiler
# (compiler/), as one archive for wasm64. Every file is attempted; failing files are
# listed at the end (logs next to the objects).
compile_codegen() {
  local src="$1" obj="$2"
  # (no dependency tracking: changed flags build everything again, a changed header
  # needs the objects removed)
  if [ -f "$obj" ] && [ "$obj" -nt "$src" ] && [ "$obj" -nt "$OBJECTS/cxxflags.rsp.prev" ]; then return 0; fi
  if "$TOOLS/c++" "@$OBJECTS/cxxflags.rsp" -c "$src" -o "$obj" 2> "$obj.log"; then return 0; fi
  rm -f "$obj"; echo "FAILED $src  (log: $obj.log)"; return 1
}
build_codegen() {
  make_tools
  fetch_llvmextra
  local objects="$WORK/codegen" gen="$WORK/gen" julia="$WORK/julia-src/src"
  mkdir -p "$objects" "$DIST/compiler"
  "$HERE/jlgen/gen.sh" > /dev/null
  # LLVM's own headers go before jlgen/, which stands in for the few of them the runtime
  # needs without LLVM. The definitions that describe the build are those of build64.sh.
  printf '%s\n' \
    "-std=c++17 -O2 -fno-exceptions -fno-rtti -fno-strict-aliasing -msimd128 -mllvm -wasm-enable-sjlj" \
    "$EMULATED -include limits.h -include $gen/codegen_impl_names.h" \
    "-nostdinc++ -isystem $CXX/install/include/c++/v1" \
    "-DJL_LIBRARY_EXPORTS_CODEGEN -DJL_DISABLE_LIBUNWIND -DUTF8PROC_STATIC -DNDEBUG -DJL_NDEBUG" \
    '-DJL_BUILD_UNAME=\"Linux\" -DJL_BUILD_ARCH=\"x86_64\"' \
    '-DJL_SYSTEM_IMAGE_PATH=\"/dev/null\"' \
    "-DJL_STACK_SIZE=2097152" \
    "-D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS" \
    "-I$OUT/include -I$SRC/llvm/include" \
    "-I$HERE/compiler -I$HERE/src -I$HERE/jlgen -I$gen -I$julia -I$julia/support -I$julia/flisp -I$EXTRA/include" \
    "-Wno-macro-redefined -Wno-nullability-completeness -Wno-address-of-packed-member" \
    "-Wno-return-type-c-linkage -Wno-#pragma-messages" \
    "-ferror-limit=8" > "$objects/cxxflags.rsp"
  cmp -s "$objects/cxxflags.rsp" "$objects/cxxflags.rsp.prev" \
    || { rm -f "$objects"/*.o; cp "$objects/cxxflags.rsp" "$objects/cxxflags.rsp.prev"; }
  local jobs="$objects/jobs.txt"; : > "$jobs"
  for f in $CODEGEN_SOURCES; do echo "$julia/$f.cpp $objects/$f.o" >> "$jobs"; done
  for src in "$HERE"/compiler/*.cpp; do echo "$src $objects/$(basename "${src%.cpp}").o" >> "$jobs"; done
  for src in "$EXTRA"/lib/*.cpp; do echo "$src $objects/llvmextra-$(basename "${src%.cpp}").o" >> "$jobs"; done
  export -f compile_codegen; export TOOLS OBJECTS="$objects"
  # (a failed file is listed below; the others are still compiled)
  xargs -P "$JOBS" -L1 bash -c 'compile_codegen "$0" "$1"' < "$jobs" | sort > "$objects/failed.txt" || true
  echo "code generator: $(ls "$objects"/*.o 2>/dev/null | wc -l) of $(wc -l < "$jobs") objects in $objects"
  if [ -s "$objects/failed.txt" ]; then cat "$objects/failed.txt"; exit 1; fi
  # LLVM's C interface is what nothing here calls, so the linker would leave most of it
  # in the libraries: the members that define it are linked as objects of their own.
  # Not the execution engines of before ORC and the reader of optimization remarks,
  # which a module has no use for.
  local interface="$objects/interface" archive members
  rm -rf "$interface"
  for archive in $(ls "$OUT"/lib/libLLVM*.a | grep -vE 'lib/libLLVM(ExecutionEngine|Interpreter|MCJIT|Remarks)\.a$'); do
    members="$("$TOOLS/nm" -A --defined-only --extern-only "$archive" 2>/dev/null \
      | awk -F'[: ]+' '$4 ~ /^[TW]$/ && $5 ~ /^LLVM[A-Z]/ { print $2 }' | sort -u)"
    [ -z "$members" ] && continue
    mkdir -p "$interface/$(basename "$archive" .a)"
    (cd "$interface/$(basename "$archive" .a)" && "$TOOLS/ar" x "$archive" $members)
  done
  echo "C interface of LLVM: $(find "$interface" -type f | wc -l) objects"
  # One object of the code generator and of what it uses of LLVM and of libc++: this is
  # what a module with a compiler is linked with, in addition to the runtime, which is
  # left undefined in it together with the C library.
  "$TOOLS/wasm-ld" -mwasm64 -r -o "$DIST/compiler/compiler.o" "$objects"/*.o "$interface"/*/* \
    "$OUT"/lib/libLLVM*.a "$CXX/install/lib/libc++.a" "$CXX/install/lib/libc++abi.a" \
    "$LIB/libwasi-emulated-pthread.a"
  ls -l "$DIST/compiler/compiler.o"
}

steps=("$@"); [ ${#steps[@]} -eq 0 ] && steps=(source native cxx llvm codegen)
for step in "${steps[@]}"; do
  case "$step" in
    source) fetch_source ;;
    native) build_native ;;
    cxx) build_cxx ;;
    llvm) build_llvm ;;
    codegen) build_codegen ;;
    *) echo "unknown step: $step" >&2; exit 1 ;;
  esac
done
