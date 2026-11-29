// whisk_unused.cpp — what the code generator is linked against and a module never
// calls.
//
// Julia's code generator also writes images (jl_dump_native in aotcompile.cpp). An
// image is written by the Julia that builds a module, never by a module, so what only
// that needs is here as the least that links: the compressor of an image's data and
// the expansion of a CPU target's name.
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include "julia.h"
#include "julia_internal.h"

extern "C" {

#if JULIA_VERSION_MINOR >= 13
// (the runtime's zstd is the decoder only; the answer is zstd's "generic error")
size_t ZSTD_compressBound(size_t size) { return size; }
size_t ZSTD_compress(void *destination, size_t capacity, const void *source, size_t size, int level)
{
    (void)destination; (void)capacity; (void)source; (void)size; (void)level;
    return (size_t)-1;
}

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
