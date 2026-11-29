// Stand-in for libuv's <uv.h> on wasm.
//
// The wasm runtime does not link libuv: a wasm module has no sockets, pipes, terminals,
// child processes or OS threads, and its event loop is the host's (the browser's or
// node's). What Julia needs from libuv there is small: the loop with timers and
// wake-ups, synchronous file operations, locks, and a few queries. This header declares
// that part with libuv's own names and prototypes, and src/whisk_uv*.c implements it.
//
// Julia's jl_uv.c is compiled unchanged against this header, so it also declares the
// stream, socket and process API that file names. Those functions exist and report
// UV_ENOSYS.
//
// Two things are fixed by the system image rather than by this file, because Base was
// compiled on the host with the host's libuv:
//   * the numbers of the handle types, request types and error codes
//     (gen/host_constants.h, generated from the installed Julia's uv_constants.jl);
//   * the sizes Base allocates for handles and requests (`_sizeof_uv_timer`, ...).
//     Every struct here is smaller than libuv's on any host; whisk_uv_loop.c asserts
//     the bound.
#ifndef WHISK_UV_H
#define WHISK_UV_H

#include <stddef.h>
#include <stdint.h>
#include <errno.h>
#include <pthread.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netdb.h>
#include "host_constants.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- errors -----------------------------------------------------------------------
// The UV_E* values are the host's (host_constants.h). UV__EOF is libuv's fixed number.
#define UV__EOF (-4095)
#define UV__UNKNOWN (-4094)
// libuv's messages (UV_ERRNO_MAP of uv.h)
#define WHISK_UV_ERRNO_MAP(XX)                                                    \
  XX(E2BIG, "argument list too long")                                             \
  XX(EACCES, "permission denied")                                                 \
  XX(EADDRINUSE, "address already in use")                                        \
  XX(EADDRNOTAVAIL, "address not available")                                      \
  XX(EAFNOSUPPORT, "address family not supported")                                \
  XX(EAGAIN, "resource temporarily unavailable")                                  \
  XX(EAI_ADDRFAMILY, "address family not supported")                              \
  XX(EAI_AGAIN, "temporary failure")                                              \
  XX(EAI_BADFLAGS, "bad ai_flags value")                                          \
  XX(EAI_BADHINTS, "invalid value for hints")                                     \
  XX(EAI_CANCELED, "request canceled")                                            \
  XX(EAI_FAIL, "permanent failure")                                               \
  XX(EAI_FAMILY, "ai_family not supported")                                       \
  XX(EAI_MEMORY, "out of memory")                                                 \
  XX(EAI_NODATA, "no address")                                                    \
  XX(EAI_NONAME, "unknown node or service")                                       \
  XX(EAI_OVERFLOW, "argument buffer overflow")                                    \
  XX(EAI_PROTOCOL, "resolved protocol is unknown")                                \
  XX(EAI_SERVICE, "service not available for socket type")                        \
  XX(EAI_SOCKTYPE, "socket type not supported")                                   \
  XX(EALREADY, "connection already in progress")                                  \
  XX(EBADF, "bad file descriptor")                                                \
  XX(EBUSY, "resource busy or locked")                                            \
  XX(ECANCELED, "operation canceled")                                             \
  XX(ECHARSET, "invalid Unicode character")                                       \
  XX(ECONNABORTED, "software caused connection abort")                            \
  XX(ECONNREFUSED, "connection refused")                                          \
  XX(ECONNRESET, "connection reset by peer")                                      \
  XX(EDESTADDRREQ, "destination address required")                                \
  XX(EEXIST, "file already exists")                                               \
  XX(EFAULT, "bad address in system call argument")                               \
  XX(EFBIG, "file too large")                                                     \
  XX(EHOSTUNREACH, "host is unreachable")                                         \
  XX(EINTR, "interrupted system call")                                            \
  XX(EINVAL, "invalid argument")                                                  \
  XX(EIO, "i/o error")                                                            \
  XX(EISCONN, "socket is already connected")                                      \
  XX(EISDIR, "illegal operation on a directory")                                  \
  XX(ELOOP, "too many symbolic links encountered")                                \
  XX(EMFILE, "too many open files")                                               \
  XX(EMSGSIZE, "message too long")                                                \
  XX(ENAMETOOLONG, "name too long")                                               \
  XX(ENETDOWN, "network is down")                                                 \
  XX(ENETUNREACH, "network is unreachable")                                       \
  XX(ENFILE, "file table overflow")                                               \
  XX(ENOBUFS, "no buffer space available")                                        \
  XX(ENODEV, "no such device")                                                    \
  XX(ENOENT, "no such file or directory")                                         \
  XX(ENOMEM, "not enough memory")                                                 \
  XX(ENONET, "machine is not on the network")                                     \
  XX(ENOPROTOOPT, "protocol not available")                                       \
  XX(ENOSPC, "no space left on device")                                           \
  XX(ENOSYS, "function not implemented")                                          \
  XX(ENOTCONN, "socket is not connected")                                         \
  XX(ENOTDIR, "not a directory")                                                  \
  XX(ENOTEMPTY, "directory not empty")                                            \
  XX(ENOTSOCK, "socket operation on non-socket")                                  \
  XX(ENOTSUP, "operation not supported on socket")                                \
  XX(EOVERFLOW, "value too large for defined data type")                          \
  XX(EPERM, "operation not permitted")                                            \
  XX(EPIPE, "broken pipe")                                                        \
  XX(EPROTO, "protocol error")                                                    \
  XX(EPROTONOSUPPORT, "protocol not supported")                                   \
  XX(EPROTOTYPE, "protocol wrong type for socket")                                \
  XX(ERANGE, "result too large")                                                  \
  XX(EROFS, "read-only file system")                                              \
  XX(ESHUTDOWN, "cannot send after transport endpoint shutdown")                  \
  XX(ESPIPE, "invalid seek")                                                      \
  XX(ESRCH, "no such process")                                                    \
  XX(ETIMEDOUT, "connection timed out")                                           \
  XX(ETXTBSY, "text file is busy")                                                \
  XX(EXDEV, "cross-device link not permitted")                                    \
  XX(UNKNOWN, "unknown error")                                                    \
  XX(EOF, "end of file")                                                          \
  XX(ENXIO, "no such device or address")                                          \
  XX(EMLINK, "too many links")                                                    \
  XX(EHOSTDOWN, "host is down")                                                   \
  XX(EREMOTEIO, "remote I/O error")                                               \
  XX(ENOTTY, "inappropriate ioctl for device")                                    \
  XX(EFTYPE, "inappropriate file type or format")                                 \
  XX(EILSEQ, "illegal byte sequence")                                             \
  XX(ESOCKTNOSUPPORT, "socket type not supported")

