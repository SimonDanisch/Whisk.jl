# What the wasm runtime contains

The runtime Whisk links into every module is built from the following sources
(`build-deps.sh`, `build-wasi-libc64.sh`, `build-compiler-rt.sh`, `build64.sh`). A
module contains the parts its program reaches; a module built with `trim = :no`
contains all of them. Each project's license file is in its source distribution.

| archive | source | license |
|---|---|---|
| `libwhiskrt.a` | Julia's C runtime (`src/`, `src/support`, `src/flisp`) of the Julia release the runtime is named after, with `patches/julia-wasm.patch`, and Whisk's platform layer (`substrate/src`) | MIT; `flisp` and parts of `support` are BSD-3-Clause (see Julia's `LICENSE.md` and `THIRDPARTY.md`) |
| `libc.a`, `libwasi-emulated-*.a`, `libsetjmp.a`, `crt1-reactor.o` | [wasi-libc](https://github.com/trcrsired/wasi-libc), the wasm64 port, revision `33983baf` | Apache-2.0 WITH LLVM-exception, MIT (musl), BSD-2-Clause (cloudlibc) |
| `libclang_rt.builtins.a` | LLVM compiler-rt 18.1.7, with `patches/compiler-rt-wasm64.patch` | Apache-2.0 WITH LLVM-exception |
| `libwhiskcxx.a` and inlined library code in `libearcut.a` | LLVM libc++ 18.1.7 (headers) | Apache-2.0 WITH LLVM-exception |
| `libpcre2-8.a` | PCRE2 10.44 | BSD-3-Clause WITH PCRE2-exception |
| `libutf8proc.a` | utf8proc 2.10.0 | MIT, and the Unicode data license |
| `libsuitesparse.a` | SuiteSparse 7.8.3: AMD, CAMD, COLAMD, CCOLAMD, SuiteSparse_config | BSD-3-Clause |
| `libblis.a` | BLIS 2.1 | BSD-3-Clause |
| `liblapack.a` | LAPACK as translated to C in OpenBLAS 0.3.29 (`lapack-netlib`) | BSD-3-Clause (modified, LAPACK) |
| `libfreetype.a` | FreeType 2.15.0, with its bundled zlib | FreeType License (FTL); zlib |
| `libgmp.a` | GMP 6.3.0 | LGPL-3.0-or-later OR GPL-2.0-or-later |
| `libmpfr.a` | MPFR 4.2.2 | LGPL-3.0-or-later |
| `libearcut.a` | earcut.hpp 2.2.4 with the C wrapper of Yggdrasil's EarCut recipe | ISC; MIT |

Portions of this software are copyright © The FreeType Project (www.freetype.org). All
rights reserved.

GMP and MPFR are under the LGPL. They are linked into a module that uses `BigInt` or
`BigFloat`, and into every module built with `trim = :no`. The archives are shipped
unmodified and separately, and a module can be linked again from its objects with
other versions of them (`Whisk.link`).
