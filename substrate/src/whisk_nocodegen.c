// whisk_nocodegen.c — parts of Julia's C++ half that the runtime core calls and that
// are not the codegen plugin interface: the inference engine's bookkeeping and the
// allocation / heap-snapshot profilers.
//
// (The codegen interface itself — jl_compile_codeinst, jl_generate_fptr_for_unspecialized
// and friends — comes from Julia's own codegen-stubs.c, the fallbacks Julia uses
// natively when libjulia-codegen is absent; see build64.sh.)
#include <stdlib.h>
#include "julia.h"
#include "julia_internal.h"
#include "gc-heap-snapshot.h"
#include "gc-alloc-profiler.h"

// --- inference engine (engine.cpp) -------------------------------------------------------
// The engine hands out one in-progress CodeInstance per (MethodInstance, owner) so
// that concurrent inference tasks do not duplicate work. On one thread a second
// reservation of the same key can only be a cycle, which engine.cpp answers by
// returning the fresh CodeInstance without queueing — reproduced here.
typedef struct { jl_method_instance_t *mi; jl_value_t *owner; jl_code_instance_t *ci; } reservation_t;
static reservation_t *reservations = NULL;
static size_t nreservations = 0, reservations_cap = 0;

jl_code_instance_t *jl_engine_reserve(jl_method_instance_t *m, jl_value_t *owner)
{
    jl_task_t *ct = jl_current_task;
    ct->ptls->engine_nqueued++;
    jl_code_instance_t *ci = jl_new_codeinst_uninit(m, owner);
    for (size_t i = 0; i < nreservations; i++) {
        if (reservations[i].mi == m && reservations[i].owner == owner) {
            ct->ptls->engine_nqueued--;
            return ci;
        }
    }
    if (nreservations == reservations_cap) {
        reservations_cap = reservations_cap ? reservations_cap * 2 : 32;
        reservations = (reservation_t*)realloc(reservations, reservations_cap * sizeof(reservation_t));
        if (reservations == NULL)
            abort();
    }
    reservations[nreservations++] = (reservation_t){m, owner, ci};
    return ci;
}
int jl_engine_hasreserved(jl_method_instance_t *m, jl_value_t *owner) JL_NOTSAFEPOINT
{
    for (size_t i = 0; i < nreservations; i++)
        if (reservations[i].mi == m && reservations[i].owner == owner)
            return 1;
    return 0;
}
void jl_engine_fulfill(jl_code_instance_t *ci, jl_code_info_t *src)
{
    (void)src;
    for (size_t i = 0; i < nreservations; i++) {
        if (reservations[i].ci == ci) {
            jl_current_task->ptls->engine_nqueued--;
            reservations[i] = reservations[--nreservations];
            return;
        }
    }
}
// reservations are released by fulfill; with one thread none can be orphaned
void jl_engine_sweep(jl_ptls_t *gc_all_tls_states) JL_NOTSAFEPOINT { (void)gc_all_tls_states; }

// --- profilers (gc-heap-snapshot.cpp, gc-alloc-profiler.cpp) ----------------------------------
// Both are off and cannot be switched on; the GC only calls the recorders when the
// corresponding flag is set.
int gc_heap_snapshot_enabled = 0;
int g_alloc_profile_enabled = 0;
jl_mutex_t heapsnapshot_lock;
void _gc_heap_snapshot_record_root(jl_value_t *root, char *name) JL_NOTSAFEPOINT { (void)root; (void)name; }
#if JULIA_VERSION_MINOR >= 13
int _gc_heap_snapshot_try_claim_image(jl_value_t *a) JL_NOTSAFEPOINT { (void)a; return 0; }
#endif
void _gc_heap_snapshot_record_frame_to_object_edge(void *from, jl_value_t *to) JL_NOTSAFEPOINT { (void)from; (void)to; }
void _gc_heap_snapshot_record_task_to_frame_edge(jl_task_t *from, void *to) JL_NOTSAFEPOINT { (void)from; (void)to; }
void _gc_heap_snapshot_record_frame_to_frame_edge(jl_gcframe_t *from, jl_gcframe_t *to) JL_NOTSAFEPOINT { (void)from; (void)to; }
void _gc_heap_snapshot_record_array_edge(jl_value_t *from, jl_value_t *to, size_t index) JL_NOTSAFEPOINT { (void)from; (void)to; (void)index; }
void _gc_heap_snapshot_record_object_edge(jl_value_t *from, jl_value_t *to, void *slot) JL_NOTSAFEPOINT { (void)from; (void)to; (void)slot; }
void _gc_heap_snapshot_record_module_to_binding(jl_module_t *module, jl_value_t *bindings, jl_value_t *bindingkeyset) JL_NOTSAFEPOINT { (void)module; (void)bindings; (void)bindingkeyset; }
void _gc_heap_snapshot_record_internal_array_edge(jl_value_t *from, jl_value_t *to) JL_NOTSAFEPOINT { (void)from; (void)to; }
void _gc_heap_snapshot_record_foreign_memory_edge(jl_value_t *from, void *to, size_t bytes) JL_NOTSAFEPOINT { (void)from; (void)to; (void)bytes; }
void _gc_heap_snapshot_record_gc_roots(jl_value_t *root, char *name) JL_NOTSAFEPOINT { (void)root; (void)name; }
void _gc_heap_snapshot_record_finlist(jl_value_t *finlist, size_t index) JL_NOTSAFEPOINT { (void)finlist; (void)index; }
void _gc_heap_snapshot_record_binding_partition_edge(jl_value_t *from, jl_value_t *to) JL_NOTSAFEPOINT { (void)from; (void)to; }
void _maybe_record_alloc_to_profile(jl_value_t *val, size_t size, jl_datatype_t *typ) JL_NOTSAFEPOINT { (void)val; (void)size; (void)typ; }
