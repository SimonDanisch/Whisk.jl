// whisk_unused.cpp — what the code generator is linked against and a module never
// calls.
//
// Julia's code generator also writes images (jl_dump_native in aotcompile.cpp). An
// image is written by the Julia that builds a module. The runtime supplies zstd,
// and the code generator still needs the CPU target keyword helper to link.
#include <cstdlib>
#include <cstring>
#include "julia.h"
#include "julia_internal.h"

extern "C" {

#if JULIA_VERSION_MINOR >= 13
JL_DLLEXPORT char *jl_expand_sysimage_keyword(const char *cpu_target) { return strdup(cpu_target); }
#endif

// The destructor of a thread-local object, to run when its thread ends. There is one
// thread, and it ends with the module.
int __cxa_thread_atexit(void (*destructor)(void*), void *object, void *dso)
{
    (void)destructor; (void)object; (void)dso;
    return 0;
}

}
