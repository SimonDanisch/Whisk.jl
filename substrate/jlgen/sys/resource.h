// <sys/resource.h> for wasm: adds the rlimit API wasi-libc lacks. src/whisk_posix.c
// answers RLIMIT_STACK with the size of the linked stack region (init.c derives the
// stack bounds from it) and reports every other limit as unsupported.
#ifndef WHISK_SYS_RESOURCE_H
#define WHISK_SYS_RESOURCE_H
#include_next <sys/resource.h>
typedef unsigned long long rlim_t;
struct rlimit { rlim_t rlim_cur; rlim_t rlim_max; };
#define RLIM_INFINITY (~0ULL)
#define RLIMIT_STACK 3
#define RLIMIT_NOFILE 7
int getrlimit(int resource, struct rlimit *rlim);
int setrlimit(int resource, const struct rlimit *rlim);
#endif
