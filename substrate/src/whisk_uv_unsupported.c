// whisk_uv_unsupported.c — the part of libuv a wasm module has no counterpart for:
// terminals, pipes, sockets, name resolution and child processes.
//
// Julia's stdio setup (init.c) and jl_uv.c name these functions, so they exist. Each
// reports UV_ENOSYS and leaves no handle behind, with one exception noted at uv_spawn.
// libuv functions that only Base calls (`ccall(:uv_listen, ...)`) are not defined at
// all: such a call fails with an error naming the function.
// Declarations: jlgen/uv.h.
#include "uv.h"
#include "whisk_uv.h"

int uv_tty_init(uv_loop_t *loop, uv_tty_t *handle, uv_os_fd_t fd, int readable) { (void)loop; (void)handle; (void)fd; (void)readable; return UV_ENOSYS; }
int uv_tty_set_mode(uv_tty_t *handle, uv_tty_mode_t mode) { (void)handle; (void)mode; return UV_ENOSYS; }
int uv_tty_reset_mode(void) { return 0; }    // no terminal mode was ever changed
int uv_pipe_init(uv_loop_t *loop, uv_pipe_t *handle, int ipc) { (void)loop; (void)handle; (void)ipc; return UV_ENOSYS; }
int uv_pipe_open(uv_pipe_t *handle, uv_os_fd_t file) { (void)handle; (void)file; return UV_ENOSYS; }
int uv_tcp_init(uv_loop_t *loop, uv_tcp_t *handle) { (void)loop; (void)handle; return UV_ENOSYS; }
int uv_tcp_open(uv_tcp_t *handle, uv_os_sock_t sock) { (void)handle; (void)sock; return UV_ENOSYS; }
int uv_tcp_bind(uv_tcp_t *handle, const struct sockaddr *addr, unsigned int flags) { (void)handle; (void)addr; (void)flags; return UV_ENOSYS; }
int uv_tcp_getsockname(const uv_tcp_t *handle, struct sockaddr *name, int *namelen) { (void)handle; (void)name; (void)namelen; return UV_ENOSYS; }
int uv_tcp_getpeername(const uv_tcp_t *handle, struct sockaddr *name, int *namelen) { (void)handle; (void)name; (void)namelen; return UV_ENOSYS; }
int uv_tcp_connect(uv_connect_t *req, uv_tcp_t *handle, const struct sockaddr *addr, uv_connect_cb cb) { (void)req; (void)handle; (void)addr; (void)cb; return UV_ENOSYS; }
int uv_udp_bind(uv_udp_t *handle, const struct sockaddr *addr, unsigned int flags) { (void)handle; (void)addr; (void)flags; return UV_ENOSYS; }
int uv_udp_send(uv_udp_send_t *req, uv_udp_t *handle, const uv_buf_t bufs[], unsigned int nbufs,
                const struct sockaddr *addr, uv_udp_send_cb send_cb)
{
    (void)req; (void)handle; (void)bufs; (void)nbufs; (void)addr; (void)send_cb;
    return UV_ENOSYS;
}
int uv_write(uv_write_t *req, uv_stream_t *handle, const uv_buf_t bufs[], unsigned int nbufs, uv_write_cb cb)
{
    (void)req; (void)handle; (void)bufs; (void)nbufs; (void)cb;
    return UV_ENOSYS;
}
int uv_is_readable(const uv_stream_t *handle) { (void)handle; return 0; }
int uv_is_writable(const uv_stream_t *handle) { (void)handle; return 0; }
int uv_getaddrinfo(uv_loop_t *loop, uv_getaddrinfo_t *req, uv_getaddrinfo_cb getaddrinfo_cb,
                   const char *node, const char *service, const struct addrinfo *hints)
{
    (void)loop; (void)req; (void)getaddrinfo_cb; (void)node; (void)service; (void)hints;
    return UV_ENOSYS;
}
int uv_getnameinfo(uv_loop_t *loop, uv_getnameinfo_t *req, uv_getnameinfo_cb getnameinfo_cb,
                   const struct sockaddr *addr, int flags)
{
    (void)loop; (void)req; (void)getnameinfo_cb; (void)addr; (void)flags;
    return UV_ENOSYS;
}
// there are no network interfaces to list
int uv_interface_addresses(uv_interface_address_t **addresses, int *count) { *addresses = NULL; *count = 0; return 0; }
void uv_free_interface_addresses(uv_interface_address_t *addresses, int count) { (void)addresses; (void)count; }

// libuv initializes the process handle before it tries to start the process, and its
// callers close the handle when that fails (Base's `_spawn_primitive` does). So this is
// the one function here that leaves a handle behind: an inactive one, to be closed.
int uv_spawn(uv_loop_t *loop, uv_process_t *handle, const uv_process_options_t *options)
{
    whisk_uv_handle_init(loop, (uv_handle_t*)handle, UV_PROCESS);
    handle->exit_cb = options->exit_cb;
    handle->pid = 0;
    return UV_ENOSYS;
}
int uv_process_get_pid(const uv_process_t *handle) { return handle->pid; }
