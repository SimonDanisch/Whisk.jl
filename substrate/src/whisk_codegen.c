// whisk_codegen.c — what Julia's code generator (C++, only part of a module that
// compiles at run time) leaves to C.
#include <string.h>
#include "julia.h"
#include "julia_internal.h"

// JL_TRY as a function: `body(data)` and, if that throws, `caught(data)` while what it
// threw is the current exception. The compiler's lowering of setjmp for wasm fails on
// the C++ functions of codegen.cpp that catch, so their setjmp is here.
void whisk_try(void (*body)(void*), void (*caught)(void*), void *data)
{
    JL_TRY {
        body(data);
    }
    JL_CATCH {
        caught(data);
    }
}

// --- shards of an image ----------------------------------------------------------------
// Compile shard `index` of an image that another instance of the module split
// (WHISK_IMAGE_SHARD_DIR; aotcompile.cpp in the patch of Julia): from <dir>/<name>.bc and
// <dir>/<name>.<index>.partition to <dir>/<name>#<index>.o. Called by Julia code that
// runs such an instance, `ccall(:whisk_compile_shard, ...)`.
void whisk_compile_shard_impl(const char *dir, const char *name, int index) __attribute__((weak));
JL_DLLEXPORT void whisk_compile_shard(const char *dir, const char *name, int32_t index)
{
    if (whisk_compile_shard_impl == NULL)
        jl_error("whisk_compile_shard: this module has no compiler");
    whisk_compile_shard_impl(dir, name, index);
}

// --- the compiler's stack ------------------------------------------------------------------
// LLVM's passes recurse deeply and keep much of what they work with in their stack
// frames. A Julia task has JL_STACK_SIZE of linear memory for its stack (2 MB, where a
// native task has 8), and nothing notices when that is not enough: the stack then runs
// into whatever lies below it. So the code generator runs LLVM on a stack of its own,
// which is allocated when it is first needed and kept: as large as the stack of a
// native Julia task.
//
// Built with WHISK_MEASURE_STACK, the runtime reports how much of that stack was used
// whenever a compilation used more than any before (the functions of the test cells
// stay below 100 KB).
#define COMPILER_STACK_SIZE ((size_t)8 << 20)
static char *compiler_stack;
void *whisk_get_stack_pointer(void);                 // whisk_stack.s
void whisk_set_stack_pointer(void *stack_pointer);

#ifdef WHISK_MEASURE_STACK
#define UNUSED_STACK 0xa5
static void report_stack_use(void)
{
    static size_t most;
    size_t unused = 0;
    while (unused < COMPILER_STACK_SIZE && (unsigned char)compiler_stack[unused] == UNUSED_STACK)
        unused++;
    if (COMPILER_STACK_SIZE - unused > most) {
        most = COMPILER_STACK_SIZE - unused;
        jl_safe_printf("the compiler used %zu KB of its stack\n", most >> 10);
    }
}
#endif

// Call `body(data)` on the compiler's stack, unless the caller is on it already.
void whisk_on_compiler_stack(void (*body)(void*), void *data)
{
    char *here = (char*)whisk_get_stack_pointer();
    if (compiler_stack != NULL && here > compiler_stack && here <= compiler_stack + COMPILER_STACK_SIZE) {
        body(data);
        return;
    }
    if (compiler_stack == NULL) {
        compiler_stack = (char*)malloc_s(COMPILER_STACK_SIZE);
#ifdef WHISK_MEASURE_STACK
        memset(compiler_stack, UNUSED_STACK, COMPILER_STACK_SIZE);
#endif
    }
    whisk_set_stack_pointer(compiler_stack + COMPILER_STACK_SIZE);
    body(data);
    whisk_set_stack_pointer(here);
#ifdef WHISK_MEASURE_STACK
    report_stack_use();
#endif
}
