// whisk_tier.c — when a module with a compiler compiles.
//
// Natively Julia compiles a method when it is first called. In a module that costs
// more than it does natively (LLVM is itself running as WebAssembly), and much of what
// a program calls once or twice is glue: a constructor, a method that sorts keyword
// arguments, a `show`. Interpreting that is faster than compiling it. So a method is
// interpreted first, as in a module without a compiler, and compiled when it shows that
// it is worth it:
//
//   * it has a loop: interpreted, each turn costs about a microsecond per operation;
//   * or it has been called `whisk_compile_after` times.
//
// `whisk_compile_after(0)` makes the module compile every method on its first call, as
// Julia does natively. A module without a compiler never asks.
#include <string.h>
#include "julia.h"
#include "julia_internal.h"

// defined by the compiler's part of a module, if it has one (compiler/whisk_link.cpp)
extern const char whisk_has_compiler __attribute__((weak));

static uintptr_t compile_after = 30;
static htable_t calls;              // code instance -> how often it was interpreted
static int compiling;               // what the compiler itself calls is not counted
// in place of a count: this one stays interpreted (a count is an odd number above 1,
// 1 being the table's "not there")
#define NEVER_COMPILED ((void*)(uintptr_t)2)

__attribute__((export_name("whisk_compile_after")))
void whisk_compile_after(uint64_t calls_before) { compile_after = (uintptr_t)calls_before; }

static int has_loop(jl_code_info_t *src) JL_NOTSAFEPOINT
{
    jl_array_t *code = src->code;
    size_t n = jl_array_nrows(code);
    for (size_t i = 0; i < n; i++) {
        jl_value_t *statement = jl_array_ptr_ref(code, i);
        // a jump to a statement that is not after this one (labels count from 1)
        if (jl_is_gotonode(statement) && (size_t)jl_gotonode_label(statement) <= i + 1)
            return 1;
        if (jl_is_gotoifnot(statement) && (size_t)jl_gotoifnot_label(statement) <= i + 1)
            return 1;
    }
    return 0;
}

// Whether `value`, a statement of a method or part of one, mentions `llvmcall`: the
// intrinsic, however the code names it (`Base.llvmcall` is a property of a module before
// it is the function), or the calling convention of a `ccall` (a call of an LLVM
// intrinsic). The interpreter can run neither, and Julia's own test of what needs the
// compiler (jl_code_requires_compiler) sees only the intrinsic as a global. Natively
// that is enough: there, only top-level code is interpreted.
static int mentions_llvmcall(jl_value_t *value, jl_sym_t *name)
{
    if (jl_is_symbol(value))
        return (jl_sym_t*)value == name;
    if (jl_is_globalref(value))
        return jl_globalref_name(value) == name;
    if (jl_is_intrinsic(value))
        return strcmp(jl_intrinsic_name(jl_unbox_int32(value)), "llvmcall") == 0;
    if (jl_is_quotenode(value))
        return mentions_llvmcall(jl_quotenode_value(value), name);
    if (jl_is_expr(value)) {
        jl_array_t *args = ((jl_expr_t*)value)->args;
        for (size_t i = 0; i < jl_array_nrows(args); i++) {
            if (mentions_llvmcall(jl_array_ptr_ref(args, i), name))
                return 1;
        }
        return 0;
    }
    // the calling convention of a `ccall` in Julia 1.12: (convention, effects, gc_safe)
    if (jl_is_tuple(value)) {
        jl_datatype_t *type = (jl_datatype_t*)jl_typeof(value);
        for (size_t i = 0; i < jl_nfields(value); i++) {
            if (jl_field_isptr(type, i) && mentions_llvmcall(jl_get_nth_field_noalloc(value, i), name))
                return 1;
        }
    }
    return 0;
}

static int needs_compiler(jl_code_info_t *src)
{
    if (jl_code_requires_compiler(src, 0))
        return 1;
    jl_sym_t *name = jl_symbol("llvmcall");
    jl_array_t *code = src->code;
    for (size_t i = 0; i < jl_array_nrows(code); i++) {
        if (mentions_llvmcall(jl_array_ptr_ref(code, i), name))
            return 1;
    }
    return 0;
}

// A code instance that makes the runtime interpret `mi`, or NULL if `mi` is to be
// compiled right away. Called by jl_compile_method_internal when it is about to compile.
jl_code_instance_t *whisk_interpret_first(jl_method_instance_t *mi, size_t world)
{
    if (&whisk_has_compiler == NULL || compile_after == 0 || !jl_is_method(mi->def.method))
        return NULL;
    jl_code_info_t *src = jl_code_for_interpreter(mi, world);
    if (src == NULL || needs_compiler(src) || has_loop(src))
        return NULL;
    // Without anything as `inferred`: that is what tells this code instance from the
    // result of an inference, for whisk_tier_up and for inference itself, which
    // otherwise takes it for its own when the method is to be compiled after all.
    jl_code_instance_t *codeinst = jl_new_codeinst(mi, jl_nothing,
        (jl_value_t*)jl_any_type, (jl_value_t*)jl_any_type, NULL, NULL,
        0, 1, ~(size_t)0, 0, jl_nothing, NULL, NULL);
    jl_atomic_store_release(&codeinst->invoke, jl_fptr_interpret_call);
    jl_mi_cache_insert(mi, codeinst);
    return codeinst;
}

// Called by the interpreter when it is about to run the method of `interpreted`: the
// compiled code instance to call instead, once the method has been interpreted often
// enough, else NULL.
jl_code_instance_t *whisk_tier_up(jl_code_instance_t *interpreted)
{
    if (&whisk_has_compiler == NULL || compiling || jl_atomic_load_relaxed(&interpreted->inferred) != NULL)
        return NULL;
    if (calls.table == NULL)
        htable_new(&calls, 1024);
    void **count = ptrhash_bp(&calls, interpreted);
    if (*count == NEVER_COMPILED)
        return NULL;
    uintptr_t seen = *count == HT_NOTFOUND ? 0 : (uintptr_t)*count >> 1;
    if (seen + 1 < compile_after) {
        *count = (void*)(((seen + 1) << 1) | 1);
        return NULL;
    }
    jl_method_instance_t *mi = jl_get_ci_mi(interpreted);
    jl_task_t *ct = jl_current_task;
    compiling = 1;
    jl_code_instance_t *codeinst = jl_type_infer(mi, ct->world_age, SOURCE_MODE_ABI, jl_options.trim);
    if (codeinst != NULL && !jl_is_compiled_codeinst(codeinst)) {
        JL_GC_PUSH1(&codeinst);
        jl_compile_codeinst(codeinst);
        JL_GC_POP();
    }
    compiling = 0;
    if (codeinst == NULL || codeinst == interpreted || !jl_is_compiled_codeinst(codeinst) ||
        jl_atomic_load_relaxed(&codeinst->invoke) == jl_fptr_interpret_call) {
        // it cannot be compiled: stop asking
        *ptrhash_bp(&calls, interpreted) = NEVER_COMPILED;
        return NULL;
    }
    return codeinst;
}
