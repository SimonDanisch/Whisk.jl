// whisk_apint.c — arbitrary-width integer intrinsics (the APInt-C.h interface).
//
// Natively APInt-C.cpp implements these on top of llvm::APInt / llvm::APFloat. The
// wasm runtime links no LLVM, so they are implemented here on little-endian arrays
// of 64-bit limbs. Only the generic runtime intrinsics call them, and only for
// integer widths other than 8/16/32/64 bits (runtime_intrinsics.c has direct code
// for those): Int128 arithmetic in interpreted code, and user-defined primitive
// types. Compiled code never comes here.
//
// Semantics follow APInt-C.cpp function by function, including how results are
// stored (ASSIGN) and when overflow is reported. One deliberate difference: integer
// to float conversion rounds to nearest-even for every width, as compiled code does
// (llvm::APInt::roundToDouble truncates values wider than 64 bits).
#include <alloca.h>
#include <math.h>
#include <string.h>
#include "julia.h"
#include "julia_internal.h"
#include "APInt-C.h"

typedef uint64_t limb_t;
#define LIMB_BITS 64u

static unsigned nlimbs(unsigned numbits) { return (numbits + LIMB_BITS - 1) / LIMB_BITS; }
static unsigned nbytes(unsigned numbits) { return (numbits + 7) / 8; }

// clear the bits above `numbits` in the top limb (llvm::APInt::clearUnusedBits)
static void clear_unused(limb_t *x, unsigned numbits)
{
    unsigned r = numbits % LIMB_BITS;
    if (r != 0)
        x[nlimbs(numbits) - 1] &= (~(limb_t)0) >> (LIMB_BITS - r);
}

// CREATE: read `numbits` bits stored little-endian at p
static void load(limb_t *x, unsigned numbits, const void *p)
{
    memset(x, 0, nlimbs(numbits) * sizeof(limb_t));
    memcpy(x, p, nbytes(numbits));
    clear_unused(x, numbits);
}

// ASSIGN: results up to 64 bits are written as the next power-of-two sized integer
static void store(void *p, unsigned numbits, const limb_t *x)
{
    if (numbits <= 8)
        *(uint8_t*)p = (uint8_t)x[0];
    else if (numbits <= 16)
        *(uint16_t*)p = (uint16_t)x[0];
    else if (numbits <= 32)
        *(uint32_t*)p = (uint32_t)x[0];
    else if (numbits <= 64)
        *(uint64_t*)p = x[0];
    else
        memcpy(p, x, nbytes(numbits));
}

#define LIMBS(name, numbits) limb_t *name = (limb_t*)alloca(nlimbs(numbits) * sizeof(limb_t))
#define LOAD(name, numbits, p) LIMBS(name, numbits); load(name, numbits, p)

static int is_zero(const limb_t *x, unsigned n)
{
    for (unsigned i = 0; i < n; i++)
        if (x[i] != 0)
            return 0;
    return 1;
}
static int is_negative(const limb_t *x, unsigned numbits)
{
    return (x[(numbits - 1) / LIMB_BITS] >> ((numbits - 1) % LIMB_BITS)) & 1;
}
static int get_bit(const limb_t *x, unsigned i) { return (x[i / LIMB_BITS] >> (i % LIMB_BITS)) & 1; }
// unsigned comparison: -1, 0, 1
static int ucmp(const limb_t *a, const limb_t *b, unsigned n)
{
    for (unsigned i = n; i-- > 0;) {
        if (a[i] != b[i])
            return a[i] < b[i] ? -1 : 1;
    }
    return 0;
}
static int scmp(const limb_t *a, const limb_t *b, unsigned numbits)
{
    int na = is_negative(a, numbits), nb = is_negative(b, numbits);
    if (na != nb)
        return na ? -1 : 1;
    return ucmp(a, b, nlimbs(numbits));      // same sign: two's complement order
}

