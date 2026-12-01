// What LLVM.jl looks up in the library of Julia's LLVM beyond LLVM's C interface.
//
// It reads the version of that library from a function of LLVM's LTO library, the one
// place where a shared library of LLVM says it without a header (LLVM.jl's version.jl).
// A module does not link the LTO library, so the function is defined here: with the
// text LLVM's own gives, the name of the package and its version.
#include "llvm/Config/llvm-config.h"

namespace llvm {
struct LTOCodeGenerator {
    static const char *getVersionString();
};
} // namespace llvm

const char *llvm::LTOCodeGenerator::getVersionString() { return "LLVM version " LLVM_VERSION_STRING; }
