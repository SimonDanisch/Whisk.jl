// whisk_uv_pipe.c — libuv's streams for wasm: the pipe inside the process.
//
// A wasm module has no pipes to other processes, terminals or sockets. What Julia
// programs still use streams for within one process is capturing output: `Pipe()`,
// `redirect_stdout`, IOCapture and every notebook front end. A pipe here is a byte
// queue with a reading and a writing `uv_pipe_t`:
//
//   * `uv_write` appends to the queue and completes on the loop's next turn;
//   * a reading handle gets what is in the queue from the loop (`uv_read_start`), and
//     the end of the stream once the writing end is closed;
//   * `dup2(pipe end, 1 or 2)` sends what the runtime itself writes to stdout or
//     stderr into the pipe, which is what `redirect_stdout` asks for.
//
// The descriptors `uv_pipe` returns are numbers of this file, above the range of the
// operating system's (WASI's), and mean something to `uv_pipe_open` and `dup2` only.
// Declarations: jlgen/uv.h.
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "uv.h"
#include "whisk_uv.h"

typedef struct whisk_pipe_s {
    char *data;                 // bytes written and not yet read
    size_t length, capacity;
    uv_pipe_t *reader, *writer; // the handles opened on its ends
    int read_fd, write_fd;
    int writer_done;            // the writing end was shut down or closed: end of stream
    int reader_done;            // the reading end was closed: writes fail
    int eof_delivered;
    struct whisk_pipe_s *next;
} whisk_pipe_t;

#define FIRST_PIPE_DESCRIPTOR (1 << 20)
static whisk_pipe_t *pipes;
static int next_descriptor = FIRST_PIPE_DESCRIPTOR;
// what stdout (1) and stderr (2) were redirected to: a pipe, another descriptor of the
// operating system, or neither
static whisk_pipe_t *redirected_pipe[3];
static int redirected_fd[3] = { -1, -1, -1 };

static whisk_pipe_t *pipe_of(int descriptor)
{
    for (whisk_pipe_t *pipe = pipes; pipe != NULL; pipe = pipe->next) {
        if (pipe->read_fd == descriptor || pipe->write_fd == descriptor)
            return pipe;
    }
    return NULL;
}

static int append(whisk_pipe_t *pipe, const char *bytes, size_t n)
{
    if (pipe->length + n > pipe->capacity) {
        size_t capacity = pipe->capacity * 2 > pipe->length + n ? pipe->capacity * 2 : pipe->length + n;
        char *data = (char*)realloc(pipe->data, capacity);
        if (data == NULL)
            return UV_ENOMEM;
        pipe->data = data;
        pipe->capacity = capacity;
    }
    memcpy(pipe->data + pipe->length, bytes, n);
    pipe->length += n;
    return 0;
}

static void release(whisk_pipe_t *pipe)
{
    if (pipe->reader != NULL || pipe->writer != NULL || !pipe->reader_done || !pipe->writer_done)
        return;
    for (int fd = 1; fd <= 2; fd++) {
        if (redirected_pipe[fd] == pipe)
            return;                      // the runtime still writes into it
    }
    whisk_pipe_t **link = &pipes;
    while (*link != pipe)
        link = &(*link)->next;
    *link = pipe->next;
    free(pipe->data);
    free(pipe);
}

// --- making and opening -----------------------------------------------------------------
int uv_pipe(uv_file fds[2], int read_flags, int write_flags)
{
    (void)read_flags; (void)write_flags;   // every end is non-blocking: nothing ever blocks
    whisk_pipe_t *pipe = (whisk_pipe_t*)calloc(1, sizeof(whisk_pipe_t));
    if (pipe == NULL)
        return UV_ENOMEM;
    pipe->read_fd = fds[0] = next_descriptor++;
    pipe->write_fd = fds[1] = next_descriptor++;
    pipe->next = pipes;
    pipes = pipe;
    return 0;
}

int uv_pipe_init(uv_loop_t *loop, uv_pipe_t *handle, int ipc)
{
    (void)ipc;
    whisk_uv_handle_init(loop, (uv_handle_t*)handle, UV_NAMED_PIPE);
    handle->write_queue_size = 0;
    handle->shutdown_req = NULL;
    handle->io_watcher.fd = -1;
    handle->pipe = NULL;
    handle->alloc_cb = NULL;
    handle->read_cb = NULL;
    return 0;
}

