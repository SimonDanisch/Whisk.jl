// whisk_sjlj.c — runtime support for setjmp/longjmp on wasm exception handling.
//
// With `-mllvm -wasm-enable-sjlj`, LLVM rewrites every function that calls setjmp: the
// setjmp call registers its jmp_buf, and a catch block around the function's calls
// asks, for each longjmp that unwinds through it, whether the target jmp_buf was
// registered in this invocation. longjmp itself is a wasm `throw` of the tag
// __c_longjmp. The helpers the rewritten code calls are part of the C library, and
// which ones they are depends on the LLVM version.
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#if __clang_major__ >= 19
// LLVM 19 and later (Julia 1.13): the registration is in the jmp_buf itself, which
// records the invocation of the function it was set in and the call site
// (__wasm_setjmp, __wasm_setjmp_test, __wasm_longjmp). The C library has these
// functions (musl's setjmp/wasm/rt.c), but its wasm64 port declares the call site as
// `size_t` where the compiler passes 32 bits, and a wasm call must match its callee
// exactly. So they are defined here, with the compiler's types.
//
// Reference: https://github.com/llvm/llvm-project/pull/84137

// what a jmp_buf holds; the C library's jmp_buf is large enough
struct jmp_buf_impl {
    void *func_invocation_id;
    uint32_t label;
    // how __wasm_longjmp hands its two values to the catch block of the function
    struct arg {
        void *env;
        int val;
    } arg;
};

void __wasm_setjmp(void *env, uint32_t label, void *func_invocation_id)
{
    struct jmp_buf_impl *jb = (struct jmp_buf_impl*)env;
    if (label == 0 || func_invocation_id == NULL)       // the compiler never passes these
        __builtin_trap();
    jb->func_invocation_id = func_invocation_id;
    jb->label = label;
}

uint32_t __wasm_setjmp_test(void *env, void *func_invocation_id)
{
    struct jmp_buf_impl *jb = (struct jmp_buf_impl*)env;
    if (jb->label == 0 || func_invocation_id == NULL)
        __builtin_trap();
    return jb->func_invocation_id == func_invocation_id ? jb->label : 0;
}

void __wasm_longjmp(void *env, int val)
{
    struct jmp_buf_impl *jb = (struct jmp_buf_impl*)env;
    // C: longjmp cannot make setjmp return 0
    jb->arg.env = env;
    jb->arg.val = val == 0 ? 1 : val;
    __builtin_wasm_throw(1, &jb->arg);      // 1: the tag __c_longjmp
}

#else
// LLVM 18 (Julia 1.12): the setjmp call registers its jmp_buf in a table of the
// invocation (saveSetjmp), which the catch block searches (testSetjmp). These helpers
// are the part LLVM 18 expects from the C library; __wasm_longjmp comes from the
// sysroot's libsetjmp.
//
// Reference: emscripten system/lib/compiler-rt/emscripten_setjmp.c.

// The table's layout is fixed by the caller: LLVM allocates it as `malloc(40)`, stores
// a 32-bit zero at its start and passes a capacity of 4. That is room for four entries
// of two 32-bit fields plus the terminating entry, on wasm32 and wasm64 alike.
typedef struct {
    uint32_t id;        // nonzero id of a registered jmp_buf, 0 terminates the table
    uint32_t label;     // which setjmp call site of the function it belongs to
} TableEntry;

static uint32_t setjmp_id = 0;
static uint32_t temp_ret0 = 0;

// second return value of saveSetjmp (the possibly grown table size)
void setTempRet0(uint32_t value) { temp_ret0 = value; }
uint32_t getTempRet0(void) { return temp_ret0; }

// A jmp_buf that is set again at the same place takes the place of its earlier
// registration, which it names in its first word. Emscripten's helper adds a
// registration every time, so the table of an invocation grows with every pass through
// a loop that has a `try` in it, and every pass searches all of it: a million passes
// never end.
TableEntry *saveSetjmp(uintptr_t *env, uint32_t label, TableEntry *table, uint32_t size)
{
    uintptr_t earlier = *env;            // (anything, if the jmp_buf was never set)
    if (++setjmp_id == 0)                // 0 marks the end of a table
        setjmp_id = 1;
    *env = setjmp_id;                    // the jmp_buf carries its registration id
    uint32_t i = 0;
    while (i < size && table[i].id != 0 && !(table[i].id == earlier && table[i].label == label))
        i++;
    if (i == size) {
        size *= 2;
        table = (TableEntry*)realloc(table, sizeof(TableEntry) * (size + 1));
        if (table == NULL)
            abort();
    }
    if (table[i].id == 0)
        table[i + 1].id = 0;             // keep the table terminated
    table[i].id = setjmp_id;
    table[i].label = label;
    setTempRet0(size);
    return table;
}

// `id` is the word a longjmp found in its jmp_buf, as stored by saveSetjmp.
uint32_t testSetjmp(uintptr_t id, TableEntry *table, uint32_t size)
{
    for (uint32_t i = 0; i < size; i++) {
        uint32_t curr = table[i].id;
        if (curr == 0)
            break;
        if (curr == id)
            return table[i].label;
    }
    return 0;
}
#endif
