// whisk_uv.c — libuv's part of the Julia runtime, for wasm.
//
// Natively, libuv gives Julia its locks, threads and event loop, and jl_uv.c builds
// Julia's stream output on top. A wasm module here is one thread with no event loop,
// so: locks are uncontended, creating a thread fails, and waiting for another thread
// to signal can never succeed and is reported as the deadlock it is.
// Declarations: jlgen/uv.h (the stand-in for <uv.h>).
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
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

// There is no file system yet: the working directory is its root and cannot change.
int uv_cwd(char *buffer, size_t *size)
{
    if (*size < 2)
        return UV__ERR(ENOBUFS);
    buffer[0] = '/'; buffer[1] = '\0';
    *size = 1;
    return 0;
}
int uv_chdir(const char *dir)
{
    return (dir[0] == '/' && dir[1] == '\0') ? 0 : UV__ERR(ENOENT);
}
// libuv: $HOME if set, otherwise the password database. There are no users on wasm;
// the fallback is the root of whatever file system the host provides.
int uv_os_homedir(char *buffer, size_t *size)
{
    const char *home = getenv("HOME");
    if (home == NULL || home[0] == '\0')
        home = "/";
    size_t len = strlen(home);
    if (len >= *size) {
        *size = len + 1;
        return UV__ERR(ENOBUFS);
    }
    memcpy(buffer, home, len + 1);
    *size = len;
    return 0;
}
char **uv_setup_args(int argc, char **argv) { (void)argc; return argv; }
// A wasm module has no path. Julia's initialization requires one (it derives
// Sys.BINDIR from it) and treats a failure as fatal, so the module is given a fixed
// virtual location; see also jl_get_libdir in whisk_sys.c.
int uv_exepath(char *buffer, size_t *size)
{
    static const char path[] = "/julia/bin/julia";
    if (*size < sizeof(path))
        return UV__ERR(ENOBUFS);
    memcpy(buffer, path, sizeof(path));
    *size = sizeof(path) - 1;
    return 0;
}

uint64_t uv_hrtime(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}
uv_pid_t uv_os_getpid(void) { return 1; }
unsigned int uv_available_parallelism(void) { return 1; }
int uv_getrusage(uv_rusage_t *rusage) { (void)rusage; return UV_ENOSYS; }

// --- file status ----------------------------------------------------------------
static int stat_result(uv_fs_t *req, int rc, const struct stat *st)
{
    req->ptr = NULL;
    if (rc != 0)
        return (int)(req->result = UV__ERR(errno));
    uv_stat_t *out = &req->statbuf;
    memset(out, 0, sizeof(*out));
    out->st_dev = st->st_dev;
    out->st_mode = st->st_mode;
    out->st_nlink = st->st_nlink;
    out->st_ino = st->st_ino;
    out->st_size = (uint64_t)st->st_size;
    out->st_blksize = (uint64_t)st->st_blksize;
    out->st_blocks = (uint64_t)st->st_blocks;
    out->st_atim = (uv_timespec_t){ st->st_atim.tv_sec, (int32_t)st->st_atim.tv_nsec };
    out->st_mtim = (uv_timespec_t){ st->st_mtim.tv_sec, (int32_t)st->st_mtim.tv_nsec };
    out->st_ctim = (uv_timespec_t){ st->st_ctim.tv_sec, (int32_t)st->st_ctim.tv_nsec };
    out->st_birthtim = out->st_ctim;
    req->ptr = out;
    return (int)(req->result = 0);
}
int uv_fs_stat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    (void)loop;
    if (cb != NULL)
        return UV_ENOSYS;
    struct stat st;
    req->path = path;
    return stat_result(req, stat(path, &st), &st);
}
int uv_fs_lstat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb)
{
    (void)loop;
    if (cb != NULL)
        return UV_ENOSYS;
    struct stat st;
    req->path = path;
    return stat_result(req, lstat(path, &st), &st);
}
int uv_fs_fstat(uv_loop_t *loop, uv_fs_t *req, uv_os_fd_t file, uv_fs_cb cb)
{
    (void)loop;
    if (cb != NULL)
        return UV_ENOSYS;
    struct stat st;
    req->path = NULL;
    return stat_result(req, fstat(file, &st), &st);
}
void uv_fs_req_cleanup(uv_fs_t *req) { (void)req; }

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
            return UV__ERR(errno);
        p += n; buflen -= n;
    }
    return 0;
}