// r = a + b (mod 2^numbits); returns the carry out of the top limb
static int add(limb_t *r, const limb_t *a, const limb_t *b, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    limb_t carry = 0;
    for (unsigned i = 0; i < n; i++) {
        limb_t s = a[i] + carry;
        limb_t c1 = s < carry;
        r[i] = s + b[i];
        carry = c1 | (r[i] < s);
    }
    clear_unused(r, numbits);
    return (int)carry;
}
static void bitnot(limb_t *r, const limb_t *a, unsigned numbits)
{
    for (unsigned i = 0; i < nlimbs(numbits); i++)
        r[i] = ~a[i];
    clear_unused(r, numbits);
}
static void neg(limb_t *r, const limb_t *a, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    limb_t carry = 1;
    for (unsigned i = 0; i < n; i++) {
        limb_t v = ~a[i] + carry;
        carry = carry && v == 0;
        r[i] = v;
    }
    clear_unused(r, numbits);
}
static void sub(limb_t *r, const limb_t *a, const limb_t *b, unsigned numbits)
{
    LIMBS(nb, numbits);
    neg(nb, b, numbits);
    add(r, a, nb, numbits);
}

// full product: r (2n limbs) = a * b, both n limbs
static void mul_full(limb_t *r, const limb_t *a, const limb_t *b, unsigned n)
{
    memset(r, 0, 2 * n * sizeof(limb_t));
    for (unsigned i = 0; i < n; i++) {
        limb_t carry = 0;
        for (unsigned j = 0; j < n; j++) {
            unsigned __int128 t = (unsigned __int128)a[i] * b[j] + r[i + j] + carry;
            r[i + j] = (limb_t)t;
            carry = (limb_t)(t >> 64);
        }
        r[i + n] = carry;
    }
}
// r = a * b (mod 2^numbits); returns whether the unsigned product did not fit
static int mul(limb_t *r, const limb_t *a, const limb_t *b, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    limb_t *full = (limb_t*)alloca(2 * n * sizeof(limb_t));
    mul_full(full, a, b, n);
    int overflow = !is_zero(full + n, n);
    unsigned r_ = numbits % LIMB_BITS;
    if (r_ != 0 && (full[n - 1] >> r_) != 0)
        overflow = 1;
    memcpy(r, full, n * sizeof(limb_t));
    clear_unused(r, numbits);
    return overflow;
}

static void shl1(limb_t *x, unsigned n)
{
    limb_t carry = 0;
    for (unsigned i = 0; i < n; i++) {
        limb_t c = x[i] >> 63;
        x[i] = (x[i] << 1) | carry;
        carry = c;
    }
}
// unsigned division: q = a / b, rem = a % b; b must be nonzero. Schoolbook
// shift-subtract, one bit per step: these are rare slow paths.
static void udivrem(limb_t *q, limb_t *rem, const limb_t *a, const limb_t *b, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    if (n == 1) {
        q[0] = a[0] / b[0];
        rem[0] = a[0] % b[0];
        return;
    }
    memset(q, 0, n * sizeof(limb_t));
    memset(rem, 0, n * sizeof(limb_t));
    for (unsigned i = numbits; i-- > 0;) {
        shl1(rem, n);
        rem[0] |= (limb_t)get_bit(a, i);
        if (ucmp(rem, b, n) >= 0) {
            limb_t borrow = 0;
            for (unsigned k = 0; k < n; k++) {
                limb_t d = rem[k] - b[k] - borrow;
                borrow = (rem[k] < b[k]) || (rem[k] == b[k] && borrow);
                rem[k] = d;
            }
            q[i / LIMB_BITS] |= (limb_t)1 << (i % LIMB_BITS);
        }
    }
}
// signed division truncating toward zero; MIN / -1 wraps to MIN, remainder 0
static void sdivrem(limb_t *q, limb_t *rem, const limb_t *a, const limb_t *b, unsigned numbits)
{
    int na = is_negative(a, numbits), nb = is_negative(b, numbits);
    LIMBS(ua, numbits); LIMBS(ub, numbits);
    if (na) neg(ua, a, numbits); else memcpy(ua, a, nlimbs(numbits) * sizeof(limb_t));
    if (nb) neg(ub, b, numbits); else memcpy(ub, b, nlimbs(numbits) * sizeof(limb_t));
    udivrem(q, rem, ua, ub, numbits);
    if (na != nb) neg(q, q, numbits);
    if (na) neg(rem, rem, numbits);
}
static int is_min_signed(const limb_t *x, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    for (unsigned i = 0; i + 1 < n; i++)
        if (x[i] != 0)
            return 0;
    return x[n - 1] == (limb_t)1 << ((numbits - 1) % LIMB_BITS);
}
static int is_all_ones(const limb_t *x, unsigned numbits)
{
    LIMBS(t, numbits);
    bitnot(t, x, numbits);
    return is_zero(t, nlimbs(numbits));
}

