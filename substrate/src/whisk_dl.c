// whisk_dl.c — dynamic libraries and C-callable entries (natively dlload.c and
// runtime_ccall.cpp).
//
// A wasm module cannot load code at run time: everything callable is linked in. The
// `ccall`s of compiled code are bound to their symbols when the module is built
// (Whisk's retarget step), so nothing reaches these functions on the normal path.
// They exist for code that asks for a library or a symbol *by name at run time*.
//
// Whether a name can be found depends on how the module was linked. A wasm module
// carries no symbol table. A module built to run code that was not compiled into it
// (an untrimmed image) is linked with one: the table `whisk_symbols`, which Whisk
// generates from the index of the runtime's archives (src/symboltable.jl). Any other
// module answers that there is no such symbol.
#include <stdlib.h>
#include <string.h>
#include "julia.h"
#include "julia_internal.h"
#include "processor.h"
#include "whisk_symbols.h"

// The module itself is the one "library": this handle stands for it (the main
// program, libjulia and libjulia-internal are all the same wasm module).
static char self_library;
static jl_mutex_t cfun_lock;
#define SELF ((void*)&self_library)

void jl_init_runtime_ccall(void) { JL_MUTEX_INIT(&cfun_lock, "cfun_lock"); }

#if JULIA_VERSION_MINOR >= 13
void *jl_find_dynamic_library_by_addr(void *symbol, int throw_err, int close) JL_NOTSAFEPOINT
{
    (void)symbol; (void)throw_err; (void)close;
    return SELF;
}
#else
void *jl_find_dynamic_library_by_addr(void *symbol, int throw_err)
{
    (void)symbol; (void)throw_err;
    return SELF;
}
#endif

// --- package images -----------------------------------------------------------------
// Julia loads a package image by opening its shared library and asking it for its
// symbols (staticdata.c, jl_restore_package_image_from_file and get_image_buf): four
// of them up to Julia 1.12; from 1.13 on also the image's checksum and the function
// that unpacks its data. The package images of a module are linked into it, each with
// a prefix on its symbols, and Whisk generates this table of them (src/packages.jl).
// "Opening" the library of a linked image gives its entry as the handle.
typedef struct {
    const char *library;       // the end of the library's path: "<Package>/<name>.so"
    void *get_jl_RTLD_DEFAULT_handle_addr;
    void *jl_system_image_size;
    void *jl_system_image_data;
    void *jl_image_pointers;
#if JULIA_VERSION_MINOR >= 13
    void *jl_system_image_checksum;
    void *jl_image_unpack;
#endif
} whisk_image_t;
extern const whisk_image_t whisk_images[] __attribute__((weak));
extern const size_t whisk_image_count __attribute__((weak));

static const whisk_image_t *find_image(const char *filename) JL_NOTSAFEPOINT
{
    if (&whisk_image_count == NULL)
        return NULL;
    size_t length = strlen(filename);
    for (size_t i = 0; i < whisk_image_count; i++) {
        size_t suffix = strlen(whisk_images[i].library);
        if (suffix <= length && strcmp(filename + length - suffix, whisk_images[i].library) == 0 &&
            (suffix == length || filename[length - suffix - 1] == '/'))
            return &whisk_images[i];
    }
    return NULL;
}

// Package images the module wrote itself, with Julia's code generator (`--output-o`):
// a module built with the compiler loads them when they are opened (whisk_link.cpp),
// and keeps them.
int whisk_load_image(const char *path, const char *const *names, void **addresses, size_t count) __attribute__((weak));
static const char *const image_symbol_names[] = {
    "get_jl_RTLD_DEFAULT_handle_addr", "jl_system_image_size", "jl_system_image_data", "jl_image_pointers",
#if JULIA_VERSION_MINOR >= 13
    "jl_system_image_checksum", "jl_image_unpack",
#endif
};
#define IMAGE_SYMBOL_COUNT (sizeof(image_symbol_names) / sizeof(image_symbol_names[0]))
static whisk_image_t **loaded_images;
static size_t loaded_image_count;

