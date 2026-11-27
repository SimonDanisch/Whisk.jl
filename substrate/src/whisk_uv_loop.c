// whisk_uv_loop.c — libuv's event loop for wasm: handles, timers, wake-ups.
//
// The structure follows libuv's (src/unix/core.c, src/timer.c, src/unix/async.c) so
// that Julia sees the behaviour it was written against: a handle is "active" while it
// can produce events, the loop is "alive" while a referenced handle is active, and one
// turn of uv_run runs due timers, looks at watched files, delivers finished requests,
// waits for events, and delivers close callbacks.
//
// What differs is the waiting. libuv blocks in the kernel (epoll). A wasm module cannot
// block: it hands control to the host (whisk_host_wait), which resumes it when a timer
// is due or the host called uv_async_send.
// Declarations: jlgen/uv.h.
#include <assert.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "uv.h"
#include "whisk_host.h"
#include "whisk_uv.h"

// handle flags, numbered as in libuv (jl_uv.c sets UV_HANDLE_CLOSED itself)
enum { HANDLE_CLOSING = 0x01, HANDLE_CLOSED = 0x02, HANDLE_ACTIVE = 0x04, HANDLE_REF = 0x08 };

// Base allocates handles and requests with the sizes of the host's libuv
#define FITS(type, host) _Static_assert(sizeof(type) <= WHISK_HOST_SIZEOF_##host, \
                                        #type " is larger than the host's libuv allocates")
FITS(uv_handle_t, UV_HANDLE); FITS(uv_timer_t, UV_TIMER); FITS(uv_async_t, UV_ASYNC);
FITS(uv_process_t, UV_PROCESS); FITS(uv_stream_t, UV_STREAM); FITS(uv_tcp_t, UV_TCP);
FITS(uv_pipe_t, UV_NAMED_PIPE); FITS(uv_tty_t, UV_TTY); FITS(uv_udp_t, UV_UDP);
FITS(uv_poll_t, UV_POLL); FITS(uv_req_t, UV_REQ); FITS(uv_fs_t, UV_FS);
FITS(uv_work_t, UV_WORK); FITS(uv_write_t, UV_WRITE); FITS(uv_connect_t, UV_CONNECT);
FITS(uv_shutdown_t, UV_SHUTDOWN); FITS(uv_udp_send_t, UV_UDP_SEND);
FITS(uv_getaddrinfo_t, UV_GETADDRINFO); FITS(uv_getnameinfo_t, UV_GETNAMEINFO);
FITS(uv_fs_event_t, UV_FS_EVENT);

// --- the loop ---------------------------------------------------------------------------
static uv_loop_t default_loop;
uv_loop_t *uv_default_loop(void) { return &default_loop; }
void uv_library_shutdown(void) {}
void uv_stop(uv_loop_t *loop) { loop->stop_flag = 1; }

uint64_t uv_hrtime(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}
void uv_update_time(uv_loop_t *loop) { loop->time = uv_hrtime() / 1000000u; }
uint64_t uv_now(const uv_loop_t *loop) { return loop->time; }

int uv_loop_alive(const uv_loop_t *loop)
{
    return loop->active_handles > 0 || loop->finished_work != NULL || loop->closing != NULL ||
           loop->finished_writes != NULL || loop->finished_shutdowns != NULL || loop->finished_fs != NULL;
}

// --- handles ------------------------------------------------------------------------------
// Used by every uv_*_init, including those of handle kinds that cannot work here.
void whisk_uv_handle_init(uv_loop_t *loop, uv_handle_t *handle, uv_handle_type type)
{
    handle->loop = loop;
    handle->type = type;
    handle->flags = HANDLE_REF;
    handle->close_cb = NULL;
    handle->next_closing = NULL;
    handle->previous_handle = NULL;
    handle->next_handle = loop->handles;
    if (loop->handles != NULL)
        loop->handles->previous_handle = handle;
    loop->handles = handle;
}

void whisk_uv_handle_start(uv_handle_t *handle)
{
    if (handle->flags & HANDLE_ACTIVE)
        return;
    handle->flags |= HANDLE_ACTIVE;
    if (handle->flags & HANDLE_REF)
        handle->loop->active_handles++;
}

