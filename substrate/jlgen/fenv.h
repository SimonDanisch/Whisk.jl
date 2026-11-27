// <fenv.h> for wasm: wasi-libc leaves out the macros of features wasm lacks (floating
// point exception flags, directed rounding). jlapi.c reports these constants to Julia
// (jl_get_fenv_consts); the fe* functions themselves are wasi-libc's and treat them as
// unsupported. Values follow the x86 encoding.
#ifndef WHISK_FENV_H
#define WHISK_FENV_H
#include_next <fenv.h>
#ifndef FE_INVALID
#define FE_INVALID    1
#define FE_DIVBYZERO  4
#define FE_OVERFLOW   8
#define FE_UNDERFLOW  16
#define FE_INEXACT    32
#endif
#ifndef FE_UPWARD
#define FE_DOWNWARD   0x400
#define FE_UPWARD     0x800
#define FE_TOWARDZERO 0xc00
#endif
#endif