// shift amount as APInt::getLimitedValue(numbits): anything >= numbits saturates
static unsigned shift_amount(const limb_t *b, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    for (unsigned i = 1; i < n; i++)
        if (b[i] != 0)
            return numbits;
    return b[0] >= numbits ? numbits : (unsigned)b[0];
}
static void shl(limb_t *r, const limb_t *a, unsigned s, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    unsigned ws = s / LIMB_BITS, bs = s % LIMB_BITS;
    for (unsigned i = n; i-- > 0;) {
        limb_t v = 0;
        if (s < numbits && i >= ws) {
            v = a[i - ws] << bs;
            if (bs != 0 && i > ws)
                v |= a[i - ws - 1] >> (LIMB_BITS - bs);
        }
        r[i] = v;
    }
    clear_unused(r, numbits);
}
static void lshr(limb_t *r, const limb_t *a, unsigned s, unsigned numbits)
{
    unsigned n = nlimbs(numbits);
    unsigned ws = s / LIMB_BITS, bs = s % LIMB_BITS;
    for (unsigned i = 0; i < n; i++) {
        limb_t v = 0;
        if (s < numbits && i + ws < n) {
            v = a[i + ws] >> bs;
            if (bs != 0 && i + ws + 1 < n)
                v |= a[i + ws + 1] << (LIMB_BITS - bs);
        }
        r[i] = v;
    }
}
static void ashr(limb_t *r, const limb_t *a, unsigned s, unsigned numbits)
{
    int negative = is_negative(a, numbits);
    lshr(r, a, s, numbits);
    if (negative) {                      // fill the vacated high bits with the sign
        unsigned from = s >= numbits ? 0 : numbits - s;
        for (unsigned i = from; i < numbits; i++)
            r[i / LIMB_BITS] |= (limb_t)1 << (i % LIMB_BITS);
    }
}