int uv_pipe_open(uv_pipe_t *handle, uv_os_fd_t file)
{
    whisk_pipe_t *pipe = pipe_of(file);
    if (pipe == NULL)
        return UV_EBADF;                 // not a descriptor of uv_pipe
    if (file == pipe->read_fd) {
        if (pipe->reader != NULL)
            return UV_EBUSY;
        pipe->reader = handle;
    }
    else {
        if (pipe->writer != NULL)
            return UV_EBUSY;
        pipe->writer = handle;
    }
    handle->pipe = pipe;
    handle->io_watcher.fd = file;
    return 0;
}

static int is_reader(const uv_pipe_t *handle) { return handle->pipe != NULL && handle->pipe->reader == handle; }
static int is_writer(const uv_pipe_t *handle) { return handle->pipe != NULL && handle->pipe->writer == handle; }

int uv_is_readable(const uv_stream_t *handle)
{
    return handle->type == UV_NAMED_PIPE && is_reader((const uv_pipe_t*)handle);
}

int uv_is_writable(const uv_stream_t *handle)
{
    return handle->type == UV_NAMED_PIPE && is_writer((const uv_pipe_t*)handle) &&
           !((const uv_pipe_t*)handle)->pipe->writer_done;
}

// --- reading and writing ------------------------------------------------------------------
int uv_read_start(uv_stream_t *stream, uv_alloc_cb alloc_cb, uv_read_cb read_cb)
{
    uv_pipe_t *handle = (uv_pipe_t*)stream;
    if (stream->type != UV_NAMED_PIPE || !is_reader(handle))
        return UV_ENOTCONN;
    if (uv_is_closing((uv_handle_t*)stream) || alloc_cb == NULL || read_cb == NULL)
        return UV_EINVAL;
    handle->alloc_cb = alloc_cb;
    handle->read_cb = read_cb;
    whisk_uv_handle_start((uv_handle_t*)handle);
    return 0;
}

int uv_read_stop(uv_stream_t *stream)
{
    if (stream->type != UV_NAMED_PIPE)
        return 0;
    uv_pipe_t *handle = (uv_pipe_t*)stream;
    handle->alloc_cb = NULL;
    handle->read_cb = NULL;
    whisk_uv_handle_stop((uv_handle_t*)handle);
    return 0;
}

int uv_write(uv_write_t *req, uv_stream_t *handle, const uv_buf_t bufs[], unsigned int nbufs, uv_write_cb cb)
{
    if (handle->type != UV_NAMED_PIPE)
        return UV_ENOSYS;                // there is no other kind of stream
    uv_pipe_t *end = (uv_pipe_t*)handle;
    if (!is_writer(end) || end->pipe->writer_done)
        return UV_EBADF;
    if (end->pipe->reader_done)
        return UV_EPIPE;
    for (unsigned int i = 0; i < nbufs; i++) {
        int err = append(end->pipe, bufs[i].base, bufs[i].len);
        if (err != 0)
            return err;
    }
    // done already; libuv reports that from the loop, never from inside uv_write
    req->type = UV_WRITE;
    req->handle = handle;
    req->cb = cb;
    req->status = 0;
    req->next_done = NULL;
    uv_write_t **link = &handle->loop->finished_writes;
    while (*link != NULL)
        link = &(*link)->next_done;
    *link = req;
    return 0;
}

int uv_shutdown(uv_shutdown_t *req, uv_stream_t *handle, uv_shutdown_cb cb)
{
    uv_pipe_t *end = (uv_pipe_t*)handle;
    if (handle->type != UV_NAMED_PIPE || !is_writer(end) || end->pipe->writer_done)
        return UV_ENOTCONN;
    end->pipe->writer_done = 1;
    req->type = UV_SHUTDOWN;
    req->handle = handle;
    req->cb = cb;
    req->next_done = handle->loop->finished_shutdowns;
    handle->loop->finished_shutdowns = req;
    return 0;
}

// --- the loop's part (whisk_uv_loop.c) ------------------------------------------------------
// Whether a reading handle has something to be told.
static int deliverable(const whisk_pipe_t *pipe)
{
    return pipe->reader != NULL && pipe->reader->read_cb != NULL &&
           (pipe->length > 0 || (pipe->writer_done && !pipe->eof_delivered));
}

