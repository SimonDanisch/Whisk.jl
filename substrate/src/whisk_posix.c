// whisk_posix.c — POSIX calls the Julia runtime makes that WASI has no equivalent of.
// Each one reports the honest answer for a wasm module ("not supported", "none").
// Declarations: the stand-in headers in jlgen/ (stdlib.h, dlfcn.h, signal.h) and
// include/ (sys/resource.h).
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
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
int sigaltstack(const stack_t *ss, stack_t *old_ss) { (void)ss; (void)old_ss; errno = ENOSYS; return -1; }

// --- memory mapping ---------------------------------------------------------------
// Julia's GC takes its heap from anonymous mmap (64 MB blocks, expecting untouched
// pages to cost nothing) and so do task stacks. On wasm the only source of memory is
// growing the linear memory, which hands out zero-filled 64 KiB pages that the engine
// commits lazily: the same contract. Memory cannot be returned to the host, so
// unmapped regions are kept and handed out again.
//
// A file has no pages to share with the linear memory, so mapping one copies it. That
// is exact for what Mmap.mmap is mostly used for, reading a file as an array. A mapping
// whose writes have to reach the file is refused.
#define WASM_PAGE 65536u
typedef struct region { size_t pages; struct region *next; } region_t;
static region_t *free_regions;

static void *map_pages(size_t len)
{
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

void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    (void)addr;
    if ((flags & MAP_FIXED) || len == 0) {
        errno = ENOTSUP;
        return MAP_FAILED;
    }
    if (flags & MAP_ANONYMOUS)
        return map_pages(len);
    if ((flags & MAP_SHARED) && (prot & PROT_WRITE)) {
        errno = ENOTSUP;
        return MAP_FAILED;
    }
    char *memory = map_pages(len);
    if (memory == MAP_FAILED)
        return MAP_FAILED;
    // bytes past the end of the file stay zero, as in the last page of a real mapping
    size_t copied = 0;
    while (copied < len) {
        ssize_t n = pread(fd, memory + copied, len - copied, offset + (off_t)copied);
        if (n < 0) {
            int error = errno;
            munmap(memory, len);
            errno = error;
            return MAP_FAILED;
        }
        if (n == 0)
            break;
        copied += (size_t)n;
    }
    return memory;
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
int sigfillset(sigset_t *set) { *set = ~(sigset_t)0; return 0; }
int sigaddset(sigset_t *set, int signum) { (void)set; (void)signum; return 0; }
int pthread_sigmask(int how, const sigset_t *set, sigset_t *oldset)
{
    (void)how; (void)set;
    if (oldset)
        *oldset = 0;
    return 0;
}

// --- mutexes ----------------------------------------------------------------------------
// The C library's mutex for one thread takes a recursive mutex for a normal one (its
// test of the type lacks a pair of parentheses: `type & 3 != RECURSIVE`), so locking one
// a second time fails, which C++'s std::recursive_mutex answers by ending the program.
// Its definitions are weak; these, with the test as it was meant, take their place.
// (The fields are musl's: the type in the first word, the count in the sixth.)
static int mutex_is_recursive(const pthread_mutex_t *mutex) { return (mutex->__u.__i[0] & 3) == PTHREAD_MUTEX_RECURSIVE; }
int pthread_mutex_lock(pthread_mutex_t *mutex)
{
    int *count = &mutex->__u.__i[5];
    if (!mutex_is_recursive(mutex)) {
        if (*count)
            return EDEADLK;
        *count = 1;
        return 0;
    }
    if ((unsigned)*count >= INT_MAX)
        return EAGAIN;
    (*count)++;
    return 0;
}
int pthread_mutex_trylock(pthread_mutex_t *mutex)
{
    int result = pthread_mutex_lock(mutex);
    return result == EDEADLK ? EBUSY : result;
}

int whisk_fcntl_dupfd(int fd) { return fd; }       // see jlgen/fcntl.h
unsigned getuid(void) { return 0; }
unsigned geteuid(void) { return 0; }
// one statically linked module: no loaded objects to enumerate
int dl_iterate_phdr(int (*callback)(struct dl_phdr_info*, size_t, void*), void *data) { (void)callback; (void)data; return 0; }
// Every library is the module, so every handle has the same link map: the module under
// the path of the library Julia itself is natively, in the module's file system
// (Libdl.dlpath, which the JLL packages of the standard library call when they are
// loaded: a path lets them finish, and they take the directory of it).
int dlinfo(void *handle, int request, void *info)
{
    static struct link_map module = { 0, "/julia/lib/julia/libjulia-internal.so" };
    (void)handle;
    if (request != RTLD_DI_LINKMAP)
        return -1;
    *(struct link_map**)info = &module;
    return 0;
}
// A module is not a host on a network; it answers to the conventional name.
int gethostname(char *name, size_t length)
{
    static const char host[] = "localhost";
    if (length < sizeof(host)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(name, host, sizeof(host));
    return 0;
}

// BSD's futimes, which Base calls directly (`touch`); the libc has POSIX's futimens.
// NULL means "now" for both.
int futimes(int fd, const struct timeval times[2])
{
    if (times == NULL)
        return futimens(fd, NULL);
    struct timespec converted[2] = {
        { times[0].tv_sec, times[0].tv_usec * 1000 },
        { times[1].tv_sec, times[1].tv_usec * 1000 },
    };
    return futimens(fd, converted);
}
