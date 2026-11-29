// whisk_sys.c — pieces of signal-handling.c, signals-unix.c, precompile.c and
// coverage.cpp that the runtime core references. (sys.c and init.c themselves are
// compiled unmodified.)
#include "julia.h"
#include "julia_internal.h"

// --- signal-handling.c ---------------------------------------------------------------
uv_mutex_t live_tasks_lock;
uv_mutex_t bt_data_prof_lock;
uv_mutex_t profile_show_peek_cond_lock;
JL_DLLEXPORT void jl_init_profile_lock(void) {}
// The locks around what a profiler reads while the program is stopped (the code
// generator's records of compiled code). There is no profiler, and one thread.
int jl_lock_profile(void) { return 1; }
JL_DLLEXPORT void jl_unlock_profile(void) {}
int jl_lock_profile_wr(void) { return 1; }
void jl_unlock_profile_wr(void) {}
// wasm delivers no signals: nothing to install or restore
void jl_install_thread_signal_handler(jl_ptls_t ptls) { (void)ptls; }
void jl_install_default_signal_handlers(void) {}
void jl_install_sigint_handler(void) {}
void restore_signals(void) {}

// SIGINT is never delivered, so there is nothing to exit on
JL_DLLEXPORT void jl_exit_on_sigint(int on) { (void)on; }
// Base registers the wake-up handle of its "print a profile on SIGUSR1/SIGINFO"
// listener here. The signal cannot arrive; the handle is kept as natively.
static uv_async_t *profile_show_peek_cond_loc;
JL_DLLEXPORT void jl_set_peek_cond(uv_async_t *cond) { profile_show_peek_cond_loc = cond; }

// make it invalid for a task to return to its stack (verbatim from signal-handling.c,
// minus the wake-up of a sleeping thread)
void jl_task_frame_noreturn(jl_task_t *ct) JL_NOTSAFEPOINT
{
    jl_set_safe_restore(NULL);
    if (ct) {
        ct->gcstack = NULL;
        ct->eh = NULL;
        ct->world_age = 1;
        jl_ptls_t ptls = ct->ptls;
        small_arraylist_t *locks = &ptls->locks;
        for (size_t i = locks->len; i > 0; i--)
            jl_mutex_unlock_nogc((jl_mutex_t*)locks->items[i - 1]);
        locks->len = 0;
        ptls->in_pure_callback = 0;
        ptls->in_finalizer = 0;
        ptls->defer_signal = 0;
        jl_atomic_store_release(&ptls->gc_state, JL_GC_STATE_UNSAFE);
        jl_atomic_store_relaxed(&ct->_state, JL_TASK_STATE_RUNNABLE);
    }
}

// A fatal runtime error: say what is known. There are no signals and no native
// unwinder; the backtrace is the interpreter frames stackwalk.c can see.
#if JULIA_VERSION_MINOR >= 13
// (signal-handling.c's function without what it does about the signal: the caller
// has recorded the backtrace)
void jl_fprint_critical_error(ios_t *s, int sig, int si_code, bt_context_t *context, jl_task_t *ct)
{
    (void)sig; (void)si_code; (void)context;
    jl_safe_fprintf(s, "in expression starting at %s:%d\n", jl_atomic_load_relaxed(&jl_filename), jl_atomic_load_relaxed(&jl_lineno));
    if (ct) {
        jl_bt_element_t *bt_data = ct->ptls->bt_data;
        size_t n = ct->ptls->bt_size;
        for (size_t i = 0; i < n; i += jl_bt_entry_size(bt_data + i))
            jl_fprint_bt_entry_codeloc(s, bt_data + i);
    }
    jl_gc_debug_fprint_status(s);
    jl_gc_debug_fprint_critical_error(s);
}
#else
void jl_critical_error(int sig, int si_code, bt_context_t *context, jl_task_t *ct)
{
    (void)sig; (void)si_code; (void)context; (void)ct;
    jl_safe_printf("fatal: error thrown and no exception handler available.\n");
    jlbacktrace();
}
#endif

// --- signals-unix.c: inspecting another thread's stack; there is no other thread ----
#if JULIA_VERSION_MINOR >= 13
int jl_thread_suspend(int16_t tid, bt_context_t *ctx) JL_NOTSAFEPOINT { (void)tid; (void)ctx; return 0; }
#else
int jl_thread_suspend_and_get_state(int tid, int timeout, bt_context_t *ctx) JL_NOTSAFEPOINT { (void)tid; (void)timeout; (void)ctx; return 0; }
#endif
void jl_thread_resume(int tid) JL_NOTSAFEPOINT { (void)tid; }
bt_context_t *jl_to_bt_context(void *sigctx) JL_NOTSAFEPOINT { return (bt_context_t*)sigctx; }
void jl_with_stackwalk_lock(void (*f)(void*) JL_NOTSAFEPOINT, void *ctx) JL_NOTSAFEPOINT { f(ctx); }

// --- precompile.c / coverage.cpp: a wasm module never writes compiler output,
// coverage or allocation logs -------------------------------------------------------
JL_DLLEXPORT int jl_generating_output(void) { return 0; }
JL_DLLEXPORT void jl_write_compiler_output(void) {}
void jl_write_coverage_data(const char *output) { (void)output; }
void jl_write_malloc_log(void) {}
