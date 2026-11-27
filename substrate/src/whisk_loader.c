// whisk_loader.c — the part of Julia's loader library (cli/loader_lib.c) that still
// applies when the runtime is linked into the program.
//
// Natively `libjulia` is a small loader that opens libjulia-internal and, before
// anything else, gives `jl_options` its defaults so that an embedder can adjust them
// ahead of `jl_init`. Here the module's own startup does both: it sets the defaults and
// then makes the adjustments that describe a wasm module.
#include "julia.h"
#include "julia_internal.h"

static const int16_t one_thread[] = { 1 };

__attribute__((constructor))
static void whisk_load_options(void)
{
    jl_init_options();
    // The equivalent of `--threads=1`: one thread in the default pool and no
    // interactive pool. There is no way to start another thread.
    jl_options.nthreads = 1;
    jl_options.nthreadpools = 1;
    jl_options.nthreads_per_pool = one_thread;
    // wasm delivers no signals; installing handlers would be meaningless
    jl_options.handle_signals = JL_OPTIONS_HANDLE_SIGNALS_OFF;
    // The equivalent of `--compile=min`: there is no compiler in the module, so code
    // that has no compiled version in the image runs in Julia's interpreter, without
    // first being inferred for a compiler that is not there.
    jl_options.compile_enabled = JL_OPTIONS_COMPILE_MIN;
}

// Where the runtime library lives on disk (loader_lib.c). Nowhere; the virtual
// location matches uv_exepath (whisk_uv.c).
JL_DLLEXPORT const char *jl_get_libdir(void) { return "/julia/lib"; }
