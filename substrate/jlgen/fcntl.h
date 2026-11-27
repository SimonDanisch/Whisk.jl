// <fcntl.h> for wasm: WASI cannot duplicate a file descriptor. Julia duplicates the
// stdio descriptors at init (init.c uv_dup) only so that redirecting stdio later
// cannot close them under libuv; nothing can redirect them here, so "duplicating"
// hands back the descriptor itself. Every other fcntl command is wasi-libc's.
#ifndef WHISK_FCNTL_H
#define WHISK_FCNTL_H
#include_next <fcntl.h>
#ifndef F_DUPFD_CLOEXEC
#define F_DUPFD_CLOEXEC 1030
#endif
int whisk_fcntl_dupfd(int fd);
#define fcntl(fd, cmd, ...) \
    ((cmd) == F_DUPFD_CLOEXEC ? whisk_fcntl_dupfd(fd) : (fcntl)((fd), (cmd), ##__VA_ARGS__))
#endif
