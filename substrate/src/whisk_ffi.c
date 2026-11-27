// whisk_ffi.c — `ccall` and `@cfunction` in interpreted code.
//
// Natively every `ccall` is compiled, even under `--compile=min`: the compiler emits a
// call with the C types the `ccall` states. A wasm module has no compiler, so code that
// was not compiled into the image runs in Julia's interpreter, and the interpreter hands
// its foreign calls to jl_wasm_foreigncall (one `__wasm__` hunk in interpreter.c).
// The second half of this file is the other direction: jl_wasm_cfunction makes a C
// function out of a Julia function.
//
// Making the call takes four steps, the ones Whisk's build does statically for the
// `ccall`s of compiled code (src/ccall.jl):
//
//   1. Find the function: an address, or a name looked up in the module's symbol table
//      (whisk_dl.c).
//   2. Decide how each value crosses to C, following the C ABI for WebAssembly
//      (https://github.com/WebAssembly/tool-conventions/blob/main/BasicCABI.md), which
//      is what clang compiled the callee with.
//   3. Make the call agree with the function's actual type, which the symbol table
//      records. A `ccall` states the C types by hand, and native calling conventions
//      hide the usual mistakes: an `int` declared as `Int`, an unused result, a
//      variadic function called as if it were not. A wasm call with the wrong type
//      traps, so the differences that are harmless natively are converted here, and
//      the others are errors.
//   4. Call it. A wasm call states the callee's type statically, so one piece of code
//      cannot call functions of arbitrary type. The host builds a small "trampoline"
//      function per signature (js/whisk.mjs) that reads the arguments from memory,
//      makes the typed call, and stores the result. Trampolines live in the function
//      table like any C function, so nothing of the host is on the stack during the call.
#include <stdlib.h>
#include <string.h>
#include "julia.h"
#include "julia_internal.h"
#include "julia_gcext.h"
#include "whisk_host.h"
#include "whisk_symbols.h"

// How a value of a Julia type is passed to or returned from C.
typedef enum {
    CLASS_NONE,         // not at all: Nothing, empty structs
    CLASS_I32 = 'i',    // one wasm value of this type
    CLASS_I64 = 'j',
    CLASS_F32 = 'f',
    CLASS_F64 = 'd',
    CLASS_MEMORY,       // a struct: by the address of a copy (returned through a pointer)
    CLASS_REFERENCE     // as the address of the Julia object: Any, arrays, ...
} value_class_t;

static _Noreturn void cannot_pass(jl_value_t *type)
{
    jl_errorf("ccall: values of type %s cannot be passed to or from C in interpreted code",
              jl_typename_str(type));
}

static value_class_t classify(jl_value_t *type);

// A struct that consists of exactly one scalar, possibly nested in further structs,
// is passed as that scalar. Returns its class, or CLASS_MEMORY for any other struct.
static value_class_t single_scalar(jl_datatype_t *type)
{
    value_class_t found = CLASS_NONE;
    size_t scalar_size = 0;
    for (size_t i = 0; i < jl_datatype_nfields(type); i++) {
        if (jl_field_size(type, i) == 0)
            continue;
        if (found != CLASS_NONE)
            return CLASS_MEMORY;
        if (jl_field_isptr(type, i)) {
            found = CLASS_I64;           // a reference to another Julia object
        }
        else {
            found = classify(jl_field_type_concrete(type, i));
            if (found == CLASS_MEMORY || found == CLASS_REFERENCE)
                return CLASS_MEMORY;
        }
        scalar_size = jl_field_size(type, i);
    }
    // padding after the scalar makes it a struct for C
    return scalar_size == jl_datatype_size(type) ? found : CLASS_MEMORY;
}

