// POSIX's signal-aware jumps for a platform without signals: with nothing to save or
// restore in the signal mask, sigsetjmp/siglongjmp are setjmp/longjmp. They have to be
// macros: the WebAssembly backend implements setjmp by rewriting calls of the function
// with exactly that name.
#ifndef WHISK_SETJMP_H
#define WHISK_SETJMP_H
#include_next <setjmp.h>
typedef jmp_buf sigjmp_buf;
#define sigsetjmp(buffer, savemask) setjmp(buffer)
#define siglongjmp(buffer, value) longjmp(buffer, value)
#endif
