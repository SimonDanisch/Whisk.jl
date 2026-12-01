# What the wasm runtime contains

The runtime Whisk links into every module is built from the following sources
(`build-deps.sh`, `build-wasi-libc64.sh`, `build-compiler-rt.sh`, `build64.sh`). A
module contains the parts its program reaches; a module built with `trim = :no`
contains all of them. Each project's license file is in its source distribution.

| archive | source | license |
|---|---|---|
| `libwhiskrt.a` | Julia's C runtime (`src/`, `src/support`, `src/flisp`) of the Julia release the runtime is named after, with `patches/julia-<minor>.patch`, and Whisk's platform layer (`substrate/src`) | MIT; `flisp` and parts of `support` are BSD-3-Clause (see Julia's `LICENSE.md` and `THIRDPARTY.md`) |
| `libc.a`, `libwasi-emulated-*.a`, `crt1-reactor.o`, and `libsetjmp.a` in the runtime for Julia 1.12 | [wasi-libc](https://github.com/trcrsired/wasi-libc), the wasm64 port, revision `33983baf` | Apache-2.0 WITH LLVM-exception, MIT (musl), BSD-2-Clause (cloudlibc) |
| `libclang_rt.builtins.a` | LLVM compiler-rt, with `patches/compiler-rt-wasm64.patch` | Apache-2.0 WITH LLVM-exception |
| `libwhiskcxx.a` and inlined library code in `libearcut.a` | LLVM libc++ (headers) | Apache-2.0 WITH LLVM-exception |
| `libpcre2-8.a` | PCRE2 | BSD-3-Clause WITH PCRE2-exception |
| `libutf8proc.a` | utf8proc | MIT, and the Unicode data license |
| `libsuitesparse.a` | SuiteSparse: AMD, CAMD, COLAMD, CCOLAMD, SuiteSparse_config | BSD-3-Clause |
| `libblis.a` | BLIS | BSD-3-Clause |
| `liblapack.a` | LAPACK as translated to C in OpenBLAS (`lapack-netlib`) | BSD-3-Clause (modified, LAPACK) |
| `libfreetype.a` | FreeType, with its bundled zlib | FreeType License (FTL); zlib |
| `libgmp.a` | GMP | LGPL-3.0-or-later OR GPL-2.0-or-later |
| `libmpfr.a` | MPFR | LGPL-3.0-or-later |
| `libearcut.a` | earcut.hpp with the C wrapper of Yggdrasil's EarCut recipe | ISC; MIT |
| `libzstd.a` (from Julia 1.13 on) | Zstandard, its decoder | BSD-3-Clause OR GPL-2.0-only |

The versions are the ones the Julia release itself is built with, and they are listed
in `releases/<minor>.env`:

| | Julia 1.12 | Julia 1.13 |
|---|---|---|
| LLVM (compiler-rt, libc++) | 18.1.7 | 20.1.8 |
| PCRE2 | 10.44 | 10.47 |
| utf8proc | 2.10.0 | 2.11.3 |
| SuiteSparse | 7.8.3 | 7.10.1 |
| OpenBLAS (for LAPACK) | 0.3.29 | 0.3.30 |
| GMP, MPFR | 6.3.0, 4.2.2 | 6.3.0, 4.2.2 |
| Zstandard | | 1.5.7 |
| BLIS, FreeType, earcut.hpp | 2.1, 2.15.0, 2.2.4 | 2.1, 2.15.0, 2.2.4 |

Portions of this software are copyright © The FreeType Project (www.freetype.org). All
rights reserved.

## The compiler

A module that compiles at run time (`compiler = true`) is linked with one more object,
`compiler.o`, which is an artifact of its own (`compiler-<release>`) and no part of the
runtime above. `build-llvm.sh` builds it:

| in `compiler.o` | source | license |
|---|---|---|
| LLVM (its libraries with the WebAssembly backend), libc++, libc++abi | Julia's fork of [llvm-project](https://github.com/JuliaLang/llvm-project) at the tag the Julia release names (`LLVM_BRANCH` in `releases/<minor>.env`) | Apache-2.0 WITH LLVM-exception |
| what LLVM's support library needs on WASI | `patches/llvm-<major>-wasi.patch`, from the [YoWASP](https://github.com/YoWASP/llvm-project) project's LLVM (branches `llvmorg-18.1.2+wasm` and `llvmorg-20.1.8+wasm`); `patches/llvm-wasm-jit.patch` is Whisk's | Apache-2.0 WITH LLVM-exception |
| Julia's code generator (natively `libjulia-codegen`) | [Julia](https://github.com/JuliaLang/julia)'s sources of the release, with `patches/julia-<minor>.patch`; its `abi_*.cpp` files are from the LDC project | MIT; BSD-3-Clause (LDC) |
| LLVM.jl's additions to LLVM's C interface (LLVMExtra) | `deps/LLVMExtra` of [LLVM.jl](https://github.com/JuliaLLVM/LLVM.jl) at the version `env.sh` names (`LLVMJL_VERSION`) | Apache-2.0 OR MIT |
| `libwasi-emulated-pthread.a` | wasi-libc, as above | Apache-2.0 WITH LLVM-exception, MIT |

GMP and MPFR are under the LGPL. They are linked into a module that uses `BigInt` or
`BigFloat`, and into every module built with `trim = :no`. The archives are shipped
unmodified and separately, and a module can be linked again from its objects with
other versions of them (`Whisk.link`).
