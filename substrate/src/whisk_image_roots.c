// whisk_image_roots.c — let the collector visit every object of the system image.
//
// The collector never frees an image object, but it does not know what one points to
// until it has visited it. An image object starts out "old, not yet marked", and the
// write barrier, which records an old object when it receives a pointer to a young
// one, only fires for objects that are marked. Until an image object is visited for
// the first time, that visit is all that keeps the young objects it points to alive.
//
// In a full system image every object is reachable from the collector's roots through
// the bindings of the modules. A trimmed image keeps almost no bindings (staticdata.c,
// jl_queue_module_for_serialization); its objects are referenced from compiled code,
// through the image's table of global variables, which is not a root. A type that
// only compiled code refers to is then never visited, and a type created at run time
// and entered into its type cache is freed while the cache still holds it.
//
// So all image objects are made roots, through the hook Julia provides for external
// roots (julia_gcext.h). An image object stays marked until the next full sweep, which
// unmarks them all (gc_sweep_sysimg), so the collection after each full sweep, and the
// very first one, need the visit.
//
// The objects are enumerated from the image itself, whose relocation data starts with
// the list of the positions of all object headers. Format: staticdata.c, the section
// map in jl_restore_system_image_from_stream_ and the list in jl_read_reloclist.
#include <string.h>
#include "julia.h"
#include "julia_internal.h"
#include "julia_gcext.h"
#include "processor.h"

#if JULIA_VERSION_MINOR >= 13
// the data of the system image, which is linked into the module (up to Julia 1.12,
// processor.h declares it)
extern char jl_system_image_data;
#endif

static uintptr_t read_word(const char *at)
{
    uintptr_t word;
    memcpy(&word, at, sizeof(word));
    return word;
}

// Where the relocation data of the image starts: after the object data, the constant
// data and the symbols, each preceded by its size.
static const uint8_t *image_relocations(const char *image)
{
    size_t pos = sizeof(uintptr_t) + read_word(image);
    size_t sizeof_constdata = read_word(image + pos);
    pos = LLT_ALIGN(pos + sizeof(uintptr_t), JL_CACHE_BYTE_ALIGNMENT) + sizeof_constdata;
    size_t sizeof_symbols = read_word(image + pos);
    pos = LLT_ALIGN(pos + sizeof(uintptr_t), 8) + sizeof_symbols;
    pos = LLT_ALIGN(pos + sizeof(uintptr_t), 8);        // past the size of the relocation data
    return (const uint8_t*)image + pos;
}

static void mark_image_objects(int full) JL_NOTSAFEPOINT
{
    (void)full;
    static int marked_after = -1;       // the number of full sweeps the marks postdate
    int full_sweeps = jl_gc_num().full_sweep;
    if (marked_after == full_sweeps)
        return;
    marked_after = full_sweeps;
    jl_ptls_t ptls = jl_current_task->ptls;
    const char *image = &jl_system_image_data;
    // header positions, each stored as the distance from the previous one in 7-bit
    // groups, low group first; a distance of zero ends the list
    const uint8_t *list = image_relocations(image);
    size_t pos = 0;
    while (1) {
        size_t distance = 0;
        int shift = 0;
        uint8_t group;
        do {
            group = *list++;
            distance |= (size_t)(group & 0x7f) << shift;
            shift += 7;
        } while (group & 0x80);
        if (distance == 0)
            break;
        pos += distance;
        jl_gc_mark_queue_obj(ptls, jl_valueof((jl_taggedvalue_t*)(image + pos)));
    }
}

// Defined by whisk_interpreter.c, which is linked with images that are not trimmed.
// Those keep their bindings, and so do the package images loaded on top of them.
extern const char whisk_image_keeps_bindings __attribute__((weak));

__attribute__((constructor))
static void whisk_register_image_roots(void)
{
    if (&whisk_image_keeps_bindings == NULL)
        jl_gc_set_cb_root_scanner(mark_image_objects, 1);
}