void whisk_uv_handle_stop(uv_handle_t *handle)
{
    if (!(handle->flags & HANDLE_ACTIVE))
        return;
    handle->flags &= ~HANDLE_ACTIVE;
    if (handle->flags & HANDLE_REF)
        handle->loop->active_handles--;
}

void uv_ref(uv_handle_t *handle)
{
    if (handle->flags & HANDLE_REF)
        return;
    handle->flags |= HANDLE_REF;
    if (handle->flags & HANDLE_ACTIVE)
        handle->loop->active_handles++;
}

void uv_unref(uv_handle_t *handle)
{
    if (!(handle->flags & HANDLE_REF))
        return;
    handle->flags &= ~HANDLE_REF;
    if (handle->flags & HANDLE_ACTIVE)
        handle->loop->active_handles--;
}

int uv_has_ref(const uv_handle_t *handle) { return (handle->flags & HANDLE_REF) != 0; }
int uv_is_active(const uv_handle_t *handle) { return (handle->flags & HANDLE_ACTIVE) != 0; }
int uv_is_closing(const uv_handle_t *handle) { return (handle->flags & (HANDLE_CLOSING | HANDLE_CLOSED)) != 0; }
uv_handle_type uv_handle_get_type(const uv_handle_t *handle) { return handle->type; }
void *uv_handle_get_data(const uv_handle_t *handle) { return handle->data; }
void uv_handle_set_data(uv_handle_t *handle, void *data) { handle->data = data; }
// no handle wraps a file descriptor of the operating system
int uv_fileno(const uv_handle_t *handle, uv_os_fd_t *fd) { (void)handle; (void)fd; return UV_EBADF; }
// stdio is neither a terminal, a pipe nor a socket: Julia then uses plain file I/O
uv_handle_type uv_guess_handle(uv_os_fd_t file) { (void)file; return UV_FILE; }

void uv_walk(uv_loop_t *loop, uv_walk_cb walk_cb, void *arg)
{
    for (uv_handle_t *handle = loop->handles, *next; handle != NULL; handle = next) {
        next = handle->next_handle;      // the callback may close the handle
        walk_cb(handle, arg);
    }
}

void uv_close(uv_handle_t *handle, uv_close_cb close_cb)
{
    assert(!uv_is_closing(handle));
    uv_loop_t *loop = handle->loop;
    if (handle->type == UV_TIMER)
        uv_timer_stop((uv_timer_t*)handle);
    else if (handle->type == UV_NAMED_PIPE)
        whisk_uv_pipe_closing((uv_pipe_t*)handle);
    else if (handle->type == UV_FS_EVENT)
        uv_fs_event_stop((uv_fs_event_t*)handle);
    whisk_uv_handle_stop(handle);
    handle->flags |= HANDLE_CLOSING;
    handle->close_cb = close_cb;
    // the callback runs from the loop, never from inside uv_close
    handle->next_closing = loop->closing;
    loop->closing = handle;
}

static void run_closing_handles(uv_loop_t *loop)
{
    uv_handle_t *handle = loop->closing;
    loop->closing = NULL;
    while (handle != NULL) {
        uv_handle_t *next = handle->next_closing;
        handle->flags |= HANDLE_CLOSED;
        if (handle->previous_handle != NULL)
            handle->previous_handle->next_handle = handle->next_handle;
        else
            loop->handles = handle->next_handle;
        if (handle->next_handle != NULL)
            handle->next_handle->previous_handle = handle->previous_handle;
        if (handle->close_cb != NULL)
            handle->close_cb(handle);    // usually frees the handle
        handle = next;
    }
}

#define WHISK_UV_HANDLE_TYPES(XX)                                                           \
    XX(UV_ASYNC, "async", uv_async_t) XX(UV_NAMED_PIPE, "pipe", uv_pipe_t)                  \
    XX(UV_FS_EVENT, "fs_event", uv_fs_event_t)                                              \
    XX(UV_POLL, "poll", uv_poll_t) XX(UV_PROCESS, "process", uv_process_t)                  \
    XX(UV_STREAM, "stream", uv_stream_t) XX(UV_TCP, "tcp", uv_tcp_t)                        \
    XX(UV_TIMER, "timer", uv_timer_t) XX(UV_TTY, "tty", uv_tty_t) XX(UV_UDP, "udp", uv_udp_t) \
    XX(UV_HANDLE, "handle", uv_handle_t)

