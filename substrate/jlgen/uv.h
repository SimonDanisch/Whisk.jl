// Stand-in for libuv's <uv.h> on wasm.
//
// The wasm runtime links no libuv: there is no event loop, no OS threads and no
// native I/O. Julia's runtime core still names a small part of the libuv API
// (locks, condition variables, thread handles, a few queries). This header declares
// exactly that part with libuv's own prototypes; src/wasm_uv.c implements it for a
// single thread. Anything else from libuv is deliberately absent so that a new use
// in a Julia runtime file is a compile error here, not a silent stub.
#ifndef WHISK_UV_H
#define WHISK_UV_H

#include <stddef.h>
#include <stdint.h>
#include <errno.h>
#include <pthread.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#define UV__ERR(x) (-(x))
#define UV_ETIMEDOUT UV__ERR(ETIMEDOUT)
#define UV_ENOSYS UV__ERR(ENOSYS)

// Handle types, numbered as in libuv (UV_HANDLE_TYPE_MAP). Julia reads `type` out of
// stream handles to tell an ios_t from a libuv handle (support/ios.h: `bm` sits at the
// offset of uv_stream_s.type), so the leading fields below match libuv's layout:
// {data, loop, type}. The only handle that exists on wasm is the plain file
// (jl_uv_file_t, type UV_FILE), which is how Julia represents stdio that is not a
// terminal, pipe or socket.
typedef enum {
    UV_UNKNOWN_HANDLE = 0,
    UV_ASYNC, UV_CHECK, UV_FS_EVENT, UV_FS_POLL, UV_HANDLE, UV_IDLE, UV_NAMED_PIPE,
    UV_POLL, UV_PREPARE, UV_PROCESS, UV_STREAM, UV_TCP, UV_TIMER, UV_TTY, UV_UDP,
    UV_SIGNAL,
    UV_FILE,
    UV_HANDLE_TYPE_MAX
} uv_handle_type;

typedef struct uv_loop_s { void *data; unsigned int stop_flag; } uv_loop_t;
#define WHISK_UV_HANDLE_FIELDS void *data; uv_loop_t *loop; uv_handle_type type;
typedef struct uv_handle_s { WHISK_UV_HANDLE_FIELDS } uv_handle_t;
typedef struct uv_stream_s { WHISK_UV_HANDLE_FIELDS } uv_stream_t;
typedef struct uv_tty_s { WHISK_UV_HANDLE_FIELDS } uv_tty_t;
typedef struct uv_pipe_s { WHISK_UV_HANDLE_FIELDS } uv_pipe_t;
typedef struct uv_tcp_s { WHISK_UV_HANDLE_FIELDS } uv_tcp_t;
typedef struct uv_process_s { WHISK_UV_HANDLE_FIELDS int pid; } uv_process_t;
typedef int uv_os_fd_t;
typedef int uv_os_sock_t;
#define UV_STDIN_FD 0
#define UV_STDOUT_FD 1
#define UV_STDERR_FD 2
typedef enum { UV_TTY_MODE_NORMAL = 0, UV_TTY_MODE_RAW, UV_TTY_MODE_IO } uv_tty_mode_t;
typedef void (*uv_walk_cb)(uv_handle_t *handle, void *arg);

uv_handle_type uv_guess_handle(uv_os_fd_t file);     // always UV_FILE
int uv_is_closing(const uv_handle_t *handle);
void uv_unref(uv_handle_t *handle);
void uv_walk(uv_loop_t *loop, uv_walk_cb walk_cb, void *arg);
void uv_library_shutdown(void);
uv_loop_t *uv_default_loop(void);
const char *uv_strerror(int err);
const char *uv_err_name(int err);
// terminals, pipes and sockets do not exist; these report UV_ENOSYS
int uv_tty_init(uv_loop_t *loop, uv_tty_t *handle, uv_os_fd_t fd, int readable);
int uv_tty_set_mode(uv_tty_t *handle, uv_tty_mode_t mode);
int uv_tty_reset_mode(void);
int uv_pipe_init(uv_loop_t *loop, uv_pipe_t *handle, int ipc);
int uv_pipe_open(uv_pipe_t *handle, uv_os_fd_t file);
int uv_tcp_init(uv_loop_t *loop, uv_tcp_t *handle);
int uv_tcp_open(uv_tcp_t *handle, uv_os_sock_t sock);

