// whisk_coverage.cpp — the counters of `--code-coverage` and `--track-allocation`, which
// compiled code would increment (natively coverage.cpp). A module is started with
// neither option, so the code generator never asks for one; the functions are what it
// is linked against.
#include <llvm/ADT/StringRef.h>
#include "julia.h"
#include "julia_internal.h"

using namespace llvm;

static uint64_t unused_counter;

JL_DLLEXPORT void jl_coverage_alloc_line(StringRef filename, int line) JL_NOTSAFEPOINT
{
    (void)filename; (void)line;
}
JL_DLLEXPORT uint64_t *jl_coverage_data_pointer(StringRef filename, int line) JL_NOTSAFEPOINT
{
    (void)filename; (void)line;
    return &unused_counter;
}
JL_DLLEXPORT uint64_t *jl_malloc_data_pointer(StringRef filename, int line) JL_NOTSAFEPOINT
{
    (void)filename; (void)line;
    return &unused_counter;
}