const char *uv_strerror(int err);
const char *uv_err_name(int err);
// the libuv error for a value of this libc's `errno` (which numbers errors differently
// from the host that Base's constants come from)
int uv_translate_sys_error(int sys_errno);

// --- the loop -----------------------------------------------------------------------
typedef struct uv_loop_s uv_loop_t;
typedef struct uv_handle_s uv_handle_t;
typedef struct uv_stream_s uv_stream_t;
typedef struct uv_timer_s uv_timer_t;
typedef struct uv_async_s uv_async_t;
typedef struct uv_process_s uv_process_t;
typedef struct uv_shutdown_s uv_shutdown_t;
typedef struct { int fd; } uv__io_t;

struct uv_loop_s {
    void *data;
    unsigned int stop_flag;     // set by uv_stop; Julia also clears it directly
    // libuv's table of watched file descriptors; nothing is ever watched
    // (jl_uv_unix_fd_is_watched reads it)
    uv__io_t **watchers;
    unsigned int nwatchers;
    uint64_t time;              // the loop's clock, milliseconds
    uint64_t timer_counter;     // orders timers that are due at the same time
    uv_handle_t *handles;       // every initialized handle
    uv_handle_t *closing;       // handles whose close callback is pending
    uv_timer_t *timers;         // started timers
    struct uv_work_s *finished_work;
    struct uv_fs_s *finished_fs;            // file requests whose callback is due
    struct uv_fs_event_s *fs_events;        // started file watchers
    uint64_t fs_events_due;                 // when the loop looks at the watched paths next
    struct uv_write_s *finished_writes;     // stream requests whose callback is due
    struct uv_shutdown_s *finished_shutdowns;
    unsigned int active_handles; // active and referenced
    _Atomic(int) async_pending;  // some async handle was sent
};

