// whisk_host.h — what the runtime asks of the JavaScript host beyond WASI.
//
// These are imports of the module `whisk`; js/whisk.mjs implements them.
#ifndef WHISK_HOST_H
#define WHISK_HOST_H

#define WHISK_IMPORT(name) __attribute__((import_module("whisk"), import_name(name)))

// Give control to the host until `timeout_ms` milliseconds have passed (negative: no
// limit) or the host has something for the module (it called uv_async_send). This is
// the event loop's "wait for events": while the module waits, the host's own loop runs.
WHISK_IMPORT("wait") void whisk_host_wait(double timeout_ms);


// Switch between executions of the module (Julia tasks; see whisk_fiber.c). The host
// suspends the calling execution under the name `self` (0: it is finished, discard it)
// and continues another one: the suspended execution named `target`, or, if `entry` is
// not NULL, a new one that calls `whisk_fiber_start(entry, stack_pointer)`.
// The call returns when some later switch names `self` as its target.
WHISK_IMPORT("switch") void whisk_host_switch(uint64_t self, uint64_t target, void (*entry)(void),
                                              void *stack_pointer);

#endif
