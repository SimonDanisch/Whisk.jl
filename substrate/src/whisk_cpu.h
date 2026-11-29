// whisk_cpu.h — the one CPU a wasm module runs on, as LLVM names it: no detection and
// no optional features to test at run time. The features are those every C file of the
// runtime and every module of Julia code is compiled for (env.sh, Whisk's WasmTarget).
#ifndef WHISK_CPU_H
#define WHISK_CPU_H

#define WHISK_CPU_NAME "generic"
#define WHISK_CPU_FEATURES "+bulk-memory,+exception-handling,+mutable-globals,+nontrapping-fptoint,+sign-ext,+simd128,+tail-call"

#endif
