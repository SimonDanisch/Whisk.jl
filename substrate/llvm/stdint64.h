// stdint64.h — included before every file of the LLVM build (build-llvm.sh).
//
// This C library names the 64-bit integer types `long long` on wasm64, as clang does,
// and writes their constants as `long`, as its origin (musl, for 64-bit Linux) does.
// The two types have one size, and C never notices. C++ does: std::max(UINT64_C(1), x)
// with a uint64_t `x` is a call with two different types. Here the constants get the
// types of the integers.
#ifndef WHISK_STDINT64_H
#define WHISK_STDINT64_H
#include <stdint.h>
#undef INT64_C
#undef UINT64_C
#undef INTMAX_C
#undef UINTMAX_C
#define INT64_C(c) c##LL
#define UINT64_C(c) c##ULL
#define INTMAX_C(c) c##LL
#define UINTMAX_C(c) c##ULL
#endif