static value_class_t classify(jl_value_t *type)
{
    if (type == jl_bottom_type)
        return CLASS_NONE;
    if (jl_is_primitivetype(type)) {
        if (type == (jl_value_t*)jl_float32_type)
            return CLASS_F32;
        if (type == (jl_value_t*)jl_float64_type)
            return CLASS_F64;
        if (type == (jl_value_t*)jl_float16_type)
            cannot_pass(type);
        size_t size = jl_datatype_size(type);
        if (size <= 4)
            return CLASS_I32;
        if (size == 8)
            return CLASS_I64;
        cannot_pass(type);
    }
    // structs with a C layout are passed by value (cgutils.cpp, _julia_struct_to_llvm)
    if (jl_is_structtype(type) && !jl_is_array_type(type) && !jl_is_genericmemory_type(type)) {
        jl_datatype_t *dt = (jl_datatype_t*)type;
        if (jl_struct_try_layout(dt) && !jl_is_layout_opaque(dt->layout))
            return jl_datatype_size(dt) == 0 ? CLASS_NONE : single_scalar(dt);
    }
    return CLASS_REFERENCE;
}

// --- trampolines ------------------------------------------------------------------------
// A trampoline calls `target` with the arguments in `arguments` (one 8-byte slot each,
// in the low bytes) and stores what it returns to `result`.
typedef void (*trampoline_t)(void *target, uint64_t *arguments, uint64_t *result);

// The host's trampoline for a signature: the class of the result ('v' for none)
// followed by the classes of the parameters, as in "jjji".
WHISK_IMPORT("trampoline") trampoline_t whisk_host_trampoline(const char *signature, size_t length);

typedef struct trampoline_entry {
    struct trampoline_entry *next;
    trampoline_t trampoline;
    size_t length;
    char signature[];
} trampoline_entry_t;

#define TRAMPOLINE_BUCKETS 256
static trampoline_entry_t *trampolines[TRAMPOLINE_BUCKETS];

static trampoline_t trampoline_for(const char *signature, size_t length)
{
    uint32_t hash = 2166136261u;         // FNV-1a
    for (size_t i = 0; i < length; i++)
        hash = (hash ^ (unsigned char)signature[i]) * 16777619u;
    trampoline_entry_t **bucket = &trampolines[hash % TRAMPOLINE_BUCKETS];
    for (trampoline_entry_t *entry = *bucket; entry != NULL; entry = entry->next) {
        if (entry->length == length && memcmp(entry->signature, signature, length) == 0)
            return entry->trampoline;
    }
    trampoline_entry_t *entry = (trampoline_entry_t*)malloc_s(sizeof(trampoline_entry_t) + length);
    entry->trampoline = whisk_host_trampoline(signature, length);
    entry->length = length;
    memcpy(entry->signature, signature, length);
    entry->next = *bucket;
    *bucket = entry;
    return entry->trampoline;
}

// --- the call ---------------------------------------------------------------------------
// The function a `ccall` names: an address, a name, or a (name, library) tuple. All
// libraries are linked into the module, so the library is not consulted. `symbol` is
// the function's entry in the symbol table, or NULL if it has none.
static void *resolve_target(jl_value_t *target, const whisk_symbol_t **symbol)
{
    if (jl_is_cpointer_type(jl_typeof(target))) {
        void *address = *(void**)target;
        if (address == NULL)
            jl_error("ccall: null function pointer");
        *symbol = whisk_symbol_at(address);
        return address;
    }
    jl_value_t *name = target;
    JL_GC_PUSH1(&name);
    if (jl_is_tuple(target) && jl_nfields(target) >= 1)
        name = jl_get_nth_field(target, 0);
    const char *text = jl_is_symbol(name) ? jl_symbol_name((jl_sym_t*)name) :
                       jl_is_string(name) ? jl_string_data(name) : NULL;
    if (text == NULL)
        jl_type_error("ccall", (jl_value_t*)jl_symbol_type, name);
    void *address;
    *symbol = whisk_find_symbol(text);
    if (*symbol != NULL)
        address = (*symbol)->address;
    else
        jl_dlsym(jl_dlopen(NULL, 0), text, &address, 1);    // reports the missing function
    JL_GC_POP();
    return address;
}

