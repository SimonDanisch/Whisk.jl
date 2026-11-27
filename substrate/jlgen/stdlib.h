// <stdlib.h> for wasm: adds mkstemp, which wasi-libc lacks (support/ios.c ios_mkstemp;
// src/wasm_posix.c fails it with ENOSYS).
#ifndef WHISK_STDLIB_H
#define WHISK_STDLIB_H
#include_next <stdlib.h>
int mkstemp(char *tmpl);
#endif