// ---------------------------------------------------------------------------------
// arithmetic
// ---------------------------------------------------------------------------------
JL_DLLEXPORT void LLVMNeg(unsigned numbits, integerPart *pa, integerPart *pr)
{
    LOAD(a, numbits, pa);
    neg(a, a, numbits);
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMFlipAllBits(unsigned numbits, integerPart *pa, integerPart *pr)
{
    LOAD(a, numbits, pa);
    bitnot(a, a, numbits);
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMByteSwap(unsigned numbits, integerPart *pa, integerPart *pr)
{
    unsigned nb = nbytes(numbits);
    unsigned char *tmp = (unsigned char*)alloca(nb);
    for (unsigned i = 0; i < nb; i++)
        tmp[i] = ((unsigned char*)pa)[nb - 1 - i];
    LOAD(r, numbits, tmp);
    store(pr, numbits, r);
}
JL_DLLEXPORT void LLVMAdd(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    add(a, a, b, numbits);
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMSub(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    sub(a, a, b, numbits);
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMMul(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    mul(r, a, b, numbits);
    store(pr, numbits, r);
}
JL_DLLEXPORT void LLVMAnd(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    for (unsigned i = 0; i < nlimbs(numbits); i++) a[i] &= b[i];
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMOr(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    for (unsigned i = 0; i < nlimbs(numbits); i++) a[i] |= b[i];
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMXor(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    for (unsigned i = 0; i < nlimbs(numbits); i++) a[i] ^= b[i];
    store(pr, numbits, a);
}
JL_DLLEXPORT void LLVMShl(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    shl(r, a, shift_amount(b, numbits), numbits);
    store(pr, numbits, r);
}
JL_DLLEXPORT void LLVMLShr(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    lshr(r, a, shift_amount(b, numbits), numbits);
    store(pr, numbits, r);
}
JL_DLLEXPORT void LLVMAShr(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    ashr(r, a, shift_amount(b, numbits), numbits);
    store(pr, numbits, r);
}

// ---------------------------------------------------------------------------------
// comparison
// ---------------------------------------------------------------------------------
JL_DLLEXPORT int LLVMICmpEQ(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return ucmp(a, b, nlimbs(numbits)) == 0;
}
JL_DLLEXPORT int LLVMICmpNE(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return ucmp(a, b, nlimbs(numbits)) != 0;
}
JL_DLLEXPORT int LLVMICmpSLT(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return scmp(a, b, numbits) < 0;
}
JL_DLLEXPORT int LLVMICmpULT(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return ucmp(a, b, nlimbs(numbits)) < 0;
}
JL_DLLEXPORT int LLVMICmpSLE(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return scmp(a, b, numbits) <= 0;
}
JL_DLLEXPORT int LLVMICmpULE(unsigned numbits, integerPart *pa, integerPart *pb)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    return ucmp(a, b, nlimbs(numbits)) <= 0;
}

// ---------------------------------------------------------------------------------
// checked arithmetic: store the wrapped result, return whether it overflowed
// ---------------------------------------------------------------------------------
JL_DLLEXPORT int LLVMAdd_uov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    add(r, a, b, numbits);
    int overflow = ucmp(r, b, nlimbs(numbits)) < 0;
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMAdd_sov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    add(r, a, b, numbits);
    int na = is_negative(a, numbits);
    int overflow = na == is_negative(b, numbits) && is_negative(r, numbits) != na;
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMSub_uov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    int overflow = ucmp(a, b, nlimbs(numbits)) < 0;
    sub(r, a, b, numbits);
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMSub_sov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    sub(r, a, b, numbits);
    int na = is_negative(a, numbits);
    int overflow = na != is_negative(b, numbits) && is_negative(r, numbits) != na;
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMMul_uov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    int overflow = mul(r, a, b, numbits);
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMMul_sov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb); LIMBS(r, numbits);
    mul(r, a, b, numbits);
    // APInt::smul_ov: the product overflowed iff dividing it back does not give `a`
    int overflow = 0;
    if (!is_zero(b, nlimbs(numbits))) {
        LIMBS(q, numbits); LIMBS(rem, numbits);
        sdivrem(q, rem, r, b, numbits);
        overflow = ucmp(q, a, nlimbs(numbits)) != 0 ||
                   (is_min_signed(a, numbits) && is_all_ones(b, numbits));
    }
    store(pr, numbits, r);
    return overflow;
}
JL_DLLEXPORT int LLVMDiv_sov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    if (is_zero(b, nlimbs(numbits)))
        return 1;
    LIMBS(q, numbits); LIMBS(rem, numbits);
    int overflow = is_min_signed(a, numbits) && is_all_ones(b, numbits);
    sdivrem(q, rem, a, b, numbits);
    store(pr, numbits, q);
    return overflow;
}
JL_DLLEXPORT int LLVMDiv_uov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    if (is_zero(b, nlimbs(numbits)))
        return 1;
    LIMBS(q, numbits); LIMBS(rem, numbits);
    udivrem(q, rem, a, b, numbits);
    store(pr, numbits, q);
    return 0;
}
JL_DLLEXPORT int LLVMRem_sov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    if (is_zero(b, nlimbs(numbits)))
        return 1;
    LIMBS(q, numbits); LIMBS(rem, numbits);
    sdivrem(q, rem, a, b, numbits);
    store(pr, numbits, rem);
    return 0;
}
JL_DLLEXPORT int LLVMRem_uov(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    if (is_zero(b, nlimbs(numbits)))
        return 1;
    LIMBS(q, numbits); LIMBS(rem, numbits);
    udivrem(q, rem, a, b, numbits);
    store(pr, numbits, rem);
    return 0;
}
JL_DLLEXPORT void LLVMSDiv(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    if (LLVMDiv_sov(numbits, pa, pb, pr))
        jl_throw(jl_diverror_exception);
}
JL_DLLEXPORT void LLVMUDiv(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    if (LLVMDiv_uov(numbits, pa, pb, pr))
        jl_throw(jl_diverror_exception);
}
JL_DLLEXPORT void LLVMSRem(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    if (LLVMRem_sov(numbits, pa, pb, pr))
        jl_throw(jl_diverror_exception);
}
JL_DLLEXPORT void LLVMURem(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    if (LLVMRem_uov(numbits, pa, pb, pr))
        jl_throw(jl_diverror_exception);
}
// floored modulus: the result takes the sign of the divisor
JL_DLLEXPORT void jl_LLVMSMod(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    LOAD(a, numbits, pa); LOAD(b, numbits, pb);
    if (is_zero(b, nlimbs(numbits)))
        jl_throw(jl_diverror_exception);
    LIMBS(q, numbits); LIMBS(rem, numbits);
    sdivrem(q, rem, a, b, numbits);
    if (is_negative(a, numbits) != is_negative(b, numbits)) {
        LIMBS(t, numbits);
        add(t, b, rem, numbits);
        sdivrem(q, rem, t, b, numbits);
    }
    store(pr, numbits, rem);
}
JL_DLLEXPORT void jl_LLVMFlipSign(unsigned numbits, integerPart *pa, integerPart *pb, integerPart *pr)
{
    unsigned nb = nbytes(numbits);
    int signbit = (numbits - 1) % 8;
    if (((unsigned char*)pb)[nb - 1] & (1 << signbit))
        LLVMNeg(numbits, pa, pr);
    else
        memcpy(pr, pa, nb);
}