// One argument as the `ccall` declares it.
typedef struct {
    uint64_t value;     // in the low bytes
    char klass;         // CLASS_I32, CLASS_I64, CLASS_F32 or CLASS_F64
    char is_signed;     // an integer that C would widen by sign
} argument_t;

static _Noreturn void mismatch(const whisk_symbol_t *symbol, const char *declared, const char *problem)
{
    jl_errorf("ccall: the call of `%s` does not match the C function: %s. The call is declared as "
              "\"%s\" and the function is \"%s\" (result, then parameters; i/j: 32/64-bit integer "
              "or pointer, f/d: Float32/Float64, v: nothing, '.': variable arguments).",
              symbol->name, problem, declared, symbol->signature);
}

// The argument as a parameter of the class `wanted`: integers change width as C would
// convert them; nothing else converts.
static uint64_t converted(argument_t argument, char wanted, const whisk_symbol_t *symbol, const char *declared)
{
    if (argument.klass == wanted)
        return argument.value;
    if (argument.klass == CLASS_I32 && wanted == CLASS_I64)
        return argument.is_signed ? (uint64_t)(int64_t)(int32_t)argument.value : (uint32_t)argument.value;
    if (argument.klass == CLASS_I64 && wanted == CLASS_I32)
        return (uint32_t)argument.value;
    mismatch(symbol, declared, "an argument is an integer where the function takes a floating-point number, or the reverse");
}