size_t uv_handle_size(uv_handle_type type)
{
    switch (type) {
#define XX(code, name, struct_type) case code: return sizeof(struct_type);
    WHISK_UV_HANDLE_TYPES(XX)
#undef XX
    default: return (size_t)-1;
    }
}

const char *uv_handle_type_name(uv_handle_type type)
{
    switch (type) {
#define XX(code, name, struct_type) case code: return name;
    WHISK_UV_HANDLE_TYPES(XX)
#undef XX
    case UV_FILE: return "file";
    default: return NULL;
    }
}

// --- timers -----------------------------------------------------------------------------
// loop->timers is ordered by due time, then by the order of uv_timer_start.
int uv_timer_init(uv_loop_t *loop, uv_timer_t *handle)
{
    whisk_uv_handle_init(loop, (uv_handle_t*)handle, UV_TIMER);
    handle->timer_cb = NULL;
    handle->timeout = handle->repeat = 0;
    handle->next_timer = NULL;
    return 0;
}

int uv_timer_start(uv_timer_t *handle, uv_timer_cb cb, uint64_t timeout, uint64_t repeat)
{
    if (uv_is_closing((uv_handle_t*)handle) || cb == NULL)
        return UV_EINVAL;
    uv_timer_stop(handle);
    uv_loop_t *loop = handle->loop;
    uint64_t due = loop->time + timeout;
    if (due < timeout)
        due = (uint64_t)-1;
    handle->timer_cb = cb;
    handle->timeout = due;
    handle->repeat = repeat;
    handle->start_id = loop->timer_counter++;
    uv_timer_t **link = &loop->timers;
    while (*link != NULL && ((*link)->timeout < due ||
                             ((*link)->timeout == due && (*link)->start_id < handle->start_id)))
        link = &(*link)->next_timer;
    handle->next_timer = *link;
    *link = handle;
    whisk_uv_handle_start((uv_handle_t*)handle);
    return 0;
}

int uv_timer_stop(uv_timer_t *handle)
{
    if (!uv_is_active((uv_handle_t*)handle))
        return 0;
    uv_timer_t **link = &handle->loop->timers;
    while (*link != handle)
        link = &(*link)->next_timer;
    *link = handle->next_timer;
    handle->next_timer = NULL;
    whisk_uv_handle_stop((uv_handle_t*)handle);
    return 0;
}

int uv_timer_again(uv_timer_t *handle)
{
    if (handle->timer_cb == NULL)
        return UV_EINVAL;
    if (handle->repeat != 0) {
        uv_timer_stop(handle);
        uv_timer_start(handle, handle->timer_cb, handle->repeat, handle->repeat);
    }
    return 0;
}

void uv_timer_set_repeat(uv_timer_t *handle, uint64_t repeat) { handle->repeat = repeat; }
uint64_t uv_timer_get_repeat(const uv_timer_t *handle) { return handle->repeat; }
uint64_t uv_timer_get_due_in(const uv_timer_t *handle)
{
    return handle->timeout > handle->loop->time ? handle->timeout - handle->loop->time : 0;
}

static void run_timers(uv_loop_t *loop)
{
    for (;;) {
        uv_timer_t *timer = loop->timers;
        if (timer == NULL || timer->timeout > loop->time)
            break;
        uv_timer_stop(timer);
        uv_timer_again(timer);
        timer->timer_cb(timer);
    }
}

// --- wake-ups ---------------------------------------------------------------------------
int uv_async_init(uv_loop_t *loop, uv_async_t *async, uv_async_cb async_cb)
{
    whisk_uv_handle_init(loop, (uv_handle_t*)async, UV_ASYNC);
    async->async_cb = async_cb;
    async->pending = 0;
    whisk_uv_handle_start((uv_handle_t*)async);
    return 0;
}