int whisk_uv_streams_pending(const uv_loop_t *loop)
{
    if (loop->finished_writes != NULL || loop->finished_shutdowns != NULL)
        return 1;
    for (const whisk_pipe_t *pipe = pipes; pipe != NULL; pipe = pipe->next) {
        if (deliverable(pipe))
            return 1;
    }
    return 0;
}

void whisk_uv_streams_run(uv_loop_t *loop)
{
    uv_write_t *write = loop->finished_writes;
    loop->finished_writes = NULL;
    while (write != NULL) {
        uv_write_t *next = write->next_done;
        if (write->cb != NULL)
            write->cb(write, write->status);     // usually frees the request
        write = next;
    }
    uv_shutdown_t *shutdown = loop->finished_shutdowns;
    loop->finished_shutdowns = NULL;
    while (shutdown != NULL) {
        uv_shutdown_t *next = shutdown->next_done;
        if (shutdown->cb != NULL)
            shutdown->cb(shutdown, 0);
        shutdown = next;
    }
    // a callback may close handles and with them pipes: start over after each one
    for (int again = 1; again;) {
        again = 0;
        for (whisk_pipe_t *pipe = pipes; pipe != NULL; pipe = pipe->next) {
            if (!deliverable(pipe))
                continue;
            uv_pipe_t *reader = pipe->reader;
            uv_buf_t buffer = { NULL, 0 };
            reader->alloc_cb((uv_handle_t*)reader, pipe->length > 0 ? pipe->length : 65536, &buffer);
            if (buffer.base == NULL || buffer.len == 0) {
                reader->read_cb((uv_stream_t*)reader, UV_ENOBUFS, &buffer);
            }
            else if (pipe->length > 0) {
                size_t n = pipe->length < buffer.len ? pipe->length : buffer.len;
                memcpy(buffer.base, pipe->data, n);
                memmove(pipe->data, pipe->data + n, pipe->length - n);
                pipe->length -= n;
                reader->read_cb((uv_stream_t*)reader, (ssize_t)n, &buffer);
            }
            else {
                pipe->eof_delivered = 1;
                reader->read_cb((uv_stream_t*)reader, UV_EOF, &buffer);
            }
            again = 1;
            break;
        }
    }
}

// uv_close of a pipe handle: its end of the pipe is gone.
void whisk_uv_pipe_closing(uv_pipe_t *handle)
{
    whisk_pipe_t *pipe = handle->pipe;
    handle->alloc_cb = NULL;
    handle->read_cb = NULL;
    if (pipe == NULL)
        return;
    if (pipe->reader == handle) {
        pipe->reader = NULL;
        pipe->reader_done = 1;
    }
    else {
        pipe->writer = NULL;
        pipe->writer_done = 1;
    }
    handle->pipe = NULL;
    release(pipe);
}

// --- redirecting stdout and stderr -----------------------------------------------------------
// POSIX dup2, for the two cases that mean something here: the standard streams 1 and 2
// made to refer to a pipe's writing end, or to another open file.
int dup2(int oldfd, int newfd)
{
    if (newfd != STDOUT_FILENO && newfd != STDERR_FILENO) {
        errno = ENOSYS;                  // WASI cannot duplicate descriptors
        return -1;
    }
    whisk_pipe_t *pipe = pipe_of(oldfd);
    if (pipe != NULL && oldfd != pipe->write_fd) {
        errno = EBADF;
        return -1;
    }
    whisk_pipe_t *previous = redirected_pipe[newfd];
    redirected_pipe[newfd] = pipe;
    redirected_fd[newfd] = pipe == NULL && oldfd != newfd ? oldfd : -1;
    if (previous != NULL && previous != pipe)
        release(previous);
    return newfd;
}

// Where a write to the descriptor `fd` goes: returns 1 if it went into a pipe, else 0
// with `*fd` set to the descriptor to write to.
int whisk_uv_redirected_write(int *fd, const char *bytes, size_t n)
{
    if (*fd != STDOUT_FILENO && *fd != STDERR_FILENO)
        return 0;
    if (redirected_pipe[*fd] != NULL) {
        append(redirected_pipe[*fd], bytes, n);
        return 1;
    }
    if (redirected_fd[*fd] >= 0)
        *fd = redirected_fd[*fd];
    return 0;
}