static const whisk_image_t *load_image(const char *filename) JL_NOTSAFEPOINT
{
    if (whisk_load_image == NULL)
        return NULL;
    for (size_t i = 0; i < loaded_image_count; i++) {
        if (strcmp(loaded_images[i]->library, filename) == 0)
            return loaded_images[i];
    }
    void *found[IMAGE_SYMBOL_COUNT];
    if (whisk_load_image(filename, image_symbol_names, found, IMAGE_SYMBOL_COUNT) != 0)
        return NULL;
    whisk_image_t *image = (whisk_image_t*)malloc_s(sizeof(whisk_image_t));
    image->library = strdup(filename);
    image->get_jl_RTLD_DEFAULT_handle_addr = found[0];
    image->jl_system_image_size = found[1];
    image->jl_system_image_data = found[2];
    image->jl_image_pointers = found[3];
#if JULIA_VERSION_MINOR >= 13
    image->jl_system_image_checksum = found[4];
    image->jl_image_unpack = found[5];
#endif
    loaded_images = (whisk_image_t**)realloc_s(loaded_images, (loaded_image_count + 1) * sizeof(*loaded_images));
    loaded_images[loaded_image_count++] = image;
    return image;
}

static int is_image(jl_libhandle handle) JL_NOTSAFEPOINT
{
    if (&whisk_image_count != NULL && (const whisk_image_t*)handle >= whisk_images &&
        (const whisk_image_t*)handle < whisk_images + whisk_image_count)
        return 1;
    for (size_t i = 0; i < loaded_image_count; i++) {
        if (handle == loaded_images[i])
            return 1;
    }
    return 0;
}

static void *image_symbol(const whisk_image_t *image, const char *symbol) JL_NOTSAFEPOINT
{
    if (strcmp(symbol, "get_jl_RTLD_DEFAULT_handle_addr") == 0)
        return image->get_jl_RTLD_DEFAULT_handle_addr;
    if (strcmp(symbol, "jl_system_image_size") == 0)
        return image->jl_system_image_size;
    if (strcmp(symbol, "jl_system_image_data") == 0)
        return image->jl_system_image_data;
    if (strcmp(symbol, "jl_image_pointers") == 0)
        return image->jl_image_pointers;
#if JULIA_VERSION_MINOR >= 13
    if (strcmp(symbol, "jl_system_image_checksum") == 0)
        return image->jl_system_image_checksum;
    if (strcmp(symbol, "jl_image_unpack") == 0)
        return image->jl_image_unpack;
#endif
    return NULL;
}

JL_DLLEXPORT jl_libhandle jl_dlopen(const char *filename, unsigned flags) JL_NOTSAFEPOINT
{
    (void)flags;
    if (filename == NULL)
        return SELF;
    const whisk_image_t *image = find_image(filename);
    return (jl_libhandle)(image != NULL ? image : load_image(filename));
}
JL_DLLEXPORT int jl_dlclose(jl_libhandle handle) JL_NOTSAFEPOINT { (void)handle; return 0; }

// Opening a library by name (Libdl.dlopen, and with it every JLL package when it is
// loaded). A module that can find its symbols by name contains all the native code it
// will ever have, so any library "is" the module: the open succeeds, and what the
// library was wanted for is settled when a symbol is looked up in it. A module
// without a symbol table has nothing to offer by name.
extern const size_t whisk_symbol_count __attribute__((weak));

JL_DLLEXPORT jl_libhandle jl_load_dynamic_library(const char *fname, unsigned flags, int throw_err)
{
    (void)flags;
    if (fname == NULL || &whisk_symbol_count != NULL)
        return SELF;
    if (throw_err)
        jl_errorf("could not load library \"%s\": a wasm module cannot load libraries at run time", fname);
    return NULL;
}

// --- the module's symbols by name ----------------------------------------------------
// sorted by name; defined only in modules linked with a symbol table
extern const whisk_symbol_t whisk_symbols[] __attribute__((weak));

static const whisk_symbol_t *find_exact(const char *name)
{
    if (&whisk_symbol_count == NULL)
        return NULL;
    size_t low = 0, high = whisk_symbol_count;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        int order = strcmp(name, whisk_symbols[middle].name);
        if (order == 0)
            return &whisk_symbols[middle];
        if (order < 0)
            high = middle;
        else
            low = middle + 1;
    }
    return NULL;
}

