// whisk_posix.c — POSIX calls the Julia runtime makes that WASI has no equivalent of.
// Each one reports the honest answer for a wasm module ("not supported", "none").
// Declarations: the stand-in headers in jlgen/ (stdlib.h, dlfcn.h, sys/resource.h,
// ucontext.h).
#include <errno.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <ucontext.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <link.h>

int mkstemp(char *tmpl) { (void)tmpl; errno = ENOSYS; return -1; }
// The linker lays the stack out between these two symbols (wasm-ld; size set with
// `-z stack-size`).
extern char __stack_low, __stack_high;
int getrlimit(int resource, struct rlimit *rlim)
{
    if (resource == RLIMIT_STACK) {
        rlim->rlim_cur = rlim->rlim_max = (rlim_t)(&__stack_high - &__stack_low);
        return 0;
    }
    errno = ENOSYS;
    return -1;
}
int setrlimit(int resource, const struct rlimit *rlim) { (void)resource; (void)rlim; errno = ENOSYS; return -1; }
int dladdr(const void *addr, Dl_info *info) { (void)addr; (void)info; return 0; }
// wasi-libc declares the dynamic loader's functions but has none: there is nothing to
// open, and no symbol can be found by name.
void *dlopen(const char *file, int mode) { (void)file; (void)mode; return NULL; }
int dlclose(void *handle) { (void)handle; return 0; }
void *dlsym(void *restrict handle, const char *restrict name) { (void)handle; (void)name; return NULL; }
char *dlerror(void) { return "a wasm module cannot load libraries at run time"; }
int sigaltstack(const stack_t *ss, stack_t *old_ss) { (void)ss; (void)old_ss; errno = ENOSYS; return -1; }

// --- memory mapping ---------------------------------------------------------------
// Julia's GC takes its heap from anonymous mmap (64 MB blocks, expecting untouched
// pages to cost nothing) and so do task stacks. On wasm the only source of memory is
// growing the linear memory, which hands out zero-filled 64 KiB pages that the engine
// commits lazily: the same contract. Memory cannot be returned to the host, so
// unmapped regions are kept and handed out again.
#define WASM_PAGE 65536u
typedef struct region { size_t pages; struct region *next; } region_t;
static region_t *free_regions;

void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    (void)addr; (void)prot; (void)offset;
    if (!(flags & MAP_ANONYMOUS) || (flags & MAP_FIXED) || fd != -1 || len == 0) {
        errno = ENOTSUP;                 // files cannot be mapped
        return MAP_FAILED;
    }
    size_t pages = (len + WASM_PAGE - 1) / WASM_PAGE;
    for (region_t **link = &free_regions; *link != NULL; link = &(*link)->next) {
        region_t *region = *link;
        if (region->pages == pages) {
            *link = region->next;
            memset(region, 0, pages * (size_t)WASM_PAGE);
            return region;
        }
    }
    size_t old_pages = __builtin_wasm_memory_grow(0, pages);
    if (old_pages == (size_t)-1) {
        errno = ENOMEM;
        return MAP_FAILED;
    }
    return (void*)(old_pages * (size_t)WASM_PAGE);
}
int munmap(void *addr, size_t len)
{
    size_t pages = (len + WASM_PAGE - 1) / WASM_PAGE;
    if (((uintptr_t)addr % WASM_PAGE) != 0 || pages == 0) {
        errno = EINVAL;
        return -1;
    }
    region_t *region = (region_t*)addr;
    region->pages = pages;
    region->next = free_regions;
    free_regions = region;
    return 0;
}
// no page protection and no way to release individual pages on wasm
int mprotect(void *addr, size_t len, int prot) { (void)addr; (void)len; (void)prot; return 0; }
int madvise(void *addr, size_t len, int advice) { (void)addr; (void)len; (void)advice; return 0; }

// no asynchronous signals: masks are accepted and have no effect
int sigemptyset(sigset_t *set) { *set = 0; return 0; }
int sigaddset(sigset_t *set, int signum) { (void)set; (void)signum; return 0; }
int pthread_sigmask(int how, const sigset_t *set, sigset_t *oldset)
{
    (void)how; (void)set;
    if (oldset)
        *oldset = 0;
    return 0;
}
int whisk_fcntl_dupfd(int fd) { return fd; }       // see jlgen/fcntl.h
unsigned getuid(void) { return 0; }
unsigned geteuid(void) { return 0; }
// one statically linked module: no loaded objects to enumerate or query
int dl_iterate_phdr(int (*callback)(struct dl_phdr_info*, size_t, void*), void *data) { (void)callback; (void)data; return 0; }
int dlinfo(void *handle, int request, void *info) { (void)handle; (void)request; (void)info; return -1; }
int dup2(int oldfd, int newfd) { (void)oldfd; (void)newfd; errno = ENOSYS; return -1; }

// --- task switching ---------------------------------------------------------------
// Julia switches tasks through the ucontext API (task.c, JL_HAVE_UCONTEXT). Running a
// second stack needs wasm stack switching, which this build does not use yet: a task
// can be created, but switching to it stops the program with a clear message instead
// of corrupting the one stack there is.
static _Noreturn void no_task_switch(void)
{
    fputs("fatal: switching Julia tasks is not supported in this wasm runtime yet "
          "(no second stack). Code using @async/Threads.@spawn/Channel/yield cannot run.\n", stderr);
    abort();
}
int getcontext(ucontext_t *ucp) { ucp->whisk_fiber = NULL; return 0; }
void makecontext(ucontext_t *ucp, void (*func)(void), int argc, ...) { (void)argc; ucp->whisk_fiber = (void*)func; }
int setcontext(const ucontext_t *ucp) { (void)ucp; no_task_switch(); }
int swapcontext(ucontext_t *oucp, const ucontext_t *ucp) { (void)oucp; (void)ucp; no_task_switch(); }
