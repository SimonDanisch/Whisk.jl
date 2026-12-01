# The build of the runtime for one Julia release: which release, where it is built and
# from which versions of the libraries. Every build script sources this.
#
#   ./build64.sh                          the release named in JULIA_VERSION
#   JULIA_RELEASE=1.13.4 ./build64.sh     another one
#
# What is built for a release is in a directory of its own, work/<release>. Releases
# share the scripts and the platform layer (src/, jlgen/) and nothing that was
# compiled: Julia 1.12 comes with LLVM 18 and 1.13 with LLVM 20, and wasm objects of
# two LLVM versions do not link with each other.
#
#   work/<release>/toolchain.env    where clang, lld and the LLVM tools are (toolchain.jl)
#                  julia-src/       Julia's sources with the patch (fetch-julia-src.sh)
#                  gen/             what is derived from them (jlgen/gen.sh)
#                  sysroot/         the C library and the other libraries, with headers
#                  objs/            the runtime's objects
#   dist/<release>/                 the runtime: what a module is linked with
SUBSTRATE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE="${JULIA_RELEASE:-$(cat "$SUBSTRATE/JULIA_VERSION")}"
WORK="$SUBSTRATE/work/$RELEASE"
DIST="${DIST:-$SUBSTRATE/dist/$RELEASE}"
mkdir -p "$WORK"
# what Julia's minor versions differ in: their LLVM, the libraries they pin, the patch
source "$SUBSTRATE/releases/${RELEASE%.*}.env"
# LLVM.jl in a module calls its own additions to LLVM's C interface (LLVMExtra), which
# are built into the compiler from the sources of this version (build-llvm.sh).
LLVMJL_VERSION=10.8.1
WHISK_SYSROOT="$WORK/sysroot"
WHISK_SUBOBJ="$WORK/objs"
# The WebAssembly features every C and C++ file of the runtime and its libraries is
# compiled for, as the modules of Julia code are (Whisk's WasmTarget).
#
# No call becomes a tail call by itself (-fno-optimize-sibling-calls): up to LLVM 20 the
# WebAssembly backend makes a tail call of a call that passes a struct by value. The
# copy of the struct is in the caller's stack frame, which a tail call gives up before
# the callee reads it. (LLVM 21 refuses: "WebAssembly does not support tail calling with
# byval arguments".) What goes wrong then depends on what the callee does with its own
# stack frame: Julia's builtins for memory references got away with it, LLVM's instruction
# selection, built for a module, did not.
WHISK_FEATURES="-mtail-call -msign-ext -mbulk-memory -mmutable-globals -mnontrapping-fptoint -fno-optimize-sibling-calls"
if [ -f "$WORK/toolchain.env" ]; then
  source "$WORK/toolchain.env"
  TOOL_LIBPATH="$WHISK_TOOL_LIBPATH:$WHISK_LLVM_TOOLS/../lib"
elif [ -z "${WHISK_NO_TOOLCHAIN:-}" ]; then
  echo "there is no toolchain for Julia $RELEASE yet: run substrate/toolchain.jl with that Julia" >&2
  exit 1
fi
