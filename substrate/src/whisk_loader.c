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

// priority 101: before whisk_interpreter.c adjusts the options (102), and before
// ordinary constructors
__attribute__((constructor(101)))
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
    // The equivalent of `--compiled-modules=existing`: a package whose image is linked
    // into the module is loaded from it, through its cache file in the module's file
    // system; any other package is loaded from its source. Julia would otherwise start
    // a second `julia` process to precompile it, and there are no processes.
    jl_options.use_compiled_modules = JL_OPTIONS_USE_COMPILED_MODULES_EXISTING;
}

// Where the runtime library lives on disk (loader_lib.c). Nowhere; the virtual
// location matches uv_exepath (whisk_uv.c).
JL_DLLEXPORT const char *jl_get_libdir(void) { return "/julia/lib"; }