// Julia code names the runtime's functions `jl_x`. Natively those are small exports of
// the loader library that jump to `ijl_x` in libjulia-internal, which is the name the
// functions are defined under here (jl_exported_funcs.inc).
const whisk_symbol_t *whisk_find_symbol(const char *name)
{
    const whisk_symbol_t *symbol = find_exact(name);
    if (symbol == NULL && strncmp(name, "jl_", 3) == 0) {
        char internal[256];
        if (strlen(name) + 2 <= sizeof(internal)) {
            internal[0] = 'i';
            strcpy(internal + 1, name);
            symbol = find_exact(internal);
        }
    }
    return symbol;
}

static int by_address(const void *a, const void *b)
{
    uintptr_t x = (uintptr_t)(*(const whisk_symbol_t *const*)a)->address;
    uintptr_t y = (uintptr_t)(*(const whisk_symbol_t *const*)b)->address;
    return x < y ? -1 : x > y;
}

// Functions and data have separate address ranges (table indices and memory), which
// overlap as numbers; only functions are looked up by address.
const whisk_symbol_t *whisk_symbol_at(void *address)
{
    static const whisk_symbol_t **functions;   // sorted by address, built on first use
    static size_t nfunctions;
    if (&whisk_symbol_count == NULL)
        return NULL;
    if (functions == NULL) {
        functions = (const whisk_symbol_t**)malloc_s(whisk_symbol_count * sizeof(*functions));
        for (size_t i = 0; i < whisk_symbol_count; i++) {
            if (whisk_symbols[i].signature != NULL)
                functions[nfunctions++] = &whisk_symbols[i];
        }
        qsort(functions, nfunctions, sizeof(*functions), by_address);
    }
    size_t low = 0, high = nfunctions;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (functions[middle]->address == address)
            return functions[middle];
        if ((uintptr_t)address < (uintptr_t)functions[middle]->address)
            high = middle;
        else
            low = middle + 1;
    }
    return NULL;
}

static void *find_address(const char *name)
{
    const whisk_symbol_t *symbol = whisk_find_symbol(name);
    return symbol == NULL ? NULL : symbol->address;
}

// What Julia looks up by name in every module, with or without a symbol table: the
// system image's check that it was linked against this runtime (staticdata.c,
// get_image_buf) and, from Julia 1.13 on, the parts of the system image
// (jl_image_unpack_uncomp) and the public copies of its own data pointers. The image
// is part of the module, so they are ordinary symbols here.
extern void **get_jl_RTLD_DEFAULT_handle_addr(void);
#if JULIA_VERSION_MINOR >= 13
extern char jl_system_image_data;
extern size_t jl_system_image_size;
extern uint32_t jl_system_image_checksum;
extern jl_image_pointers_t jl_image_pointers;
// The public copies of the runtime's data pointers (jl_nothing, jl_any_type, ...), which
// it fills in by name (jltypes.c, export_jl_sysimg_globals); generated by jlgen/gen.sh.
extern void *whisk_exported_data(const char *symbol) JL_NOTSAFEPOINT;
#endif

static void *system_image_symbol(const char *symbol) JL_NOTSAFEPOINT
{
    if (strcmp(symbol, "get_jl_RTLD_DEFAULT_handle_addr") == 0)
        return (void*)&get_jl_RTLD_DEFAULT_handle_addr;
#if JULIA_VERSION_MINOR >= 13
    if (strcmp(symbol, "jl_system_image_data") == 0)
        return (void*)&jl_system_image_data;
    if (strcmp(symbol, "jl_system_image_size") == 0)
        return (void*)&jl_system_image_size;
    if (strcmp(symbol, "jl_system_image_checksum") == 0)
        return (void*)&jl_system_image_checksum;
    if (strcmp(symbol, "jl_image_pointers") == 0)
        return (void*)&jl_image_pointers;
    return whisk_exported_data(symbol);
#else
    return NULL;
#endif
}

// The address of `symbol` in the module or in a package image. The module is SELF and
// also the default handle, NULL, with which Julia is started on an image that is
// linked into the program (jl_init_with_image_handle).
static void *find_in(jl_libhandle handle, const char *symbol) JL_NOTSAFEPOINT
{
    if (handle == SELF || handle == NULL) {
        void *address = system_image_symbol(symbol);
        return address != NULL ? address : find_address(symbol);
    }
    return is_image(handle) ? image_symbol((const whisk_image_t*)handle, symbol) : NULL;
}