typedef enum { UV_RUN_DEFAULT = 0, UV_RUN_ONCE, UV_RUN_NOWAIT } uv_run_mode;
uv_loop_t *uv_default_loop(void);
int uv_run(uv_loop_t *loop, uv_run_mode mode);
void uv_stop(uv_loop_t *loop);
int uv_loop_alive(const uv_loop_t *loop);
void uv_update_time(uv_loop_t *loop);
uint64_t uv_now(const uv_loop_t *loop);
uint64_t uv_hrtime(void);                  // monotonic nanoseconds
void uv_library_shutdown(void);

// --- handles --------------------------------------------------------------------------
// Julia reads `type` out of stream handles to tell an ios_t from a libuv handle
// (support/ios.h: `bm` sits at the offset of uv_stream_s.type), so the leading fields
// are libuv's: {data, loop, type}.
typedef void (*uv_close_cb)(uv_handle_t *handle);
typedef void (*uv_walk_cb)(uv_handle_t *handle, void *arg);
#define WHISK_UV_HANDLE_FIELDS                                                    \
    void *data;                                                                   \
    uv_loop_t *loop;                                                              \
    uv_handle_type type;                                                          \
    unsigned int flags;                                                           \
    uv_close_cb close_cb;                                                         \
    uv_handle_t *next_handle, *previous_handle;                                   \
    uv_handle_t *next_closing;
struct uv_handle_s { WHISK_UV_HANDLE_FIELDS };

size_t uv_handle_size(uv_handle_type type);
uv_handle_type uv_handle_get_type(const uv_handle_t *handle);
const char *uv_handle_type_name(uv_handle_type type);
void *uv_handle_get_data(const uv_handle_t *handle);
void uv_handle_set_data(uv_handle_t *handle, void *data);
int uv_is_active(const uv_handle_t *handle);
int uv_is_closing(const uv_handle_t *handle);
void uv_close(uv_handle_t *handle, uv_close_cb close_cb);
void uv_ref(uv_handle_t *handle);
void uv_unref(uv_handle_t *handle);
int uv_has_ref(const uv_handle_t *handle);
void uv_walk(uv_loop_t *loop, uv_walk_cb walk_cb, void *arg);

typedef int uv_os_fd_t;
typedef int uv_os_sock_t;
typedef int uv_file;
#define UV_STDIN_FD 0
#define UV_STDOUT_FD 1
#define UV_STDERR_FD 2
int uv_fileno(const uv_handle_t *handle, uv_os_fd_t *fd);
uv_handle_type uv_guess_handle(uv_os_fd_t file);     // always UV_FILE

// timers
typedef void (*uv_timer_cb)(uv_timer_t *handle);
struct uv_timer_s {
    WHISK_UV_HANDLE_FIELDS
    uv_timer_cb timer_cb;
    uint64_t timeout, repeat, start_id;
    uv_timer_t *next_timer;
};
int uv_timer_init(uv_loop_t *loop, uv_timer_t *handle);
int uv_timer_start(uv_timer_t *handle, uv_timer_cb cb, uint64_t timeout, uint64_t repeat);
int uv_timer_stop(uv_timer_t *handle);
int uv_timer_again(uv_timer_t *handle);
void uv_timer_set_repeat(uv_timer_t *handle, uint64_t repeat);
uint64_t uv_timer_get_repeat(const uv_timer_t *handle);
uint64_t uv_timer_get_due_in(const uv_timer_t *handle);

// wake-ups: uv_async_send makes the loop call the handle's callback. It is the one
// libuv function that may be called from outside the loop; here that means by the host
// while the module waits (see whisk_host.h).
typedef void (*uv_async_cb)(uv_async_t *handle);
struct uv_async_s {
    WHISK_UV_HANDLE_FIELDS
    uv_async_cb async_cb;
    _Atomic(int) pending;
};
int uv_async_init(uv_loop_t *loop, uv_async_t *async, uv_async_cb async_cb);
int uv_async_send(uv_async_t *async);

