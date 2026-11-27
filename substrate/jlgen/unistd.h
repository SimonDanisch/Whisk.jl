// <unistd.h> for wasm: adds what WASI has no notion of. dup2: descriptors cannot be
// duplicated (fails with ENOSYS; init.c names it on a path for stdio of unknown kind,
// which does not occur here). getuid/geteuid: there are no users; the module runs as
// user 0.
#ifndef WHISK_UNISTD_H
#define WHISK_UNISTD_H
#include_next <unistd.h>
int dup2(int oldfd, int newfd);
unsigned getuid(void);
unsigned geteuid(void);
#endif