void *whisk_require_symbol(const char *name)
{
    void *address = find_in(SELF, name);
    if (address == NULL)
        jl_errorf("the function `%s` is not part of this wasm module", name);
    return address;
}

#if JULIA_VERSION_MINOR >= 13
// (`search_deps`: whether to look in the libraries a library depends on. There is one.)
JL_DLLEXPORT int jl_dlsym(jl_libhandle handle, const char *symbol, void **value, int throw_err, int search_deps) JL_NOTSAFEPOINT
#else
JL_DLLEXPORT int jl_dlsym(jl_libhandle handle, const char *symbol, void **value, int throw_err) JL_NOTSAFEPOINT
#endif
{
    *value = find_in(handle, symbol);
    if (*value != NULL)
        return 1;
    if (throw_err)
        jl_errorf("the function `%s` is not part of this wasm module", symbol);
    return 0;
}

JL_DLLEXPORT const char *jl_dlfind(const char *name) { (void)name; return NULL; }

// The C library's names for the same (wasi-libc declares them and has none). LLVM, in a
// module that compiles at run time, finds the runtime's symbols through these.
void *dlopen(const char *file, int mode) { (void)mode; return jl_load_dynamic_library(file, 0, 0); }
int dlclose(void *handle) { (void)handle; return 0; }
void *dlsym(void *restrict handle, const char *restrict name) { return find_in(handle, name); }
char *dlerror(void) { return "a wasm module cannot load libraries at run time"; }

JL_DLLEXPORT void *jl_get_library_(const char *f_lib, int throw_err)
{
    if (f_lib == NULL || f_lib == JL_EXE_LIBNAME || f_lib == JL_LIBJULIA_INTERNAL_DL_LIBNAME ||
        f_lib == JL_LIBJULIA_DL_LIBNAME)
        return SELF;
    return jl_load_dynamic_library(f_lib, JL_RTLD_DEFAULT, throw_err);
}

// A `ccall` that could not be bound when the module was built ends up here when it
// runs. All libraries are linked into the module, so the library name only serves
// the error message.
JL_DLLEXPORT void *jl_load_and_lookup(const char *f_lib, const char *f_name, _Atomic(void*) *hnd)
{
    (void)hnd;
    void *address = find_address(f_name);
    if (address != NULL)
        return address;
    int in_module = f_lib == NULL || f_lib == JL_EXE_LIBNAME || f_lib == JL_LIBJULIA_INTERNAL_DL_LIBNAME ||
                    f_lib == JL_LIBJULIA_DL_LIBNAME;
    if (in_module)
        jl_errorf("ccall: the function `%s` is not part of this wasm module", f_name);
    jl_errorf("ccall: the function `%s` of the library \"%s\" is not part of this wasm module",
              f_name, f_lib);
}

#if JULIA_VERSION_MINOR >= 13
// Libdl registers its `dlopen` here, for a `ccall` whose library is a value computed at
// run time (runtime_ccall.cpp). Whatever the library, its code is in the module.
jl_value_t *jl_libdl_dlopen_func JL_GLOBALLY_ROOTED;

JL_DLLEXPORT void *jl_lazy_load_and_lookup(jl_value_t *lib_val, jl_value_t *f_name)
{
    (void)lib_val;
    if (jl_is_symbol(f_name))
        return whisk_require_symbol(jl_symbol_name((jl_sym_t*)f_name));
    if (jl_is_string(f_name))
        return whisk_require_symbol(jl_string_data(f_name));
    jl_type_error("ccall function name", (jl_value_t*)jl_symbol_type, f_name);
}
#else
JL_DLLEXPORT void *jl_lazy_load_and_lookup(jl_value_t *lib_val, const char *f_name)
{
    (void)lib_val;
    return whisk_require_symbol(f_name);
}
#endif

// runtime_ccall.cpp reports the JIT in use (Sys.JIT); there is none
JL_DLLEXPORT jl_value_t *jl_get_JIT(void) { return jl_cstr_to_string("none"); }