// --- requests -------------------------------------------------------------------------
#define WHISK_UV_REQ_FIELDS void *data; uv_req_type type;
typedef struct uv_req_s { WHISK_UV_REQ_FIELDS } uv_req_t;
size_t uv_req_size(uv_req_type type);
void *uv_req_get_data(const uv_req_t *req);
void uv_req_set_data(uv_req_t *req, void *data);
int uv_cancel(uv_req_t *req);

// Work that libuv would hand to its thread pool. There is one thread: the work runs
// inside uv_queue_work, and the loop reports it as finished on its next turn.
typedef struct uv_work_s uv_work_t;
typedef void (*uv_work_cb)(uv_work_t *req);
typedef void (*uv_after_work_cb)(uv_work_t *req, int status);
struct uv_work_s {
    WHISK_UV_REQ_FIELDS
    uv_loop_t *loop;
    uv_work_cb work_cb;
    uv_after_work_cb after_work_cb;
    uv_work_t *next_finished;
};
int uv_queue_work(uv_loop_t *loop, uv_work_t *req, uv_work_cb work_cb, uv_after_work_cb after_work_cb);

// --- files ------------------------------------------------------------------------------
// A file system exists if the host provides one through WASI. Every request runs inside
// its call. Given a callback, the call returns 0 and the loop calls it with the result
// on its next turn, as libuv does when its thread pool has finished the request.
typedef struct { long tv_sec; long tv_nsec; } uv_timespec_t;
typedef struct {
    uint64_t st_dev, st_mode, st_nlink, st_uid, st_gid, st_rdev, st_ino, st_size,
             st_blksize, st_blocks, st_flags, st_gen;
    uv_timespec_t st_atim, st_mtim, st_ctim, st_birthtim;
} uv_stat_t;
typedef struct {
    uint64_t f_type, f_bsize, f_blocks, f_bfree, f_bavail, f_files, f_ffree;
    uint64_t f_spare[4];
} uv_statfs_t;
typedef enum {
    UV_DIRENT_UNKNOWN, UV_DIRENT_FILE, UV_DIRENT_DIR, UV_DIRENT_LINK, UV_DIRENT_FIFO,
    UV_DIRENT_SOCKET, UV_DIRENT_CHAR, UV_DIRENT_BLOCK
} uv_dirent_type_t;
typedef struct { const char *name; uv_dirent_type_t type; } uv_dirent_t;
typedef struct uv_buf_s { char *base; size_t len; } uv_buf_t;

typedef struct uv_fs_s uv_fs_t;
typedef void (*uv_fs_cb)(uv_fs_t *req);
struct uv_fs_s {
    WHISK_UV_REQ_FIELDS
    uv_loop_t *loop;
    ssize_t result;
    void *ptr;              // the result of stat, readlink, realpath, mkdtemp, statfs
    const char *path;
    uv_stat_t statbuf;
    void *directory;        // scandir: the open directory
    char *owned;            // memory uv_fs_req_cleanup frees
    char *owned_path;
    uv_fs_cb cb;
    uv_fs_t *next_finished;
};
void uv_fs_req_cleanup(uv_fs_t *req);
ssize_t uv_fs_get_result(const uv_fs_t *req);
void *uv_fs_get_ptr(const uv_fs_t *req);
const char *uv_fs_get_path(const uv_fs_t *req);
uv_stat_t *uv_fs_get_statbuf(uv_fs_t *req);
int uv_fs_open(uv_loop_t *loop, uv_fs_t *req, const char *path, int flags, int mode, uv_fs_cb cb);
int uv_fs_close(uv_loop_t *loop, uv_fs_t *req, uv_file file, uv_fs_cb cb);
int uv_fs_read(uv_loop_t *loop, uv_fs_t *req, uv_file file, const uv_buf_t bufs[],
               unsigned int nbufs, int64_t offset, uv_fs_cb cb);
int uv_fs_write(uv_loop_t *loop, uv_fs_t *req, uv_file file, const uv_buf_t bufs[],
                unsigned int nbufs, int64_t offset, uv_fs_cb cb);
