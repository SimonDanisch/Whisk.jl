// whisk_interpreter.c — linked into modules whose image keeps the source of its methods
// (an untrimmed image); not part of libwhiskrt.a.
//
// The equivalent of `--compile=min`: there is no compiler in the module, so code that
// has no compiled version in the image runs in Julia's interpreter, without first being
// inferred for a compiler that is not there.
//
// A trimmed image has no source to interpret. There the default mode applies, in which
// calling a method without compiled code is a MissingCodeError.
#include "julia.h"
#include "julia_internal.h"

// An image with the source of its methods also has all the bindings of its modules,
// through which the collector reaches every image object (see whisk_image_roots.c).
const char whisk_image_keeps_bindings = 1;

// after whisk_loader.c has set the defaults (priority 101)
__attribute__((constructor(102)))
static void whisk_use_interpreter(void)
{
    jl_options.compile_enabled = JL_OPTIONS_COMPILE_MIN;
}