// ---------------------------------------------------------------------------------
// bit counting
// ---------------------------------------------------------------------------------
JL_DLLEXPORT unsigned LLVMPopcount(unsigned numbits, integerPart *pa)
{
    LOAD(a, numbits, pa);
    unsigned c = 0;
    for (unsigned i = 0; i < nlimbs(numbits); i++)
        c += (unsigned)__builtin_popcountll(a[i]);
    return c;
}
static unsigned count_trailing(const limb_t *a, unsigned numbits, int bit)
{
    unsigned i = 0;
    while (i < numbits && get_bit(a, i) == bit)
        i++;
    return i;
}
static unsigned count_leading(const limb_t *a, unsigned numbits, int bit)
{
    unsigned c = 0;
    while (c < numbits && get_bit(a, numbits - 1 - c) == bit)
        c++;
    return c;
}
JL_DLLEXPORT unsigned LLVMCountr_zero(unsigned numbits, integerPart *pa) { LOAD(a, numbits, pa); return count_trailing(a, numbits, 0); }
JL_DLLEXPORT unsigned LLVMCountr_one(unsigned numbits, integerPart *pa) { LOAD(a, numbits, pa); return count_trailing(a, numbits, 1); }
JL_DLLEXPORT unsigned LLVMCountl_zero(unsigned numbits, integerPart *pa) { LOAD(a, numbits, pa); return count_leading(a, numbits, 0); }
JL_DLLEXPORT unsigned LLVMCountl_one(unsigned numbits, integerPart *pa) { LOAD(a, numbits, pa); return count_leading(a, numbits, 1); }
JL_DLLEXPORT unsigned countr_zero_8(uint8_t Val) { return Val == 0 ? 8 : (unsigned)__builtin_ctz(Val); }
JL_DLLEXPORT unsigned countr_zero_16(uint16_t Val) { return Val == 0 ? 16 : (unsigned)__builtin_ctz(Val); }
JL_DLLEXPORT unsigned countr_zero_32(uint32_t Val) { return Val == 0 ? 32 : (unsigned)__builtin_ctz(Val); }
JL_DLLEXPORT unsigned countr_zero_64(uint64_t Val) { return Val == 0 ? 64 : (unsigned)__builtin_ctzll(Val); }