int uv_fs_stat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_lstat(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_fstat(uv_loop_t *loop, uv_fs_t *req, uv_file file, uv_fs_cb cb);
int uv_fs_statfs(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_unlink(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_mkdir(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb);
int uv_fs_mkdtemp(uv_loop_t *loop, uv_fs_t *req, const char *tpl, uv_fs_cb cb);
int uv_fs_rmdir(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_scandir(uv_loop_t *loop, uv_fs_t *req, const char *path, int flags, uv_fs_cb cb);
int uv_fs_scandir_next(uv_fs_t *req, uv_dirent_t *ent);
int uv_fs_rename(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path, uv_fs_cb cb);
int uv_fs_ftruncate(uv_loop_t *loop, uv_fs_t *req, uv_file file, int64_t offset, uv_fs_cb cb);
int uv_fs_sendfile(uv_loop_t *loop, uv_fs_t *req, uv_file out_fd, uv_file in_fd,
                   int64_t in_offset, size_t length, uv_fs_cb cb);
int uv_fs_access(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb);
int uv_fs_chmod(uv_loop_t *loop, uv_fs_t *req, const char *path, int mode, uv_fs_cb cb);
int uv_fs_chown(uv_loop_t *loop, uv_fs_t *req, const char *path, unsigned uid, unsigned gid, uv_fs_cb cb);
int uv_fs_futime(uv_loop_t *loop, uv_fs_t *req, uv_file file, double atime, double mtime, uv_fs_cb cb);
int uv_fs_link(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path, uv_fs_cb cb);
int uv_fs_symlink(uv_loop_t *loop, uv_fs_t *req, const char *path, const char *new_path,
                  int flags, uv_fs_cb cb);
int uv_fs_readlink(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);
int uv_fs_realpath(uv_loop_t *loop, uv_fs_t *req, const char *path, uv_fs_cb cb);

// Changes of a file, or of the entries of a directory (whisk_uv_fs_event.c).
typedef struct uv_fs_event_s uv_fs_event_t;
enum uv_fs_event { UV_RENAME = 1, UV_CHANGE = 2 };
typedef void (*uv_fs_event_cb)(uv_fs_event_t *handle, const char *filename, int events, int status);
struct uv_fs_event_s {
    WHISK_UV_HANDLE_FIELDS
    uv_fs_event_cb cb;
    char *path;
    void *seen;                 // what the path looked like when the loop last looked
    uv_fs_event_t *next_event;  // loop->fs_events
};
int uv_fs_event_init(uv_loop_t *loop, uv_fs_event_t *handle);
int uv_fs_event_start(uv_fs_event_t *handle, uv_fs_event_cb cb, const char *path, unsigned int flags);
int uv_fs_event_stop(uv_fs_event_t *handle);
int uv_fs_event_getpath(uv_fs_event_t *handle, char *buffer, size_t *size);

// --- streams ------------------------------------------------------------------------------
// The one kind of stream a module has is the pipe inside the process: what one Julia
// task writes, another reads (redirected output, `Pipe()`). A written byte is readable
// on the loop's next turn. `uv_pipe` makes one and returns a descriptor for each end;
// the descriptors are numbers of this library, not of the operating system.
#define WHISK_UV_STREAM_FIELDS                                                    \
    WHISK_UV_HANDLE_FIELDS                                                        \
    size_t write_queue_size;                                                      \
    uv_shutdown_t *shutdown_req;                                                  \
    uv__io_t io_watcher;
struct uv_stream_s { WHISK_UV_STREAM_FIELDS };
typedef struct uv_write_s uv_write_t;
typedef void (*uv_alloc_cb)(uv_handle_t *handle, size_t suggested_size, struct uv_buf_s *buf);
typedef void (*uv_read_cb)(uv_stream_t *stream, ssize_t nread, const struct uv_buf_s *buf);
typedef void (*uv_write_cb)(uv_write_t *req, int status);
typedef void (*uv_shutdown_cb)(uv_shutdown_t *req, int status);
typedef struct uv_pipe_s {
    WHISK_UV_STREAM_FIELDS
    struct whisk_pipe_s *pipe;  // the pipe this handle is an end of, once opened
    uv_alloc_cb alloc_cb;       // set while reading
    uv_read_cb read_cb;
} uv_pipe_t;
int uv_pipe(uv_file fds[2], int read_flags, int write_flags);
int uv_pipe_init(uv_loop_t *loop, uv_pipe_t *handle, int ipc);
int uv_pipe_open(uv_pipe_t *handle, uv_os_fd_t file);
int uv_read_start(uv_stream_t *stream, uv_alloc_cb alloc_cb, uv_read_cb read_cb);
int uv_read_stop(uv_stream_t *stream);
int uv_write(uv_write_t *req, uv_stream_t *handle, const struct uv_buf_s bufs[], unsigned int nbufs,
             uv_write_cb cb);
int uv_shutdown(uv_shutdown_t *req, uv_stream_t *handle, uv_shutdown_cb cb);
int uv_is_readable(const uv_stream_t *handle);
int uv_is_writable(const uv_stream_t *handle);

// --- what a wasm module does not have: sockets, terminals, processes ----------------------
// The types exist because Julia's stdio setup and jl_uv.c are written against them; the
// functions report UV_ENOSYS, and no such handle ever becomes active.
typedef struct uv_tty_s { WHISK_UV_STREAM_FIELDS } uv_tty_t;
typedef struct uv_tcp_s { WHISK_UV_STREAM_FIELDS } uv_tcp_t;
typedef struct uv_udp_s { WHISK_UV_HANDLE_FIELDS uv__io_t io_watcher; } uv_udp_t;
typedef struct uv_poll_s { WHISK_UV_HANDLE_FIELDS uv__io_t io_watcher; } uv_poll_t;
typedef void (*uv_exit_cb)(uv_process_t *process, int64_t exit_status, int term_signal);
struct uv_process_s { WHISK_UV_HANDLE_FIELDS uv_exit_cb exit_cb; int pid; };

typedef struct uv_connect_s uv_connect_t;
typedef struct uv_udp_send_s uv_udp_send_t;
typedef struct uv_getaddrinfo_s uv_getaddrinfo_t;
typedef struct uv_getnameinfo_s uv_getnameinfo_t;
typedef void (*uv_connect_cb)(uv_connect_t *req, int status);
typedef void (*uv_udp_send_cb)(uv_udp_send_t *req, int status);
typedef void (*uv_getaddrinfo_cb)(uv_getaddrinfo_t *req, int status, struct addrinfo *res);
typedef void (*uv_getnameinfo_cb)(uv_getnameinfo_t *req, int status, const char *hostname,
                                  const char *service);
// `next_done` chains requests whose callback the loop has yet to call
struct uv_write_s { WHISK_UV_REQ_FIELDS uv_stream_t *handle; uv_write_cb cb; int status; uv_write_t *next_done; };
struct uv_connect_s { WHISK_UV_REQ_FIELDS uv_stream_t *handle; uv_connect_cb cb; };
struct uv_shutdown_s { WHISK_UV_REQ_FIELDS uv_stream_t *handle; uv_shutdown_cb cb; uv_shutdown_t *next_done; };
struct uv_udp_send_s { WHISK_UV_REQ_FIELDS uv_udp_t *handle; uv_udp_send_cb cb; };
struct uv_getaddrinfo_s { WHISK_UV_REQ_FIELDS uv_loop_t *loop; };
struct uv_getnameinfo_s { WHISK_UV_REQ_FIELDS uv_loop_t *loop; };

typedef enum { UV_TTY_MODE_NORMAL = 0, UV_TTY_MODE_RAW, UV_TTY_MODE_IO, UV_TTY_MODE_RAW_VT } uv_tty_mode_t;
int uv_tty_init(uv_loop_t *loop, uv_tty_t *handle, uv_os_fd_t fd, int readable);
int uv_tty_set_mode(uv_tty_t *handle, uv_tty_mode_t mode);
int uv_tty_reset_mode(void);
int uv_tcp_init(uv_loop_t *loop, uv_tcp_t *handle);
int uv_tcp_open(uv_tcp_t *handle, uv_os_sock_t sock);
int uv_tcp_bind(uv_tcp_t *handle, const struct sockaddr *addr, unsigned int flags);
int uv_tcp_getsockname(const uv_tcp_t *handle, struct sockaddr *name, int *namelen);
int uv_tcp_getpeername(const uv_tcp_t *handle, struct sockaddr *name, int *namelen);
int uv_tcp_connect(uv_connect_t *req, uv_tcp_t *handle, const struct sockaddr *addr, uv_connect_cb cb);
int uv_udp_bind(uv_udp_t *handle, const struct sockaddr *addr, unsigned int flags);
int uv_udp_send(uv_udp_send_t *req, uv_udp_t *handle, const uv_buf_t bufs[], unsigned int nbufs,
                const struct sockaddr *addr, uv_udp_send_cb send_cb);
int uv_getaddrinfo(uv_loop_t *loop, uv_getaddrinfo_t *req, uv_getaddrinfo_cb getaddrinfo_cb,
                   const char *node, const char *service, const struct addrinfo *hints);
int uv_getnameinfo(uv_loop_t *loop, uv_getnameinfo_t *req, uv_getnameinfo_cb getnameinfo_cb,
                   const struct sockaddr *addr, int flags);

typedef struct uv_interface_address_s {
    char *name;
    char phys_addr[6];
    int is_internal;
    union { struct sockaddr_in address4; struct sockaddr_in6 address6; } address;
    union { struct sockaddr_in netmask4; struct sockaddr_in6 netmask6; } netmask;
} uv_interface_address_t;
int uv_interface_addresses(uv_interface_address_t **addresses, int *count);
void uv_free_interface_addresses(uv_interface_address_t *addresses, int count);

typedef enum {
    UV_IGNORE = 0x00, UV_CREATE_PIPE = 0x01, UV_INHERIT_FD = 0x02, UV_INHERIT_STREAM = 0x04,
    UV_READABLE_PIPE = 0x10, UV_WRITABLE_PIPE = 0x20, UV_NONBLOCK_PIPE = 0x40
} uv_stdio_flags;
typedef struct uv_stdio_container_s {
    uv_stdio_flags flags;
    union { uv_stream_t *stream; int fd; } data;
} uv_stdio_container_t;
typedef uid_t uv_uid_t;
typedef gid_t uv_gid_t;
typedef struct uv_process_options_s {
    uv_exit_cb exit_cb;
    const char *file;
    char **args;
    char **env;
    const char *cwd;
    unsigned int flags;
    int stdio_count;
    uv_stdio_container_t *stdio;
    uv_uid_t uid;
    uv_gid_t gid;
    char *cpumask;
    size_t cpumask_size;
} uv_process_options_t;
int uv_spawn(uv_loop_t *loop, uv_process_t *handle, const uv_process_options_t *options);
int uv_process_get_pid(const uv_process_t *handle);

// --- locks and threads ------------------------------------------------------------------
// One thread, so the synchronisation objects carry no state. They keep a nonzero size
// because Julia embeds them in structs and takes their address.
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
int uv_thread_join(uv_thread_t *tid);
uv_thread_t uv_thread_self(void);
int uv_thread_setaffinity(uv_thread_t *tid, char *cpumask, char *oldmask, size_t mask_size);
int uv_thread_getaffinity(uv_thread_t *tid, char *cpumask, size_t mask_size);
int uv_cpumask_size(void);

// --- queries -----------------------------------------------------------------------------
uint64_t uv_get_total_memory(void);
uint64_t uv_get_free_memory(void);
uint64_t uv_get_available_memory(void);
uint64_t uv_get_constrained_memory(void);
int uv_cwd(char *buffer, size_t *size);
int uv_chdir(const char *dir);
int uv_os_homedir(char *buffer, size_t *size);   // $HOME, else the root directory
int uv_os_tmpdir(char *buffer, size_t *size);    // $TMPDIR, else /tmp
char **uv_setup_args(int argc, char **argv);
int uv_exepath(char *buffer, size_t *size);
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

typedef struct uv_random_s uv_random_t;
typedef void (*uv_random_cb)(uv_random_t *req, int status, void *buf, size_t buflen);
int uv_random(uv_loop_t *loop, uv_random_t *req, void *buf, size_t buflen,
              unsigned flags, uv_random_cb cb);

#ifdef __cplusplus
}
#endif
#endif