// --- cfunction (runtime_ccall.cpp) -----------------------------------------------------
// A C-callable entry (`@cfunction`, `Base.@ccallable`) finds the code to run through
// jl_get_abi_converter on its first call in each world. This is a C transcription of
// runtime_ccall.cpp's function, of the Julia release the runtime is built for. Where
// the compiled code's calling convention does not match what the C side declared,
// native Julia generates an adapter with the JIT; jl_jit_abi_converter below is the
// "no JIT" behaviour of the same file.
static const char *name_from_method_instance(jl_method_instance_t *li) JL_NOTSAFEPOINT
{
    return jl_is_method(li->def.method) ? jl_symbol_name(li->def.method->name) : "top-level scope";
}

#if JULIA_VERSION_MINOR >= 13
typedef struct {
    _Atomic(void*) fptr;
    _Atomic(size_t) last_world;
    jl_code_instance_t **plast_codeinst;
    jl_code_instance_t *last_codeinst;
    void *unspecialized;
    jl_value_t *const *const declrt;
    jl_value_t *const *const sigt;
    size_t flags;
} cfuncdata_t;

// jl_jit_abi_converter_fallback: compiled code is used where its calling convention
// is the declared one. (Weak: Julia's code generator, in a module that has it, defines
// the function that compiles an adapter.)
__attribute__((weak))
JL_DLLEXPORT void *jl_jit_abi_converter(jl_task_t *ct, jl_abi_t from_abi, jl_code_instance_t *codeinst)
{
    (void)ct;
    if (codeinst == NULL)
        return NULL;
    uint8_t specsigflags;
    jl_callptr_t invoke = NULL;
    void *specptr = NULL;
    jl_read_codeinst_invoke(codeinst, &specsigflags, &invoke, &specptr, 1);
    if (specptr != NULL && jl_specptr_matches_abi(from_abi, codeinst, specsigflags, invoke))
        return specptr;
    return NULL;
}

static void *assign_fptr(cfuncdata_t *cfuncdata, size_t world, jl_code_instance_t *codeinst, void *f)
{
    cfuncdata->plast_codeinst = &cfuncdata->last_codeinst;
    cfuncdata->last_codeinst = codeinst;
    jl_atomic_store_relaxed(&cfuncdata->fptr, f);
    jl_atomic_store_release(&cfuncdata->last_world, world);
    JL_UNLOCK(&cfun_lock);
    return f;
}