// May be called by the host while the module waits in whisk_host_wait, so it touches
// nothing but the two flags. The host ends the wait itself.
__attribute__((export_name("uv_async_send")))
int uv_async_send(uv_async_t *async)
{
    async->pending = 1;
    async->loop->async_pending = 1;
    return 0;
}

static void run_async(uv_loop_t *loop)
{
    int expected = 1;
    if (!atomic_compare_exchange_strong(&loop->async_pending, &expected, 0))
        return;
    for (uv_handle_t *handle = loop->handles, *next; handle != NULL; handle = next) {
        next = handle->next_handle;      // the callback may close the handle
        if (handle->type != UV_ASYNC || (handle->flags & HANDLE_CLOSING))
            continue;
        uv_async_t *async = (uv_async_t*)handle;
        expected = 1;
        if (atomic_compare_exchange_strong(&async->pending, &expected, 0) && async->async_cb != NULL)
            async->async_cb(async);
    }
}

// --- work -------------------------------------------------------------------------------
int uv_queue_work(uv_loop_t *loop, uv_work_t *req, uv_work_cb work_cb, uv_after_work_cb after_work_cb)
{
    if (work_cb == NULL)
        return UV_EINVAL;
    req->type = UV_WORK;
    req->loop = loop;
    req->work_cb = work_cb;
    req->after_work_cb = after_work_cb;
    work_cb(req);
    // completions are delivered in the order the work was queued
    req->next_finished = NULL;
    uv_work_t **link = &loop->finished_work;
    while (*link != NULL)
        link = &(*link)->next_finished;
    *link = req;
    return 0;
}

static void run_finished_work(uv_loop_t *loop)
{
    uv_work_t *req = loop->finished_work;
    loop->finished_work = NULL;
    while (req != NULL) {
        uv_work_t *next = req->next_finished;
        if (req->after_work_cb != NULL)
            req->after_work_cb(req, 0);  // usually frees the request
        req = next;
    }
}

// the work has already run when uv_queue_work returns
int uv_cancel(uv_req_t *req) { (void)req; return UV_EBUSY; }

// --- one turn of the loop ---------------------------------------------------------------
// A callback that is due now, whatever the time.
static int callbacks_pending(const uv_loop_t *loop)
{
    return loop->finished_work != NULL || whisk_uv_fs_pending(loop) || whisk_uv_streams_pending(loop);
}

// How long the loop may wait for events, in milliseconds: not at all while something is
// ready; otherwise until the next timer or the next look at the watched files,
// without limit (-1) if there is neither.
static double wait_timeout(const uv_loop_t *loop)
{
    if (loop->stop_flag != 0 || loop->active_handles == 0 || loop->closing != NULL ||
        loop->async_pending || callbacks_pending(loop))
        return 0;
    double files = whisk_uv_fs_events_timeout(loop);
    if (loop->timers == NULL)
        return files;
    double timer = loop->timers->timeout > loop->time ? (double)(loop->timers->timeout - loop->time) : 0;
    return files >= 0 && files < timer ? files : timer;
}

int uv_run(uv_loop_t *loop, uv_run_mode mode)
{
    int alive = uv_loop_alive(loop);
    if (!alive)
        uv_update_time(loop);
    while (alive && loop->stop_flag == 0) {
        uv_update_time(loop);
        run_timers(loop);
        whisk_uv_fs_events_run(loop);
        int can_wait = !callbacks_pending(loop);
        run_finished_work(loop);
        whisk_uv_fs_run(loop);
        whisk_uv_streams_run(loop);
        double timeout = 0;
        if ((mode == UV_RUN_ONCE && can_wait) || mode == UV_RUN_DEFAULT)
            timeout = wait_timeout(loop);
        if (timeout != 0)
            whisk_host_wait(timeout);
        run_async(loop);
        run_closing_handles(loop);
        if (mode == UV_RUN_ONCE) {
            // UV_RUN_ONCE promises progress: what the wait ran into happens now
            uv_update_time(loop);
            run_timers(loop);
            whisk_uv_fs_events_run(loop);
        }
        alive = uv_loop_alive(loop);
        if (mode == UV_RUN_ONCE || mode == UV_RUN_NOWAIT)
            break;
    }
    if (loop->stop_flag != 0)
        loop->stop_flag = 0;
    return alive;
}
