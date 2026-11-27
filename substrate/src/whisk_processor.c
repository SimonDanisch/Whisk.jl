// whisk_processor.c — the "processor" interface of the runtime (natively processor.cpp
// and its per-architecture files): which CPU the code runs on, and how the native code
// of a system image is found.
//
// A wasm module has exactly one target and no function multiversioning, so the image
// tables Julia emits (jl_image_pointers: per-shard function and global-variable
// tables) are read without the target matching and clone resolution that
// processor.cpp::parse_sysimg performs for native images. Everything else in that
// function is reproduced here field by field.
#include <stdlib.h>
#include <string.h>
#include "julia.h"
#include "julia_internal.h"
#include "processor.h"

// same layout as processor.h, which only defines it for C++
static const uint32_t sysimg_tag_mask = 0x80000000u;

// The tables of one image, the system image or a package image: both are laid out the
// same way.
static jl_image_t read_image_tables(jl_image_buf_t image)
{
    jl_image_t res = {0};
    if (image.kind != JL_IMAGE_KIND_SO)
        return res;

    const jl_image_pointers_t *pointers = (const jl_image_pointers_t*)image.pointers;
    if (pointers->header->version != 1)
        jl_error("Image file is not compatible with this version of Julia");

    uint32_t nfvars = pointers->header->nfvars;
    uint32_t ngvars = pointers->header->ngvars;
    void **fvars = (void**)calloc(nfvars ? nfvars : 1, sizeof(void*));
    const char **gvars = (const char**)calloc(ngvars ? ngvars : 1, sizeof(char*));

    for (uint32_t s = 0; s < pointers->header->nshards; s++) {
        jl_image_shard_t shard = pointers->shards[s];
        // one target, compiled once: the clone tables must describe "no clones"
        if (!(shard.clone_idxs[0] & sysimg_tag_mask) && shard.clone_idxs[0] != 0)
            jl_error("Image contains multiversioned code, which a wasm module cannot select");

        uintptr_t nfunc = *shard.fvar_count;
        for (uintptr_t i = 0; i < nfunc; i++)
            fvars[shard.fvar_idxs[i]] = shard.fvar_ptrs[i];

        uint32_t n = (uint32_t)shard.gvar_offsets[0];
        const char *data_base = (const char*)shard.gvar_offsets;
        for (uint32_t i = 0; i < n; i++)
            gvars[shard.gvar_idxs[i]] = data_base + shard.gvar_offsets[i + 1];
    }

    if (nfvars != 0) {
        res.fptrs.ptrs = fvars;
        res.fptrs.nptrs = nfvars;
    }
    if (ngvars != 0) {
        int32_t *offsets = (int32_t*)malloc(sizeof(int32_t) * ngvars);
        res.gvars_base = (const char*)pointers->header;
        for (uint32_t i = 0; i < ngvars; i++)
            offsets[i] = (int32_t)(gvars[i] - res.gvars_base);
        res.gvars_offsets = offsets;
        res.ngvars = ngvars;
    }
    free(gvars);
    res.base = image.base;

    // How compiled code finds the current task. Natively the image is handed a getter
    // function plus, where the platform has static thread-local storage, the offset of
    // the runtime's task pointer from the thread pointer. A wasm module is one thread
    // whose "thread-local" variables are ordinary globals: the thread pointer is 0
    // and the offset is the variable's address. Whisk's code generation reads the
    // task pointer straight from that address.
    {
        jl_get_pgcstack_func *getter;
        jl_pgcstack_key_t key;
        jl_pgcstack_getkey(&getter, &key);
        jl_tls_offset = (ssize_t)(uintptr_t)key();
        *(jl_get_pgcstack_func**)pointers->ptls->pgcstack_func_slot = getter;
        *(jl_pgcstack_key_t*)pointers->ptls->pgcstack_key_slot = key;
        *pointers->ptls->tls_offset = (size_t)jl_tls_offset;
    }

    res.jl_small_typeof = pointers->jl_small_typeof;
    return res;
}