jl_value_t *jl_wasm_foreigncall(jl_value_t **operands, size_t noperands, jl_method_instance_t *mi,
                                jl_svec_t *sparam_vals)
{
    // operands: function, return type, argument types, number of required arguments,
    // calling convention, the arguments, and values to keep alive during the call
    jl_value_t *rt = operands[1];
    jl_value_t *at = operands[2];
    JL_TYPECHK(ccall, type, rt);
    JL_TYPECHK(ccall, simplevector, at);
    size_t nargs = jl_svec_len(at);
    size_t nrequired = (size_t)jl_unbox_long(operands[3]);
    jl_value_t *convention = jl_quotenode_value(operands[4]);
    if (jl_is_tuple(convention))         // (convention, effects, gc_safe)
        convention = jl_get_nth_field_noalloc(convention, 0);
    if (convention != (jl_value_t*)jl_symbol("ccall") && convention != (jl_value_t*)jl_symbol("cdecl"))
        jl_errorf("ccall: the calling convention %s is not available in interpreted code",
                  jl_symbol_name((jl_sym_t*)convention));
    if (noperands < 5 + nargs)
        jl_error("ccall: wrong number of arguments to C function");
    jl_value_t **values = &operands[5];

    // types written in terms of the method's static parameters
    jl_unionall_t *env = mi != NULL && jl_is_method(mi->def.method) && jl_is_unionall(mi->def.method->sig) ?
        (jl_unionall_t*)mi->def.method->sig : NULL;
    jl_value_t *type = NULL;
    jl_value_t *result = NULL;
    JL_GC_PUSH3(&rt, &type, &result);
    if (env != NULL && jl_has_free_typevars(rt))
        rt = jl_instantiate_type_in_env(rt, env, jl_svec_data(sparam_vals));

    const whisk_symbol_t *symbol;
    void *target = resolve_target(operands[0], &symbol);

    // --- the call as declared ---
    // `declared` is its signature: the result, the fixed parameters, and '.' if the
    // ccall is variadic (the remaining arguments are then passed in memory).
    argument_t *arguments = (argument_t*)alloca((nargs + 1) * sizeof(argument_t));
    char *declared = (char*)alloca(nargs + 4);
    size_t narguments = 0, ndeclared = 1;

    // the result: Ref{T} is the address of a Julia object, like Any
    value_class_t result_class = jl_is_abstract_ref_type(rt) ? CLASS_REFERENCE : classify(rt);
    void *returned_struct = NULL;
    if (result_class == CLASS_MEMORY) {
        // the caller provides the memory, as a first argument
        returned_struct = alloca(jl_datatype_size(rt));
        arguments[narguments++] = (argument_t){ (uint64_t)(uintptr_t)returned_struct, CLASS_I64, 0 };
        declared[ndeclared++] = CLASS_I64;
        declared[0] = 'v';
    }
    else {
        declared[0] = result_class == CLASS_NONE ? 'v' :
                      result_class == CLASS_REFERENCE ? CLASS_I64 : (char)result_class;
    }

    for (size_t i = 0; i < nargs; i++) {
        jl_value_t *value = values[i];
        type = jl_svecref(at, i);
        if (jl_is_vararg(type))
            type = jl_unwrap_vararg(type);
        if (env != NULL && jl_has_free_typevars(type))
            type = jl_instantiate_type_in_env(type, env, jl_svec_data(sparam_vals));
        argument_t argument = { 0, CLASS_I64, 0 };
        if (jl_is_abstract_ref_type(type)) {
            // `unsafe_convert` has turned the argument into the address to pass
            if (!jl_is_cpointer_type(jl_typeof(value)))
                jl_error("ccall: argument to Ref{T} is not a pointer");
            argument.value = (uint64_t)(uintptr_t)*(void**)value;
        }
        else {
            if (!jl_isa(value, type))
                jl_type_error("ccall argument", type, value);
            value_class_t klass = classify(type);
            size_t size = jl_datatype_size(jl_typeof(value));
            if (klass == CLASS_NONE) {
                continue;
            }
            else if (klass == CLASS_REFERENCE) {
                argument.value = (uint64_t)(uintptr_t)value;
            }
            else if (klass == CLASS_MEMORY) {
                // by value: the callee owns what it is given
                void *copy = alloca(size);
                memcpy(copy, value, size);
                argument.value = (uint64_t)(uintptr_t)copy;
            }
            else {
                argument.klass = (char)klass;
                argument.is_signed = klass == CLASS_I32 && jl_subtype(type, (jl_value_t*)jl_signed_type);
                if (klass == CLASS_I32 && size == 1)
                    argument.value = argument.is_signed ? (uint64_t)(uint32_t)(int32_t)*(int8_t*)value : *(uint8_t*)value;
                else if (klass == CLASS_I32 && size == 2)
                    argument.value = argument.is_signed ? (uint64_t)(uint32_t)(int32_t)jl_load_unaligned_i16(value) :
                                                          jl_load_unaligned_i16(value);
                else
                    memcpy(&argument.value, value, size);
            }
        }
        arguments[narguments++] = argument;
        if (nrequired == 0 || i < nrequired)
            declared[ndeclared++] = argument.klass;
    }
    if (nrequired > 0)
        declared[ndeclared++] = '.';
    declared[ndeclared] = '\0';

    // --- the call as the function takes it ---
    const char *actual = symbol != NULL && symbol->signature != NULL ? symbol->signature : declared;
    size_t nactual = strlen(actual);
    int variadic = actual[nactual - 1] == '.';
    size_t nparameters = nactual - 1 - (size_t)variadic;
    if (returned_struct != NULL && (actual[0] != 'v' || nparameters == 0 || actual[1] != CLASS_I64))
        mismatch(symbol, declared, "it returns a struct, which the function would have to store through a pointer it takes as first argument");
    uint64_t *slots = (uint64_t*)alloca((nparameters + 1) * sizeof(uint64_t));
    for (size_t k = 0; k < nparameters; k++) {
        // surplus arguments are dropped; a missing one is passed as zero, as a
        // register would hold whatever was left in it
        slots[k] = k < narguments ? converted(arguments[k], actual[1 + k], symbol, declared) : 0;
    }
    char *call_signature = (char*)alloca(nactual);
    memcpy(call_signature, actual, nactual);
    if (variadic) {
        // A variadic function takes its variable arguments in memory, through one
        // pointer parameter after the fixed ones. C's default argument promotions
        // apply: float becomes double, and each value is aligned to its size.
        size_t nvariable = narguments > nparameters ? narguments - nparameters : 0;
        char *variable = (char*)alloca((nvariable + 1) * 8);
        size_t used = 0;
        for (size_t k = nparameters; k < narguments; k++) {
            argument_t argument = arguments[k];
            if (argument.klass == CLASS_F32) {
                float single;
                memcpy(&single, &argument.value, sizeof(single));
                double promoted = single;
                memcpy(&argument.value, &promoted, sizeof(promoted));
                argument.klass = CLASS_F64;
            }
            size_t size = argument.klass == CLASS_I32 ? 4 : 8;
            used = (used + size - 1) & ~(size - 1);
            memcpy(variable + used, &argument.value, size);
            used += size;
        }
        slots[nparameters] = (uint64_t)(uintptr_t)variable;
        call_signature[nactual - 1] = CLASS_I64;
    }

    uint64_t returned = 0;
    trampoline_for(call_signature, nactual)(target, slots, &returned);

    // A result the call does not use is ignored. A result the function does not have
    // is whatever a register holds natively; here it is zero.
    if (declared[0] != 'v' && declared[0] != actual[0]) {
        if (actual[0] == 'v')
            returned = 0;
        else if (declared[0] == CLASS_I64 && actual[0] == CLASS_I32)
            returned = (uint64_t)(int64_t)(int32_t)returned;
        else if (declared[0] == CLASS_I32 && actual[0] == CLASS_I64)
            returned = (uint32_t)returned;
        else
            mismatch(symbol, declared, "the result is an integer where the function returns a floating-point number, or the reverse");
    }

    switch (result_class) {
    case CLASS_NONE:
        // Nothing, or an empty struct; a function declared Union{} does not return
        result = rt == jl_bottom_type ? jl_nothing : ((jl_datatype_t*)rt)->instance;
        break;
    case CLASS_REFERENCE:
        result = (jl_value_t*)(uintptr_t)returned;
        if (result == NULL)
            jl_throw(jl_undefref_exception);
        break;
    case CLASS_MEMORY:
        result = jl_new_bits(rt, returned_struct);
        break;
    default:
        result = jl_new_bits(rt, &returned);
    }
    JL_GC_POP();
    return result;
}

