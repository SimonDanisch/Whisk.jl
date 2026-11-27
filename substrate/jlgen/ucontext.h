// <ucontext.h> for wasm: WASI has none. Julia's task switching (task.c, the
// JL_HAVE_UCONTEXT implementation) is written against this POSIX API; the wasm
// platform layer (src/whisk_fiber.c) implements it.
#ifndef WHISK_UCONTEXT_H
#define WHISK_UCONTEXT_H
#include <stddef.h>
#include <stdint.h>
#include <setjmp.h>

typedef struct {
    void *ss_sp;
    int ss_flags;
    size_t ss_size;
} stack_t;
#define SS_DISABLE 2

// A context is either a function to start on the stack `uc_stack` (after makecontext)
// or an execution suspended in swapcontext.
typedef struct ucontext_s {
    struct ucontext_s *uc_link;
    stack_t uc_stack;
    jmp_buf uc_mcontext;            // named by stackwalk.c; never read on wasm
    void (*whisk_entry)(void);      // the function to start, or NULL
    uint64_t whisk_execution;       // the host's name of the suspended wasm stack
    void *whisk_stack_pointer;      // the stack pointer in linear memory to continue with
} ucontext_t;

int getcontext(ucontext_t *ucp);
int setcontext(const ucontext_t *ucp);
void makecontext(ucontext_t *ucp, void (*func)(void), int argc, ...);
int swapcontext(ucontext_t *oucp, const ucontext_t *ucp);

// alternate signal stacks do not exist on wasm; threading.c only tears one down if
// one was installed, which never happens here
int sigaltstack(const stack_t *ss, stack_t *old_ss);
#endif
