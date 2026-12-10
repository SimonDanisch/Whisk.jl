// whisk_js.c — calls from Julia into JavaScript functions of the page.
//
// A page that runs the module on its own thread can hand it JavaScript functions (the
// option `functions` of `instantiate` in js/whisk.mjs), which Julia then calls like C
// functions: there is no message and nothing is serialized. Julia looks a function up
// by its name once and calls it by the number it got. The arguments are numbers, which
// the function receives as JavaScript numbers, and it returns one. Text and bytes cross
// as an address and a length, which the function reads from the module's memory.
//
// The declarations of the imports are here rather than in whisk_host.h: a changed
// header has the runtime build compile every file again.
//
// The Julia side is lib/WhiskHost (`js_function`, `js_call`); the host's side is
// js/whisk.mjs.
#include <stddef.h>
#include <stdint.h>
#include "whisk_host.h"

// The number of the page's function `name` (UTF-8, `length` bytes), or -1 if the page
// gave the module no function of that name.
WHISK_IMPORT("function") int32_t whisk_host_function(const char *name, size_t length);

// Call the function `function` with the `count` numbers at `arguments`; its result.
WHISK_IMPORT("call") double whisk_host_call(int32_t function, const double *arguments, size_t count);

int32_t whisk_js_function(const char *name, size_t length) { return whisk_host_function(name, length); }

double whisk_js_call(int32_t function, const double *arguments, size_t count)
{
    return whisk_host_call(function, arguments, count);
}
