// whisk_uv.h — shared between the files of the wasm libuv (src/whisk_uv*.c).
#ifndef WHISK_UV_INTERNAL_H
#define WHISK_UV_INTERNAL_H
#include "uv.h"

// Make `handle` a handle of `loop`: inactive, referenced, listed by uv_walk.
void whisk_uv_handle_init(uv_loop_t *loop, uv_handle_t *handle, uv_handle_type type);
// A handle is active while it can produce events; active referenced handles keep the
// loop alive.
void whisk_uv_handle_start(uv_handle_t *handle);
void whisk_uv_handle_stop(uv_handle_t *handle);

// Streams (whisk_uv_pipe.c), as the loop sees them: whether a callback is due, and
// calling those that are.
int whisk_uv_streams_pending(const uv_loop_t *loop);
void whisk_uv_streams_run(uv_loop_t *loop);
void whisk_uv_pipe_closing(uv_pipe_t *handle);
// A write to stdout or stderr that was redirected (dup2): returns 1 if the bytes went
// into a pipe, else 0 with `*fd` set to the descriptor to write them to.
int whisk_uv_redirected_write(int *fd, const char *bytes, size_t n);

#endif