// --- C functions made of Julia functions ------------------------------------------------
// `@cfunction` in interpreted code. The compiler would emit a C function that boxes
// its arguments, calls the Julia function and unboxes the result. Here the host builds
// the C function, as a small wasm module per `@cfunction` (js/whisk.mjs): it has the
// wasm type C calls it with, stores its arguments in 8-byte slots on the C stack, puts
// the address of the callback's record into the slot before them, and calls
// callback_invoke with the address of the first argument. What the Julia function
// returned comes back in that first slot.
//
// A function made here lives as long as the module. `@cfunction(f, ...)` evaluated
// again gives the same function; `@cfunction($closure, ...)` makes one per closure.
typedef struct callback {
    struct callback *next;
    jl_value_t *callable;       // these three are kept alive by mark_callbacks
    jl_value_t *rt;
    jl_svec_t *at;
    void *function;             // what `@cfunction` evaluates to
} callback_t;

static callback_t *callbacks;

// The host's function for a callback: of the wasm type `signature` (as for
// trampolines), calling `invoke` with its arguments in slots, the first of which
// follows a slot holding `callback`. The other two functions give it room on the C stack.
void *whisk_get_stack_pointer(void);                 // whisk_stack.s
void whisk_set_stack_pointer(void *stack_pointer);
WHISK_IMPORT("callback") void *whisk_host_callback(const char *signature, size_t length, callback_t *callback,
                                                   void (*invoke)(uint64_t *slots),
                                                   void *(*get_stack_pointer)(void),
                                                   void (*set_stack_pointer)(void *stack_pointer));

// How a value of the C type `type` of a `@cfunction` crosses: Ref{T} is the address of a T.
static value_class_t callback_class(jl_value_t *type)
{
    return jl_is_abstract_ref_type(type) ? CLASS_REFERENCE : classify(type);
}

