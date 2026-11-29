// <sys/resource.h> for wasm: adds the rlimit API wasi-libc lacks. src/whisk_posix.c
// answers RLIMIT_STACK with the size of the linked stack region (init.c derives the
// stack bounds from it) and reports every other limit as unsupported.
//
// In a directory of its own, apart from the other stand-ins (jlgen/): the build of LLVM
// needs this one too, and jlgen/ also stands in for headers of LLVM itself.
#ifndef WHISK_SYS_RESOURCE_H
#define WHISK_SYS_RESOURCE_H
#include_next <sys/resource.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef unsigned long long rlim_t;
struct rlimit { rlim_t rlim_cur; rlim_t rlim_max; };
#define RLIM_INFINITY (~0ULL)
// (the numbers of Linux)
#define RLIMIT_DATA 2
#define RLIMIT_STACK 3
#define RLIMIT_CORE 4
#define RLIMIT_NOFILE 7
int getrlimit(int resource, struct rlimit *rlim);
int setrlimit(int resource, const struct rlimit *rlim);
#ifdef __cplusplus
}
#endif
#endif