// Synchronisation objects: one thread, so they carry no state. They keep a nonzero
// size because Julia embeds them in structs and takes their address.
typedef struct { int unused; } uv_mutex_t;
typedef struct { int unused; } uv_cond_t;
typedef struct { int unused; } uv_sem_t;
typedef struct { int unused; } uv_barrier_t;
typedef pthread_t uv_thread_t;
typedef void (*uv_thread_cb)(void *arg);

int uv_mutex_init(uv_mutex_t *handle);
void uv_mutex_lock(uv_mutex_t *handle);
void uv_mutex_unlock(uv_mutex_t *handle);

int uv_cond_init(uv_cond_t *cond);
void uv_cond_signal(uv_cond_t *cond);
void uv_cond_broadcast(uv_cond_t *cond);
void uv_cond_wait(uv_cond_t *cond, uv_mutex_t *mutex);
int uv_cond_timedwait(uv_cond_t *cond, uv_mutex_t *mutex, uint64_t timeout);

int uv_sem_init(uv_sem_t *sem, unsigned int value);
void uv_sem_post(uv_sem_t *sem);
void uv_sem_wait(uv_sem_t *sem);

int uv_barrier_init(uv_barrier_t *barrier, unsigned int count);
int uv_barrier_wait(uv_barrier_t *barrier);

int uv_thread_create(uv_thread_t *tid, uv_thread_cb entry, void *arg);
int uv_thread_detach(uv_thread_t *tid);
uv_thread_t uv_thread_self(void);
int uv_thread_setaffinity(uv_thread_t *tid, char *cpumask, char *oldmask, size_t mask_size);
int uv_thread_getaffinity(uv_thread_t *tid, char *cpumask, size_t mask_size);
int uv_cpumask_size(void);

uint64_t uv_get_total_memory(void);
uint64_t uv_get_constrained_memory(void);
int uv_cwd(char *buffer, size_t *size);
int uv_chdir(const char *dir);
int uv_os_homedir(char *buffer, size_t *size);   // $HOME, else the root directory

// There is no event loop: uv_run reports "no pending events" at once.
typedef enum { UV_RUN_DEFAULT = 0, UV_RUN_ONCE, UV_RUN_NOWAIT } uv_run_mode;
int uv_run(uv_loop_t *loop, uv_run_mode mode);
void uv_stop(uv_loop_t *loop);

char **uv_setup_args(int argc, char **argv);
int uv_exepath(char *buffer, size_t *size);

uint64_t uv_hrtime(void);                  // monotonic nanoseconds
typedef int uv_pid_t;
uv_pid_t uv_os_getpid(void);
unsigned int uv_available_parallelism(void);

typedef struct { int64_t tv_sec; int32_t tv_usec; } uv_timeval_t;
typedef struct {
    uv_timeval_t ru_utime, ru_stime;
    uint64_t ru_maxrss, ru_ixrss, ru_idrss, ru_isrss, ru_minflt, ru_majflt, ru_nswap,
             ru_inblock, ru_oublock, ru_msgsnd, ru_msgrcv, ru_nsignals, ru_nvcsw, ru_nivcsw;
} uv_rusage_t;
int uv_getrusage(uv_rusage_t *rusage);     // not available: UV_ENOSYS

// File status, in libuv's layout (Julia copies it into Base's StatStruct). Requests
// are synchronous only (cb == NULL); a file system exists if the host provides one
// through WASI.
typedef struct { int64_t tv_sec; int32_t tv_nsec; } uv_timespec_t;
typedef struct {
    uint64_t st_dev, st_mode, st_nlink, st_uid, st_gid, st_rdev, st_ino, st_size,
             st_blksize, st_blocks, st_flags, st_gen;
    uv_timespec_t st_atim, st_mtim, st_ctim, st_birthtim;
} uv_stat_t;
typedef struct uv_fs_s {
    void *data;
    uv_loop_t *loop;
    ssize_t result;
    void *ptr;
    const char *path;
    uv_stat_t statbuf;
} uv_fs_t;
typedef void (*uv_fs_cb)(uv_fs_t *req);
int uv_fs_stat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_lstat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_fstat(uv_loop_t *loop, uv_fs_t *req, uv_os_fd_t file, uv_fs_cb cb);
void uv_fs_req_cleanup(uv_fs_t *req);

typedef struct uv_random_s uv_random_t;
typedef void (*uv_random_cb)(uv_random_t *req, int status, void *buf, size_t buflen);
int uv_random(uv_loop_t *loop, uv_random_t *req, void *buf, size_t buflen,
              unsigned flags, uv_random_cb cb);

#ifdef __cplusplus
}
#endif
#endif