// An integer of a 32-bit class as C returns it: widened to 32 bits by its sign.
static uint64_t widened(jl_value_t *value, jl_value_t *type)
{
    size_t size = jl_datatype_size(type);
    int is_signed = jl_subtype(type, (jl_value_t*)jl_signed_type);
    uint64_t bits = 0;
    if (size == 1)
        bits = is_signed ? (uint64_t)(uint32_t)(int32_t)*(int8_t*)value : *(uint8_t*)value;
    else if (size == 2)
        bits = is_signed ? (uint64_t)(uint32_t)(int32_t)jl_load_unaligned_i16(value) : jl_load_unaligned_i16(value);
    else
        memcpy(&bits, value, size);
    return bits;
}

static void callback_invoke(uint64_t *slots)
{
    callback_t *callback = (callback_t*)(uintptr_t)slots[-1];
    jl_value_t *rt = callback->rt;
    size_t nargs = jl_svec_len(callback->at);
    value_class_t result_class = callback_class(rt);
    // a struct is returned through a pointer the caller passes first
    size_t slot = result_class == CLASS_MEMORY ? 1 : 0;
    jl_value_t **values;
    JL_GC_PUSHARGS(values, nargs + 2);   // the callable, its arguments, its result
    values[0] = callback->callable;
    for (size_t i = 0; i < nargs; i++) {
        jl_value_t *type = jl_svecref(callback->at, i);
        if (jl_is_abstract_ref_type(type)) {
            // the address of a T: of a Julia object, or of the bits of an immutable one
            jl_value_t *element = jl_tparam0(type);
            void *address = (void*)(uintptr_t)slots[slot++];
            if (element == (jl_value_t*)jl_any_type)
                values[1 + i] = *(jl_value_t**)address;
            else if (jl_is_datatype(element) && jl_is_immutable(element) && ((jl_datatype_t*)element)->isconcretetype)
                values[1 + i] = jl_new_bits(element, address);
            else
                values[1 + i] = (jl_value_t*)address;
            continue;
        }
        switch (classify(type)) {
        case CLASS_NONE:
            values[1 + i] = ((jl_datatype_t*)type)->instance;
            break;
        case CLASS_REFERENCE:
            values[1 + i] = (jl_value_t*)(uintptr_t)slots[slot++];
            break;
        case CLASS_MEMORY:
            values[1 + i] = jl_new_bits(type, (void*)(uintptr_t)slots[slot++]);
            break;
        default:
            values[1 + i] = jl_new_bits(type, &slots[slot++]);
        }
    }

    // C calls into the newest world, whatever the world of the code that called C
    jl_task_t *ct = jl_current_task;
    size_t last_age = ct->world_age;
    ct->world_age = jl_atomic_load_acquire(&jl_world_counter);
    jl_value_t *result = jl_apply(values, nargs + 1);
    ct->world_age = last_age;
    values[nargs + 1] = result;

    if (jl_is_abstract_ref_type(rt)) {
        jl_typeassert(result, jl_tparam0(rt));
        slots[0] = (uint64_t)(uintptr_t)result;
    }
    else if (result_class != CLASS_NONE) {
        jl_typeassert(result, rt);
        if (result_class == CLASS_REFERENCE)
            slots[0] = (uint64_t)(uintptr_t)result;
        else if (result_class == CLASS_MEMORY)
            memcpy((void*)(uintptr_t)slots[0], result, jl_datatype_size(rt));
        else if (result_class == CLASS_I32)
            slots[0] = widened(result, rt);
        else
            memcpy(&slots[0], result, jl_datatype_size(rt));
    }
    JL_GC_POP();
}

// The records are not Julia objects, so the collector is told what they refer to.
static void mark_callbacks(int full)
{
    (void)full;
    jl_ptls_t ptls = jl_current_task->ptls;
    for (callback_t *callback = callbacks; callback != NULL; callback = callback->next) {
        jl_gc_mark_queue_obj(ptls, callback->callable);
        jl_gc_mark_queue_obj(ptls, callback->rt);
        jl_gc_mark_queue_obj(ptls, (jl_value_t*)callback->at);
    }
}