// --- the event loop that is not there --------------------------------------------
// It exists as an object (Julia stores it in handles) but never has work.
static uv_loop_t whisk_loop;
uv_loop_t *uv_default_loop(void) { return &whisk_loop; }
JL_DLLEXPORT uv_loop_t *jl_global_event_loop(void) { return jl_io_loop; }
int uv_run(uv_loop_t *loop, uv_run_mode mode) { (void)mode; loop->stop_flag = 0; return 0; }
void uv_stop(uv_loop_t *loop) { loop->stop_flag = 1; }
void uv_walk(uv_loop_t *loop, uv_walk_cb walk_cb, void *arg) { (void)loop; (void)walk_cb; (void)arg; }
void uv_unref(uv_handle_t *handle) { (void)handle; }
int uv_is_closing(const uv_handle_t *handle) { (void)handle; return 0; }
void uv_library_shutdown(void) {}
void jl_init_uv(void) { JL_MUTEX_INIT(&jl_uv_mutex, "jl_uv_mutex"); }
// plain files have nothing to close asynchronously; other handle kinds do not exist
JL_DLLEXPORT void jl_close_uv(uv_handle_t *handle) { (void)handle; }

// --- handles ----------------------------------------------------------------------------
uv_handle_type uv_guess_handle(uv_os_fd_t file) { (void)file; return UV_FILE; }
int uv_tty_init(uv_loop_t *loop, uv_tty_t *handle, uv_os_fd_t fd, int readable) { (void)loop; (void)handle; (void)fd; (void)readable; return UV_ENOSYS; }
int uv_tty_set_mode(uv_tty_t *handle, uv_tty_mode_t mode) { (void)handle; (void)mode; return UV_ENOSYS; }
int uv_tty_reset_mode(void) { return 0; }
int uv_pipe_init(uv_loop_t *loop, uv_pipe_t *handle, int ipc) { (void)loop; (void)handle; (void)ipc; return UV_ENOSYS; }
int uv_pipe_open(uv_pipe_t *handle, uv_os_fd_t file) { (void)handle; (void)file; return UV_ENOSYS; }
int uv_tcp_init(uv_loop_t *loop, uv_tcp_t *handle) { (void)loop; (void)handle; return UV_ENOSYS; }
int uv_tcp_open(uv_tcp_t *handle, uv_os_sock_t sock) { (void)handle; (void)sock; return UV_ENOSYS; }
const char *uv_strerror(int err) { return strerror(-err); }
const char *uv_err_name(int err) { (void)err; return "UV_ERROR"; }
JL_DLLEXPORT int jl_process_events(void) { return 0; }
void jl_wake_libuv(void) {}
void jl_wait_empty_begin(void) {}
void jl_wait_empty_end(void) {}

jl_mutex_t jl_uv_mutex;
_Atomic(int) jl_uv_n_waiters = 0;
void JL_UV_LOCK(void) { JL_LOCK(&jl_uv_mutex); }

// --- output (jl_uv.c) ---------------------------------------------------------------
// A stream is one of: a bare file descriptor (sys.c's initial JL_STDOUT/JL_STDERR,
// before init.c's init_stdio ran), a jl_uv_file_t (stdio after init_stdio:
// uv_guess_handle says UV_FILE), or an ios_t.

static void write_all(int fd, const char *str, size_t n)
{
    while (n > 0) {
        ssize_t w = write(fd, str, n);
        if (w <= 0)
            return;                      // nowhere to report a failing stderr
        str += w; n -= (size_t)w;
    }
}

JL_DLLEXPORT void jl_uv_puts(uv_stream_t *stream, const char *str, size_t n)
{
    if (stream == (void*)STDOUT_FILENO || stream == (void*)STDERR_FILENO)
        write_all((int)(intptr_t)stream, str, n);
    else if (stream->type == UV_FILE)
        write_all(((jl_uv_file_t*)stream)->file, str, n);
    else if (stream->type > UV_HANDLE_TYPE_MAX)
        ios_write((ios_t*)stream, str, n);
    else
        abort();                         // a libuv stream kind that cannot exist here
}

JL_DLLEXPORT void jl_uv_putb(uv_stream_t *stream, uint8_t b) { jl_uv_puts(stream, (char*)&b, 1); }
JL_DLLEXPORT void jl_uv_flush(uv_stream_t *stream) { (void)stream; }

JL_DLLEXPORT int jl_vprintf(uv_stream_t *s, const char *format, va_list args)
{
    char *str = NULL;
    va_list al;
    va_copy(al, args);
    int c = vasprintf(&str, format, al);
    if (c >= 0) {
        jl_uv_puts(s, str, (size_t)c);
        free(str);
    }
    va_end(al);
    return c;
}

JL_DLLEXPORT int jl_printf(uv_stream_t *s, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int c = jl_vprintf(s, format, args);
    va_end(args);
    return c;
}

JL_DLLEXPORT void jl_safe_printf(const char *fmt, ...)
{
    static char buf[1000];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    buf[sizeof(buf) - 1] = '\0';
    write_all(STDERR_FILENO, buf, strlen(buf));
}
