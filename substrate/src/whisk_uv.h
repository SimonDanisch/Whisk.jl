// whisk_uv.h — shared between the files of the wasm libuv (src/whisk_uv*.c).
#ifndef WHISK_UV_INTERNAL_H
#define WHISK_UV_INTERNAL_H
#include "uv.h"

// Make `handle` a handle of `loop`: inactive, referenced, listed by uv_walk.
void whisk_uv_handle_init(uv_loop_t *loop, uv_handle_t *handle, uv_handle_type type);

#endif