jl_image_t jl_init_processor_sysimg(jl_image_buf_t image, const char *cpu_target)
{
    (void)cpu_target;
    return read_image_tables(image);
}

// A package image is linked into the module like the system image (whisk_dl.c finds
// it); what Julia loads is its data.
jl_image_t jl_init_processor_pkgimg(jl_image_buf_t image)
{
    return read_image_tables(image);
}

// --- the CPU, as reported to Julia (processor_fallback.cpp's interface) -----------------
// One fixed target: no CPU detection and no optional features to test at run time.
#define WHISK_CPU_NAME "generic"
#define WHISK_CPU_FEATURES "+bulk-memory,+exception-handling,+mutable-globals,+nontrapping-fptoint,+sign-ext,+simd128,+tail-call"

JL_DLLEXPORT jl_value_t *jl_get_cpu_name(void) { return jl_cstr_to_string(WHISK_CPU_NAME); }
JL_DLLEXPORT jl_value_t *jl_get_cpu_features(void) { return jl_cstr_to_string(WHISK_CPU_FEATURES); }
JL_DLLEXPORT void jl_dump_host_cpu(void)
{
    jl_safe_printf("CPU: %s\n", WHISK_CPU_NAME);
    jl_safe_printf("Features: %s\n", WHISK_CPU_FEATURES);
}
JL_DLLEXPORT int jl_test_cpu_feature(jl_cpu_feature_t feature) { (void)feature; return 0; }
// wasm has fused multiply-add only as part of relaxed SIMD, which is not enabled
JL_DLLEXPORT jl_value_t *jl_cpu_has_fma(int bits) { (void)bits; return jl_false; }
// Whether a package image was compiled for a CPU this one can run, natively a
// comparison of its targets with the host's. The answer is nothing for "yes". A cache
// file describes the native package image it was written with; the code that runs here
// is that image's wasm twin, which is linked into the module or absent, never
// incompatible.
JL_DLLEXPORT jl_value_t *jl_check_pkgimage_clones(char *data)
{
    (void)data;
    return jl_nothing;
}

// The targets this image was compiled for, in the serialization Base reads back
// (loading.jl, parse_image_target): a count, then per target its flags, the number of
// feature words with the enabled and disabled feature bits, the CPU name and the
// extra features, each string preceded by its length. There is one target with no
// feature bits.
JL_DLLEXPORT jl_value_t *jl_reflect_clone_targets(void)
{
    const uint32_t name_length = sizeof(WHISK_CPU_NAME) - 1;
    const uint32_t header[] = { 1 /* targets */, 0 /* flags */, 0 /* feature words */, name_length };
    const uint32_t extra_features_length = 0;
    size_t size = sizeof(header) + name_length + sizeof(extra_features_length);
    jl_value_t *array = (jl_value_t*)jl_alloc_array_1d(jl_array_uint8_type, size);
    uint8_t *out = jl_array_data(array, uint8_t);
    memcpy(out, header, sizeof(header));
    memcpy(out + sizeof(header), WHISK_CPU_NAME, name_length);
    memcpy(out + sizeof(header) + name_length, &extra_features_length, sizeof(extra_features_length));
    return array;
}
// no feature has a bit, so none has a name
JL_DLLEXPORT void jl_reflect_feature_names(const void **feature_names, size_t *nfeatures)
{
    *feature_names = NULL;
    *nfeatures = 0;
}

// The floating point environment cannot be changed on wasm: subnormals are always
// kept and NaN payloads propagate. Asking for that default succeeds (0); asking for
// anything else fails (1), as on native CPUs without the control bits.
JL_DLLEXPORT int32_t jl_get_zero_subnormals(void) { return 0; }
JL_DLLEXPORT int32_t jl_set_zero_subnormals(int8_t isZero) { return isZero; }
JL_DLLEXPORT int32_t jl_get_default_nans(void) { return 0; }
JL_DLLEXPORT int32_t jl_set_default_nans(int8_t isDefault) { return isDefault; }