JL_DLLEXPORT void *jl_get_abi_converter(jl_task_t *ct, void *data)
{
    cfuncdata_t *cfuncdata = (cfuncdata_t*)data;
    jl_value_t *sigt = *cfuncdata->sigt;
    jl_value_t *declrt = *cfuncdata->declrt;
    int specsig = cfuncdata->flags & 1;
    size_t nargs = jl_nparams(sigt);
    jl_value_t *mi;
    jl_code_instance_t *codeinst;
    size_t world;
    JL_LOCK(&cfun_lock);
    do {
        size_t last_world_v = jl_atomic_load_relaxed(&cfuncdata->last_world);
        void *f = jl_atomic_load_relaxed(&cfuncdata->fptr);
        jl_code_instance_t *last_ci = cfuncdata->plast_codeinst ? *cfuncdata->plast_codeinst : NULL;
        world = jl_atomic_load_acquire(&jl_world_counter);
        ct->world_age = world;
        if (world == last_world_v) {
            JL_UNLOCK(&cfun_lock);
            return f;
        }
        mi = jl_get_specialization1((jl_tupletype_t*)sigt, world, 0);
        if (mi != jl_nothing && !jl_subtype(sigt, ((jl_method_instance_t*)mi)->def.method->sig))
            mi = jl_nothing;        // partially covered: not a guaranteed dispatch
        if (f != NULL) {
            if (last_ci == NULL) {
                if (mi == jl_nothing) {
                    jl_atomic_store_release(&cfuncdata->last_world, world);
                    JL_UNLOCK(&cfun_lock);
                    return f;
                }
            }
            else if ((jl_value_t*)jl_get_ci_mi(last_ci) == mi && jl_atomic_load_relaxed(&last_ci->max_world) >= world) {
                jl_atomic_store_release(&cfuncdata->last_world, world);
                JL_UNLOCK(&cfun_lock);
                return f;
            }
        }
        JL_UNLOCK(&cfun_lock);
        codeinst = mi != jl_nothing ? jl_type_infer((jl_method_instance_t*)mi, world, SOURCE_MODE_ABI, jl_options.trim) : NULL;
        JL_LOCK(&cfun_lock);
    } while (jl_atomic_load_acquire(&jl_world_counter) != world);
    size_t last_world_v = jl_atomic_load_relaxed(&cfuncdata->last_world);
    void *f = jl_atomic_load_relaxed(&cfuncdata->fptr);
    if (world == last_world_v) {
        JL_UNLOCK(&cfun_lock);
        return f;
    }
    jl_abi_t from_abi = { sigt, declrt, nargs, specsig, 0 /* is_opaque_closure */ };
    if (codeinst == NULL) {
        // an adapter to a dynamic dispatch
        if (cfuncdata->unspecialized == NULL)
            cfuncdata->unspecialized = jl_jit_abi_converter(ct, from_abi, NULL);
        if (cfuncdata->unspecialized == NULL) {
            JL_UNLOCK(&cfun_lock);
            jl_errorf("cfunction not available in this build of Julia");
        }
        return assign_fptr(cfuncdata, world, codeinst, cfuncdata->unspecialized);
    }
    jl_value_t *astrt = codeinst->rettype;
    if (astrt != (jl_value_t*)jl_bottom_type &&
        jl_type_intersection(astrt, declrt) == jl_bottom_type) {
        jl_printf(JL_STDERR, "WARNING: cfunction: return type of %s does not match\n", name_from_method_instance((jl_method_instance_t*)mi));
    }
    f = jl_jit_abi_converter(ct, from_abi, codeinst);
    if (f == NULL) {
        // no adapter: fall back to dynamic dispatch
        f = cfuncdata->unspecialized;
        if (f == NULL) {
            JL_UNLOCK(&cfun_lock);
            jl_errorf("cfunction not available in this build of Julia");
        }
    }
    return assign_fptr(cfuncdata, world, codeinst, f);
}
#else
typedef struct {
    jl_code_instance_t **plast_codeinst;
    jl_code_instance_t *last_codeinst;
    void *unspecialized;
    jl_value_t *const *const declrt;
    jl_value_t *const *const sigt;
    size_t flags;
} cfuncdata_t;

// (weak: Julia's code generator, in a module that has it, defines the function that
// compiles an adapter)
__attribute__((weak))
JL_DLLEXPORT void *jl_jit_abi_converter(jl_task_t *ct, void *unspecialized, jl_value_t *declrt,
                                        jl_value_t *sigt, size_t nargs, int specsig,
                                        jl_code_instance_t *codeinst, jl_callptr_t invoke,
                                        void *target, int target_specsig)
{
    (void)ct; (void)declrt; (void)sigt; (void)nargs; (void)specsig; (void)codeinst; (void)invoke;
    (void)target; (void)target_specsig;
    if (unspecialized)
        return unspecialized;
    jl_errorf("cfunction not available in this build of Julia");
}

static void *assign_fptr(_Atomic(void*) *fptr, _Atomic(size_t) *last_world, cfuncdata_t *cfuncdata,
                         size_t world, jl_code_instance_t *codeinst, void *f)
{
    cfuncdata->plast_codeinst = &cfuncdata->last_codeinst;
    cfuncdata->last_codeinst = codeinst;
    jl_atomic_store_relaxed(fptr, f);
    jl_atomic_store_release(last_world, world);
    JL_UNLOCK(&cfun_lock);
    return f;
}