// ---------------------------------------------------------------------------------
// width changes (operate on whole bytes, as APInt-C.cpp does)
// ---------------------------------------------------------------------------------
JL_DLLEXPORT void LLVMSExt(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *otys, integerPart *pr)
{
    unsigned inumbytes = jl_datatype_size(ty);
    unsigned onumbytes = jl_datatype_size(otys);
    if (!(onumbytes > inumbytes))
        jl_error("SExt: output bitsize must be > input bitsize");
    int sign = ((unsigned char*)pa)[inumbytes - 1] & 0x80 ? -1 : 0;
    memcpy(pr, pa, inumbytes);
    memset((char*)pr + inumbytes, sign, onumbytes - inumbytes);
}
JL_DLLEXPORT void LLVMZExt(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *otys, integerPart *pr)
{
    unsigned inumbytes = jl_datatype_size(ty);
    unsigned onumbytes = jl_datatype_size(otys);
    if (!(onumbytes > inumbytes))
        jl_error("ZExt: output bitsize must be > input bitsize");
    memcpy(pr, pa, inumbytes);
    memset((char*)pr + inumbytes, 0, onumbytes - inumbytes);
}
JL_DLLEXPORT void LLVMTrunc(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *otys, integerPart *pr)
{
    unsigned inumbytes = jl_datatype_size(ty);
    unsigned onumbytes = jl_datatype_size(otys);
    if (!(onumbytes < inumbytes))
        jl_error("Trunc: output bitsize must be < input bitsize");
    memcpy(pr, pa, onumbytes);
}

// ---------------------------------------------------------------------------------
// float <-> integer
// ---------------------------------------------------------------------------------
float julia_half_to_float(uint16_t ival) JL_NOTSAFEPOINT;
uint16_t julia_float_to_half(float param) JL_NOTSAFEPOINT;
float julia_bfloat_to_float(uint16_t ival) JL_NOTSAFEPOINT;
uint16_t julia_float_to_bfloat(float param) JL_NOTSAFEPOINT;

static void fp_to_int(jl_datatype_t *ty, void *pa, jl_datatype_t *oty, integerPart *pr, int isSigned, int *isExact)
{
    double Val;
    if (ty == jl_float16_type)
        Val = julia_half_to_float(*(uint16_t*)pa);
    else if (ty == jl_bfloat16_type)
        Val = julia_bfloat_to_float(*(uint16_t*)pa);
    else if (ty == jl_float32_type)
        Val = *(float*)pa;
    else if (ty == jl_float64_type)
        Val = *(double*)pa;
    else
        jl_error("FPtoSI: runtime floating point intrinsics are not implemented for bit sizes other than 16, 32 and 64");
    unsigned onumbytes = jl_datatype_size(oty);
    unsigned onumbits = onumbytes * 8;
    if (onumbits <= 64) {                // same fast path as APInt-C.cpp
        if (isSigned) {
            int64_t ia = (int64_t)Val;
            memcpy(pr, &ia, onumbytes);
            if (isExact) {
                int64_t ia2 = ia < 0 ? -1 : 0;
                memcpy(&ia2, pr, onumbytes);
                *isExact = (Val == (double)ia2 && ia == ia2);
            }
        }
        else {
            uint64_t ia = (uint64_t)Val;
            memcpy(pr, &ia, onumbytes);
            if (isExact) {
                uint64_t ia2 = 0;
                memcpy(&ia2, pr, onumbytes);
                *isExact = (Val == (double)ia2 && ia == ia2);
            }
        }
        return;
    }
    // Wider than 64 bits: llvm::APFloat::convertToInteger rounding toward zero. Out of
    // range values saturate, NaN gives 0; either way the conversion is not exact.
    LIMBS(r, onumbits);
    unsigned n = nlimbs(onumbits);
    memset(r, 0, n * sizeof(limb_t));
    int exact = 0;
    if (Val == Val) {
        int negative = signbit(Val);
        double mag = fabs(Val);
        int exp;
        double frac = frexp(mag, &exp);              // mag = frac * 2^exp, frac in [0.5, 1)
        unsigned maxbits = isSigned ? onumbits - 1 : onumbits;
        if (negative && !isSigned && mag >= 1.0) {
            // negative into unsigned: saturate at 0
        }
        else if (mag != 0 && (isinf(mag) || exp > (int)maxbits) &&
                 !(isSigned && negative && exp == (int)maxbits + 1 && frac == 0.5)) {
            // too large: saturate at the extreme of the target type
            if (isSigned && negative)
                r[(onumbits - 1) / LIMB_BITS] = (limb_t)1 << ((onumbits - 1) % LIMB_BITS);
            else
                for (unsigned i = 0; i < maxbits; i++)
                    r[i / LIMB_BITS] |= (limb_t)1 << (i % LIMB_BITS);
        }
        else {
            // 53 significant bits: mant * 2^(exp - 53), truncated to an integer
            uint64_t mant = (uint64_t)ldexp(frac, 53);
            int shift = exp - 53;
            exact = 1;
            LIMBS(m, onumbits);
            memset(m, 0, n * sizeof(limb_t));
            if (shift >= 0) {
                m[0] = mant;
                shl(r, m, (unsigned)shift, onumbits);
            }
            else if (shift > -64) {
                exact = (mant & (((uint64_t)1 << -shift) - 1)) == 0;
                r[0] = mant >> -shift;
            }
            else {
                exact = mant == 0;
            }
            if (negative)
                neg(r, r, onumbits);
        }
    }
    memcpy(pr, r, onumbytes);
    if (isExact)
        *isExact = exact;
}
JL_DLLEXPORT void LLVMFPtoSI(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr) { fp_to_int(ty, pa, oty, pr, 1, NULL); }
JL_DLLEXPORT void LLVMFPtoUI(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr) { fp_to_int(ty, pa, oty, pr, 0, NULL); }
JL_DLLEXPORT int LLVMFPtoSI_exact(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr)
{
    int exact;
    fp_to_int(ty, pa, oty, pr, 1, &exact);
    return exact;
}
JL_DLLEXPORT int LLVMFPtoUI_exact(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr)
{
    int exact;
    fp_to_int(ty, pa, oty, pr, 0, &exact);
    return exact;
}

