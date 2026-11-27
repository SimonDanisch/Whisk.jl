// whisk_fiber.c — <ucontext.h> for wasm: switching between Julia tasks.
//
// A Julia task is an execution with a stack of its own. On wasm that stack has two
// parts:
//
//   * the C stack in linear memory, holding everything whose address is taken (among
//     it Julia's GC frames). Julia allocates it per task, and switching it means
//     setting the `__stack_pointer` global (whisk_stack.s).
//   * the wasm stack proper (return addresses, locals), which belongs to the engine.
//     Code in the module cannot reach it; only the host can suspend one execution and
//     continue another (JavaScript Promise Integration, see js/whisk.mjs).
//
// swapcontext therefore saves and restores the stack pointer itself and asks the host
// for the rest (whisk_host_switch).
// Declarations: jlgen/ucontext.h.
#include <stdint.h>
#include <ucontext.h>
#include "whisk_host.h"

void *whisk_get_stack_pointer(void);
void whisk_set_stack_pointer(void *stack_pointer);

// names of suspended executions; 0 means "none"
static uint64_t executions;

int getcontext(ucontext_t *ucp)
{
    ucp->whisk_entry = NULL;
    ucp->whisk_execution = 0;
    ucp->whisk_stack_pointer = NULL;
    return 0;
}

// Julia passes no arguments to the function (argc == 0).
void makecontext(ucontext_t *ucp, void (*func)(void), int argc, ...)
{
    (void)argc;
    ucp->whisk_entry = func;
    // the stack grows down from the end of the buffer, 16-byte aligned
    ucp->whisk_stack_pointer =
        (void*)(((uintptr_t)ucp->uc_stack.ss_sp + ucp->uc_stack.ss_size) & ~(uintptr_t)15);
}

// The first function of a new execution, called by the host.
__attribute__((export_name("whisk_fiber_start")))
void whisk_fiber_start(void (*entry)(void), void *stack_pointer)
{
    whisk_set_stack_pointer(stack_pointer);
    entry();
    // a task's function ends by switching away for good (setcontext)
    __builtin_trap();
}

int swapcontext(ucontext_t *oucp, const ucontext_t *ucp)
{
    void *stack_pointer = whisk_get_stack_pointer();
    oucp->whisk_entry = NULL;
    oucp->whisk_execution = ++executions;
    oucp->whisk_stack_pointer = stack_pointer;
    whisk_host_switch(oucp->whisk_execution, ucp->whisk_execution, ucp->whisk_entry,
                      ucp->whisk_stack_pointer);
    // continued by a later switch; other executions have moved the global since
    whisk_set_stack_pointer(stack_pointer);
    return 0;
}

int setcontext(const ucontext_t *ucp)
{
    whisk_host_switch(0, ucp->whisk_execution, ucp->whisk_entry, ucp->whisk_stack_pointer);
    __builtin_trap();                    // a discarded execution is never continued
}
