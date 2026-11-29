// whisk_uv.c — libuv's locks, threads and system queries, for wasm.
//
// A wasm module is one thread: locks are uncontended, creating a thread fails, and
// waiting for another thread to signal can never succeed and is reported as the
// deadlock it is. The event loop is in whisk_uv_loop.c, files in whisk_uv_fs.c.
// Declarations: jlgen/uv.h (the stand-in for <uv.h>).
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "julia.h"
#include "julia_internal.h"

static _Noreturn void uv_deadlock(const char *what)
{
    jl_safe_printf("fatal: %s would block forever (single-threaded wasm runtime)\n", what);
    abort();
}

// --- locks, condition variables, semaphores, barriers -----------------------
int uv_mutex_init(uv_mutex_t *handle) { handle->unused = 0; return 0; }
void uv_mutex_lock(uv_mutex_t *handle) { (void)handle; }
void uv_mutex_unlock(uv_mutex_t *handle) { (void)handle; }

int uv_cond_init(uv_cond_t *cond) { cond->unused = 0; return 0; }
void uv_cond_signal(uv_cond_t *cond) { (void)cond; }
void uv_cond_broadcast(uv_cond_t *cond) { (void)cond; }
void uv_cond_wait(uv_cond_t *cond, uv_mutex_t *mutex) { (void)cond; (void)mutex; uv_deadlock("uv_cond_wait"); }
int uv_cond_timedwait(uv_cond_t *cond, uv_mutex_t *mutex, uint64_t timeout)
{
    (void)cond; (void)mutex; (void)timeout;
    return UV_ETIMEDOUT;
}

// a semaphore is its counter
int uv_sem_init(uv_sem_t *sem, unsigned int value) { sem->unused = (int)value; return 0; }
void uv_sem_post(uv_sem_t *sem) { sem->unused++; }
void uv_sem_wait(uv_sem_t *sem)
{
    if (sem->unused <= 0)
        uv_deadlock("uv_sem_wait");
    sem->unused--;
}

// one participant: the barrier is complete as soon as it is reached
int uv_barrier_init(uv_barrier_t *barrier, unsigned int count) { barrier->unused = (int)count; return 0; }
int uv_barrier_wait(uv_barrier_t *barrier)
{
    if (barrier->unused > 1)
        uv_deadlock("uv_barrier_wait");
    return 1;
}

// --- threads -----------------------------------------------------------------
int uv_thread_create(uv_thread_t *tid, uv_thread_cb entry, void *arg)
{
    (void)tid; (void)entry; (void)arg;
    return UV_ENOSYS;
}
int uv_thread_detach(uv_thread_t *tid) { (void)tid; return 0; }
// (no thread was ever created)
int uv_thread_join(uv_thread_t *tid) { (void)tid; return UV_ENOSYS; }
uv_thread_t uv_thread_self(void) { return pthread_self(); }
int uv_thread_setaffinity(uv_thread_t *tid, char *cpumask, char *oldmask, size_t mask_size)
{
    (void)tid; (void)cpumask; (void)oldmask; (void)mask_size;
    return UV_ENOSYS;
}
int uv_thread_getaffinity(uv_thread_t *tid, char *cpumask, size_t mask_size)
{
    (void)tid; (void)cpumask; (void)mask_size;
    return UV_ENOSYS;
}
int uv_cpumask_size(void) { return UV_ENOSYS; }

// --- queries -------------------------------------------------------------------
// The GC sizes its collection heuristics from these. A wasm64 memory can grow to
// 16 GiB in current engines, but browsers commonly refuse far earlier; 4 GiB is the
// budget the collector plans with.
uint64_t uv_get_total_memory(void) { return (uint64_t)4 << 30; }
uint64_t uv_get_constrained_memory(void) { return 0; }
// what the module could still take: the planned budget less what it has grown to
uint64_t uv_get_free_memory(void)
{
    uint64_t used = (uint64_t)__builtin_wasm_memory_size(0) << 16;
    return used < uv_get_total_memory() ? uv_get_total_memory() - used : 0;
}
uint64_t uv_get_available_memory(void) { return uv_get_free_memory(); }

// WASI has no working directory; the libc keeps one for the module (initially "/").
int uv_cwd(char *buffer, size_t *size)
{
    if (getcwd(buffer, *size) == NULL)
        return uv_translate_sys_error(errno);
    *size = strlen(buffer);
    return 0;
}
int uv_chdir(const char *dir)
{
    return chdir(dir) == 0 ? 0 : uv_translate_sys_error(errno);
}
static int copy_path(const char *path, char *buffer, size_t *size)
{
    size_t len = strlen(path);
    if (len >= *size) {
        *size = len + 1;
        return UV_ENOBUFS;
    }
    memcpy(buffer, path, len + 1);
    *size = len;
    return 0;
}
// libuv: $HOME if set, otherwise the password database. There are no users on wasm;
// the fallback is the root of whatever file system the host provides.
int uv_os_homedir(char *buffer, size_t *size)
{
    const char *home = getenv("HOME");
    return copy_path(home != NULL && home[0] != '\0' ? home : "/", buffer, size);
}
// libuv: $TMPDIR, $TMP, $TEMP, $TEMPDIR, else /tmp
int uv_os_tmpdir(char *buffer, size_t *size)
{
    static const char *const variables[] = { "TMPDIR", "TMP", "TEMP", "TEMPDIR" };
    for (size_t i = 0; i < sizeof(variables) / sizeof(variables[0]); i++) {
        const char *directory = getenv(variables[i]);
        if (directory != NULL && directory[0] != '\0')
            return copy_path(directory, buffer, size);
    }
    return copy_path("/tmp", buffer, size);
}
char **uv_setup_args(int argc, char **argv) { (void)argc; return argv; }
// A wasm module has no path. Julia's initialization requires one (it derives
// Sys.BINDIR from it) and treats a failure as fatal, so the module is given a fixed
// virtual location; see also jl_get_libdir in whisk_sys.c.
int uv_exepath(char *buffer, size_t *size)
{
    static const char path[] = "/julia/bin/julia";
    if (*size < sizeof(path))
        return UV_ENOBUFS;
    memcpy(buffer, path, sizeof(path));
    *size = sizeof(path) - 1;
    return 0;
}

uv_pid_t uv_os_getpid(void) { return 1; }
unsigned int uv_available_parallelism(void) { return 1; }
int uv_getrusage(uv_rusage_t *rusage) { (void)rusage; return UV_ENOSYS; }

// synchronous form only (cb == NULL), which is all the runtime uses
int uv_random(uv_loop_t *loop, uv_random_t *req, void *buf, size_t buflen, unsigned flags, uv_random_cb cb)
{
    (void)loop; (void)req; (void)flags;
    if (cb != NULL)
        return UV_ENOSYS;
    char *p = (char*)buf;
    while (buflen > 0) {                 // getentropy takes at most 256 bytes per call
        size_t n = buflen < 256 ? buflen : 256;
        if (getentropy(p, n) != 0)
            return uv_translate_sys_error(errno);
        p += n; buflen -= n;
    }
    return 0;
}
