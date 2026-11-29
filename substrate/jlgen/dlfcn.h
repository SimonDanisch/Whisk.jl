// <dlfcn.h> for wasm: adds dladdr, which wasi-libc lacks (staticdata.c asks for the
// load address of a shared-library image; src/whisk_posix.c reports "not found").
#ifndef WHISK_DLFCN_H
#define WHISK_DLFCN_H
#include_next <dlfcn.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct {
    const char *dli_fname;
    void *dli_fbase;
    const char *dli_sname;
    void *dli_saddr;
} Dl_info;
int dladdr(const void *addr, Dl_info *info);
#ifdef __cplusplus
}
#endif
#endif