JL_DLLEXPORT void *jl_get_abi_converter(jl_task_t *ct, _Atomic(void*) *fptr, _Atomic(size_t) *last_world, void *data)
{
    cfuncdata_t *cfuncdata = (cfuncdata_t*)data;
    jl_value_t *sigt = *cfuncdata->sigt;
    jl_value_t *declrt = *cfuncdata->declrt;
    int specsig = cfuncdata->flags & 1;
    size_t nargs = jl_nparams(sigt);
    jl_method_instance_t *mi;
    jl_code_instance_t *codeinst;
    size_t world;
    JL_LOCK(&cfun_lock);
    do {
        size_t last_world_v = jl_atomic_load_relaxed(last_world);
        void *f = jl_atomic_load_relaxed(fptr);
        jl_code_instance_t *last_ci = cfuncdata->plast_codeinst ? *cfuncdata->plast_codeinst : NULL;
        world = jl_atomic_load_acquire(&jl_world_counter);
        ct->world_age = world;
        if (world == last_world_v) {
            JL_UNLOCK(&cfun_lock);
            return f;
        }
        mi = jl_get_specialization1((jl_tupletype_t*)sigt, world, 0);
        if (f != NULL) {
            if (last_ci == NULL) {
                if (mi == NULL) {
                    jl_atomic_store_release(last_world, world);
                    JL_UNLOCK(&cfun_lock);
                    return f;
                }
            }
            else if (jl_get_ci_mi(last_ci) == mi && jl_atomic_load_relaxed(&last_ci->max_world) >= world) {
                jl_atomic_store_release(last_world, world);
                JL_UNLOCK(&cfun_lock);
                return f;
            }
        }
        JL_UNLOCK(&cfun_lock);
        codeinst = mi ? jl_type_infer(mi, world, SOURCE_MODE_ABI, jl_options.trim) : NULL;
        JL_LOCK(&cfun_lock);
    } while (jl_atomic_load_acquire(&jl_world_counter) != world);
    size_t last_world_v = jl_atomic_load_relaxed(last_world);
    void *f = jl_atomic_load_relaxed(fptr);
    if (world == last_world_v) {
        JL_UNLOCK(&cfun_lock);
        return f;
    }
    jl_callptr_t invoke = NULL;
    if (codeinst != NULL) {
        jl_value_t *astrt = codeinst->rettype;
        if (astrt != (jl_value_t*)jl_bottom_type &&
            jl_type_intersection(astrt, declrt) == jl_bottom_type) {
            jl_printf(JL_STDERR, "WARNING: cfunction: return type of %s does not match\n", name_from_method_instance(mi));
        }
        uint8_t specsigflags;
        jl_read_codeinst_invoke(codeinst, &specsigflags, &invoke, &f, 1);
        if (invoke != NULL) {
            if (invoke == jl_fptr_const_return_addr) {
                return assign_fptr(fptr, last_world, cfuncdata, world, codeinst,
                    jl_jit_abi_converter(ct, cfuncdata->unspecialized, declrt, sigt, nargs, specsig, codeinst, invoke, NULL, 0));
            }
            else if (invoke == jl_fptr_args_addr) {
                assert(f);
                if (!specsig && jl_subtype(astrt, declrt))
                    return assign_fptr(fptr, last_world, cfuncdata, world, codeinst, f);
                return assign_fptr(fptr, last_world, cfuncdata, world, codeinst,
                    jl_jit_abi_converter(ct, cfuncdata->unspecialized, declrt, sigt, nargs, specsig, codeinst, invoke, f, 0));
            }
            else if (specsigflags & 0b1) {
                assert(f);
                if (specsig && jl_egal(mi->specTypes, sigt) && jl_egal(declrt, astrt))
                    return assign_fptr(fptr, last_world, cfuncdata, world, codeinst, f);
                return assign_fptr(fptr, last_world, cfuncdata, world, codeinst,
                    jl_jit_abi_converter(ct, cfuncdata->unspecialized, declrt, sigt, nargs, specsig, codeinst, invoke, f, 1));
            }
        }
    }
    f = jl_jit_abi_converter(ct, cfuncdata->unspecialized, declrt, sigt, nargs, specsig, codeinst, invoke, NULL, 0);
    if (codeinst == NULL)
        cfuncdata->unspecialized = f;
    return assign_fptr(fptr, last_world, cfuncdata, world, codeinst, f);
}
#endif

// a closure passed as a C function pointer needs code generated at run time
JL_DLLEXPORT jl_value_t *jl_get_cfunction_trampoline(
    jl_value_t *fobj, jl_datatype_t *result, htable_t *cache, jl_svec_t *fill,
    void *(*init_trampoline)(void *tramp, void **nval),
    jl_unionall_t *env, jl_value_t **vals)
{
    (void)fobj; (void)result; (void)cache; (void)fill; (void)init_trampoline; (void)env; (void)vals;
    jl_error("cfunction: closures as C function pointers need run-time code generation, "
             "which a wasm module does not have");
}