// nearest-even conversion of an unsigned multi-limb magnitude to double
static double magnitude_to_double(const limb_t *x, unsigned numbits)
{
    unsigned active = numbits - count_leading(x, numbits, 0);
    if (active <= 64)
        return (double)x[0];
    // keep the top 64 bits, fold everything below into a sticky bit so that the
    // final (correctly rounding) uint64 -> double conversion sees the right tie
    unsigned drop = active - 64;
    LIMBS(top, numbits);
    lshr(top, x, drop, numbits);
    uint64_t hi = top[0];
    int sticky = 0;
    for (unsigned i = 0; i < drop && !sticky; i++)
        sticky = get_bit(x, i);
    // 64 -> 53 bits rounds on bit 10; a sticky bit below must break ties upward
    if (sticky)
        hi |= 1;
    return ldexp((double)hi, (int)drop);
}
static void int_to_fp(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr, int isSigned, const char *name)
{
    unsigned numbits = jl_datatype_size(ty) * 8;
    LOAD(a, numbits, pa);
    double val;
    if (isSigned && is_negative(a, numbits)) {
        neg(a, a, numbits);
        val = -magnitude_to_double(a, numbits);
    }
    else {
        val = magnitude_to_double(a, numbits);
    }
    if (oty == jl_float16_type)
        *(uint16_t*)pr = julia_float_to_half((float)val);
    else if (oty == jl_bfloat16_type)
        *(uint16_t*)pr = julia_float_to_bfloat((float)val);
    else if (oty == jl_float32_type)
        *(float*)pr = (float)val;
    else if (oty == jl_float64_type)
        *(double*)pr = val;
    else
        jl_errorf("%s: runtime floating point intrinsics are not implemented for bit sizes other than 16, 32 and 64", name);
}
JL_DLLEXPORT void LLVMSItoFP(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr) { int_to_fp(ty, pa, oty, pr, 1, "SItoFP"); }
JL_DLLEXPORT void LLVMUItoFP(jl_datatype_t *ty, integerPart *pa, jl_datatype_t *oty, integerPart *pr) { int_to_fp(ty, pa, oty, pr, 0, "UItoFP"); }