static int same_types(jl_svec_t *a, jl_svec_t *b)
{
    if (jl_svec_len(a) != jl_svec_len(b))
        return 0;
    for (size_t i = 0; i < jl_svec_len(a); i++) {
        if (!jl_egal(jl_svecref(a, i), jl_svecref(b, i)))
            return 0;
    }
    return 1;
}

static callback_t *callback_for(jl_value_t *callable, jl_value_t *rt, jl_svec_t *at)
{
    for (callback_t *callback = callbacks; callback != NULL; callback = callback->next) {
        if (callback->callable == callable && jl_egal(callback->rt, rt) && same_types(callback->at, at))
            return callback;
    }
    // the wasm type C calls the function with
    size_t nargs = jl_svec_len(at);
    char *signature = (char*)alloca(nargs + 2);
    size_t length = 1;
    value_class_t result_class = callback_class(rt);
    signature[0] = result_class == CLASS_NONE || result_class == CLASS_MEMORY ? 'v' :
                   result_class == CLASS_REFERENCE ? CLASS_I64 : (char)result_class;
    if (result_class == CLASS_MEMORY)
        signature[length++] = CLASS_I64;
    for (size_t i = 0; i < nargs; i++) {
        value_class_t klass = callback_class(jl_svecref(at, i));
        if (klass != CLASS_NONE)
            signature[length++] = klass == CLASS_REFERENCE || klass == CLASS_MEMORY ? CLASS_I64 : (char)klass;
    }
    callback_t *callback = (callback_t*)malloc_s(sizeof(callback_t));
    callback->callable = callable;
    callback->rt = rt;
    callback->at = at;
    callback->function = whisk_host_callback(signature, length, callback, callback_invoke,
                                             whisk_get_stack_pointer, whisk_set_stack_pointer);
    if (callbacks == NULL)
        jl_gc_set_cb_root_scanner(mark_callbacks, 1);
    callback->next = callbacks;
    callbacks = callback;
    return callback;
}

jl_value_t *jl_wasm_cfunction(jl_value_t *type, jl_value_t *callable, jl_value_t *rt, jl_value_t *at,
                              jl_method_instance_t *mi, jl_svec_t *sparam_vals)
{
    JL_TYPECHK(cfunction, simplevector, at);
    // types written in terms of the method's static parameters
    jl_unionall_t *env = mi != NULL && jl_is_method(mi->def.method) && jl_is_unionall(mi->def.method->sig) ?
        (jl_unionall_t*)mi->def.method->sig : NULL;
    jl_svec_t *types = NULL;
    jl_value_t *element = NULL, *result = NULL;
    jl_value_t *fields[4] = { NULL, NULL, NULL, NULL };
    JL_GC_PUSH8(&rt, &types, &element, &result, &fields[0], &fields[1], &fields[2], &fields[3]);
    if (env != NULL && jl_has_free_typevars(rt))
        rt = jl_instantiate_type_in_env(rt, env, jl_svec_data(sparam_vals));
    JL_TYPECHK(cfunction, type, rt);
    size_t nargs = jl_svec_len(at);
    types = jl_alloc_svec(nargs);
    for (size_t i = 0; i < nargs; i++) {
        element = jl_svecref(at, i);
        if (env != NULL && jl_has_free_typevars(element))
            element = jl_instantiate_type_in_env(element, env, jl_svec_data(sparam_vals));
        JL_TYPECHK(cfunction, type, element);
        jl_svecset(types, i, element);
    }
    void *function = callback_for(callable, rt, types)->function;
    if (type == (jl_value_t*)jl_voidpointer_type) {
        result = jl_box_voidpointer(function);
    }
    else {
        // Base.CFunction, for a closure: (ptr, f, _1, _2); the last two belong to the
        // trampolines the native runtime makes
        fields[0] = jl_box_voidpointer(function);
        fields[1] = callable;
        fields[2] = jl_box_voidpointer(NULL);
        fields[3] = fields[2];
        result = jl_new_structv((jl_datatype_t*)type, fields, 4);
    }
    JL_GC_POP();
    return result;
}
