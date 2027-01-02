/*
 * Arbitrary-precision BigInt arithmetic, comparison, parsing, and formatting in C11.
 */
#include "include/BigInt.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* ---- Buffer management ---- */

void ch_bigint_buf_free(ChBigIntBuf *b) {
    if (b->limbs != NULL && b->limbs != b->inlineLimbs) {
        free(b->limbs);
    }
    b->limbs = b->inlineLimbs;
    b->count = 0u;
    b->cap = CH_BIGINT_INLINE_LIMBS;
    b->isNeg = 0u;
}

static int ch_bi_reserve(ChBigIntBuf *b, uint32_t need) {
    if (need <= b->cap) return 1;
    uint32_t newCap = b->cap < 16u ? 16u : b->cap;
    while (newCap < need) {
        if (newCap > (UINT32_MAX / 2u)) { newCap = need; break; }
        newCap *= 2u;
    }
    uint64_t *p;
    if (b->limbs == b->inlineLimbs) {
        p = (uint64_t *)malloc((size_t)newCap * sizeof(uint64_t));
        if (p == NULL) return 0;
        if (b->count > 0u) memcpy(p, b->inlineLimbs, (size_t)b->count * sizeof(uint64_t));
    } else {
        p = (uint64_t *)realloc(b->limbs, (size_t)newCap * sizeof(uint64_t));
        if (p == NULL) return 0;
    }
    b->limbs = p;
    b->cap = newCap;
    return 1;
}

static inline void ch_bi_normalize(ChBigIntBuf *b) {
    while (b->count > 0u && b->limbs[b->count - 1u] == 0u) b->count--;
    if (b->count == 0u) b->isNeg = 0u;
}

/* ---- Reading a CH_CELL_BIGINT from the cage (strict-aliasing clean) ---- */

typedef struct {
    const uint8_t *limbBytes;
    uint32_t count;
    uint8_t isNeg;
} ChBigIntView;

static inline int ch_bi_read_view(const uint8_t *cage, uint64_t val, ChBigIntView *out) {
    if (!ch_is_cell(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_BIGINT) return 0;
    out->limbBytes = cage + off + sizeof(ChBigIntCell);
    out->count = hdr.extra;
    out->isNeg = ((hdr.aux & 1u) != 0u && hdr.extra > 0u) ? 1u : 0u;
    return 1;
}

static inline uint64_t ch_bi_view_limb(const ChBigIntView *v, uint32_t i) {
    uint64_t w;
    memcpy(&w, v->limbBytes + (size_t)i * 8u, 8u);
    return w;
}

static int ch_bi_load_buf(const ChBigIntView *v, ChBigIntBuf *dst) {
    if (!ch_bi_reserve(dst, v->count)) return 0;
    if (v->count > 0u) memcpy(dst->limbs, v->limbBytes, (size_t)v->count * 8u);
    dst->count = v->count;
    dst->isNeg = v->isNeg;
    return 1;
}

/* ---- 128-bit arithmetic helpers (portable fallback when __SIZEOF_INT128__ is unavailable) ---- */

static inline void ch_mul64_full(uint64_t a, uint64_t b, uint64_t *hi, uint64_t *lo) {
#if defined(__SIZEOF_INT128__)
    __uint128_t p = (__uint128_t)a * (__uint128_t)b;
    *lo = (uint64_t)p;
    *hi = (uint64_t)(p >> 64);
#else
    uint64_t a0 = (uint32_t)a, a1 = a >> 32;
    uint64_t b0 = (uint32_t)b, b1 = b >> 32;
    uint64_t p00 = a0 * b0;
    uint64_t p01 = a0 * b1;
    uint64_t p10 = a1 * b0;
    uint64_t p11 = a1 * b1;
    uint64_t mid = (p00 >> 32) + (uint32_t)p01 + (uint32_t)p10;
    *lo = (p00 & 0xFFFFFFFFULL) | (mid << 32);
    *hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
#endif
}

static inline uint64_t ch_div128_64(uint64_t hi, uint64_t lo, uint64_t d, uint64_t *remOut) {
#if defined(__SIZEOF_INT128__)
    __uint128_t num = ((__uint128_t)hi << 64) | (__uint128_t)lo;
    *remOut = (uint64_t)(num % d);
    return (uint64_t)(num / d);
#else
    /* Precondition: hi < d. Portable bit-by-bit fallback. */
    uint64_t q = 0u, r = hi;
    for (int i = 63; i >= 0; i--) {
        uint64_t bit = (lo >> i) & 1u;
        int carry = (r >> 63) != 0u;
        r = (r << 1) | bit;
        if (carry || r >= d) {
            r -= d;
            q |= (1ULL << i);
        }
    }
    *remOut = r;
    return q;
#endif
}

/* ---- Core magnitude operations ---- */

static int ch_bi_cmp_mag(const uint64_t *a, uint32_t an, const uint64_t *b, uint32_t bn) {
    if (an != bn) return an < bn ? -1 : 1;
    for (uint32_t i = an; i > 0u; i--) {
        if (a[i - 1u] != b[i - 1u]) return a[i - 1u] < b[i - 1u] ? -1 : 1;
    }
    return 0;
}

static int ch_bi_add_mag(const uint64_t *a, uint32_t an, const uint64_t *b, uint32_t bn, ChBigIntBuf *out) {
    const uint32_t n = an > bn ? an : bn;
    if (!ch_bi_reserve(out, n + 1u)) return 0;
    uint64_t carry = 0u;
    for (uint32_t i = 0u; i < n; i++) {
        const uint64_t av = i < an ? a[i] : 0u;
        const uint64_t bv = i < bn ? b[i] : 0u;
        const uint64_t s1 = av + bv;
        const uint64_t c1 = s1 < av ? 1u : 0u;
        const uint64_t s2 = s1 + carry;
        const uint64_t c2 = s2 < s1 ? 1u : 0u;
        out->limbs[i] = s2;
        carry = c1 + c2;
    }
    out->count = n;
    if (carry != 0u) out->limbs[out->count++] = carry;
    ch_bi_normalize(out);
    return 1;
}

/* Precondition: cmp_mag(a, b) >= 0. Safe when out->limbs == a. */
static int ch_bi_sub_mag(const uint64_t *a, uint32_t an, const uint64_t *b, uint32_t bn, ChBigIntBuf *out) {
    if (!ch_bi_reserve(out, an)) return 0;
    uint64_t borrow = 0u;
    for (uint32_t i = 0u; i < an; i++) {
        const uint64_t av = a[i];
        const uint64_t bv = i < bn ? b[i] : 0u;
        const uint64_t d1 = av - bv;
        const uint64_t b1 = av < bv ? 1u : 0u;
        const uint64_t d2 = d1 - borrow;
        const uint64_t b2 = d1 < borrow ? 1u : 0u;
        out->limbs[i] = d2;
        borrow = b1 + b2;
    }
    out->count = an;
    ch_bi_normalize(out);
    return 1;
}

static int ch_bi_mul_mag(const uint64_t *a, uint32_t an, const uint64_t *b, uint32_t bn, ChBigIntBuf *out) {
    if (an == 0u || bn == 0u) {
        out->count = 0u;
        out->isNeg = 0u;
        return 1;
    }
    const uint32_t total = an + bn;
    if (!ch_bi_reserve(out, total)) return 0;
    memset(out->limbs, 0, (size_t)total * sizeof(uint64_t));
    for (uint32_t i = 0u; i < an; i++) {
        uint64_t carry = 0u;
        const uint64_t ai = a[i];
        for (uint32_t j = 0u; j < bn; j++) {
            uint64_t hi, lo;
            ch_mul64_full(ai, b[j], &hi, &lo);
            const uint64_t cur = out->limbs[i + j];
            const uint64_t s1 = cur + lo;
            const uint64_t c1 = s1 < cur ? 1u : 0u;
            const uint64_t s2 = s1 + carry;
            const uint64_t c2 = s2 < s1 ? 1u : 0u;
            out->limbs[i + j] = s2;
            carry = hi + c1 + c2;
        }
        out->limbs[i + bn] += carry;
    }
    out->count = total;
    ch_bi_normalize(out);
    return 1;
}

/* Exact division: computes q = floor(a / b) and/or r = a % b (either qOut or rOut may be NULL). */
static int ch_bi_divmod_mag(
    const uint64_t *a, uint32_t an,
    const uint64_t *b, uint32_t bn,
    ChBigIntBuf *qOut,
    ChBigIntBuf *rOut
) {
    const int cmp = ch_bi_cmp_mag(a, an, b, bn);
    if (cmp < 0) {
        if (qOut != NULL) { qOut->count = 0u; qOut->isNeg = 0u; }
        if (rOut != NULL) {
            if (!ch_bi_reserve(rOut, an)) return 0;
            if (an > 0u) memcpy(rOut->limbs, a, (size_t)an * 8u);
            rOut->count = an;
        }
        return 1;
    }
    if (cmp == 0) {
        if (qOut != NULL) {
            if (!ch_bi_reserve(qOut, 1u)) return 0;
            qOut->limbs[0] = 1u;
            qOut->count = 1u;
        }
        if (rOut != NULL) { rOut->count = 0u; rOut->isNeg = 0u; }
        return 1;
    }
    if (bn == 1u) {
        const uint64_t d = b[0];
        if (qOut != NULL && !ch_bi_reserve(qOut, an)) return 0;
        uint64_t rem = 0u;
        for (uint32_t i = an; i > 0u; i--) {
            uint64_t q = ch_div128_64(rem, a[i - 1u], d, &rem);
            if (qOut != NULL) qOut->limbs[i - 1u] = q;
        }
        if (qOut != NULL) {
            qOut->count = an;
            ch_bi_normalize(qOut);
        }
        if (rOut != NULL) {
            if (rem != 0u) {
                if (!ch_bi_reserve(rOut, 1u)) return 0;
                rOut->limbs[0] = rem;
                rOut->count = 1u;
            } else {
                rOut->count = 0u;
            }
        }
        return 1;
    }

#if defined(__SIZEOF_INT128__)
    /* Knuth Algorithm D (base 2^64, bn >= 2, an >= bn). */
    const uint32_t m = an - bn;
    int shift = __builtin_clzll(b[bn - 1u]);

    ChBigIntBuf vn, un;
    ch_bigint_buf_init(&vn);
    ch_bigint_buf_init(&un);
    if (!ch_bi_reserve(&vn, bn) || !ch_bi_reserve(&un, an + 1u) ||
        (qOut != NULL && !ch_bi_reserve(qOut, m + 1u))) {
        ch_bigint_buf_free(&vn);
        ch_bigint_buf_free(&un);
        return 0;
    }

    if (shift == 0) {
        memcpy(vn.limbs, b, (size_t)bn * 8u);
        memcpy(un.limbs, a, (size_t)an * 8u);
        un.limbs[an] = 0u;
    } else {
        const int rshift = 64 - shift;
        for (uint32_t i = bn - 1u; i > 0u; i--) {
            vn.limbs[i] = (b[i] << shift) | (b[i - 1u] >> rshift);
        }
        vn.limbs[0] = b[0] << shift;
        un.limbs[an] = a[an - 1u] >> rshift;
        for (uint32_t i = an - 1u; i > 0u; i--) {
            un.limbs[i] = (a[i] << shift) | (a[i - 1u] >> rshift);
        }
        un.limbs[0] = a[0] << shift;
    }

    const uint64_t vn1 = vn.limbs[bn - 1u];
    const uint64_t vn2 = vn.limbs[bn - 2u];
    for (int64_t j = (int64_t)m; j >= 0; j--) {
        const uint32_t jj = (uint32_t)j;
        const uint64_t u2 = un.limbs[jj + bn];
        const uint64_t u1 = un.limbs[jj + bn - 1u];
        const uint64_t u0 = un.limbs[jj + bn - 2u];

        __uint128_t qhat, rhat;
        if (u2 >= vn1) {
            qhat = UINT64_MAX;
            rhat = (__uint128_t)u1 + (__uint128_t)vn1;
        } else {
            __uint128_t num = ((__uint128_t)u2 << 64) | (__uint128_t)u1;
            qhat = num / vn1;
            rhat = num % vn1;
        }
        while (rhat <= UINT64_MAX && (qhat * (__uint128_t)vn2) > ((rhat << 64) | (__uint128_t)u0)) {
            qhat--;
            rhat += vn1;
        }

        /* Multiply and subtract: un[jj .. jj+bn] -= qhat * vn[0 .. bn-1] */
        __int128 borrow = 0;
        for (uint32_t i = 0u; i < bn; i++) {
            __uint128_t p = qhat * (__uint128_t)vn.limbs[i];
            __int128 t = (__int128)un.limbs[jj + i] - (__int128)(uint64_t)p - borrow;
            un.limbs[jj + i] = (uint64_t)t;
            borrow = (__int128)(uint64_t)(p >> 64) - (t >> 64);
        }
        __int128 tTop = (__int128)un.limbs[jj + bn] - borrow;
        un.limbs[jj + bn] = (uint64_t)tTop;

        if (tTop < 0) {
            qhat--;
            uint64_t carry = 0u;
            for (uint32_t i = 0u; i < bn; i++) {
                const uint64_t s1 = un.limbs[jj + i] + vn.limbs[i];
                const uint64_t c1 = s1 < un.limbs[jj + i] ? 1u : 0u;
                const uint64_t s2 = s1 + carry;
                const uint64_t c2 = s2 < s1 ? 1u : 0u;
                un.limbs[jj + i] = s2;
                carry = c1 + c2;
            }
            un.limbs[jj + bn] += carry;
        }
        if (qOut != NULL) qOut->limbs[jj] = (uint64_t)qhat;
    }

    if (qOut != NULL) {
        qOut->count = m + 1u;
        ch_bi_normalize(qOut);
    }
    if (rOut != NULL) {
        if (!ch_bi_reserve(rOut, bn)) {
            ch_bigint_buf_free(&vn);
            ch_bigint_buf_free(&un);
            return 0;
        }
        if (shift == 0) {
            memcpy(rOut->limbs, un.limbs, (size_t)bn * 8u);
        } else {
            const int lshift = 64 - shift;
            for (uint32_t i = 0u; i < bn - 1u; i++) {
                rOut->limbs[i] = (un.limbs[i] >> shift) | (un.limbs[i + 1u] << lshift);
            }
            rOut->limbs[bn - 1u] = un.limbs[bn - 1u] >> shift;
        }
        rOut->count = bn;
        ch_bi_normalize(rOut);
    }
    ch_bigint_buf_free(&vn);
    ch_bigint_buf_free(&un);
    return 1;
#else
    /* Portable binary long division fallback */
    if (qOut != NULL) {
        if (!ch_bi_reserve(qOut, an)) return 0;
        memset(qOut->limbs, 0, (size_t)an * 8u);
    }
    ChBigIntBuf r;
    ch_bigint_buf_init(&r);
    if (!ch_bi_reserve(&r, bn + 1u)) return 0;
    const uint32_t totalBits = an * 64u;
    for (uint32_t bi = totalBits; bi > 0u; bi--) {
        const uint32_t bitIdx = bi - 1u;
        const uint32_t wordIdx = bitIdx >> 6;
        const uint32_t bitOff = bitIdx & 63u;
        uint64_t carry = (a[wordIdx] >> bitOff) & 1u;
        for (uint32_t k = 0u; k < r.count; k++) {
            uint64_t nextC = r.limbs[k] >> 63;
            r.limbs[k] = (r.limbs[k] << 1) | carry;
            carry = nextC;
        }
        if (carry != 0u) {
            if (!ch_bi_reserve(&r, r.count + 1u)) { ch_bigint_buf_free(&r); return 0; }
            r.limbs[r.count++] = carry;
        }
        if (ch_bi_cmp_mag(r.limbs, r.count, b, bn) >= 0) {
            (void)ch_bi_sub_mag(r.limbs, r.count, b, bn, &r);
            if (qOut != NULL) qOut->limbs[wordIdx] |= (1ULL << bitOff);
        }
    }
    if (qOut != NULL) { qOut->count = an; ch_bi_normalize(qOut); }
    if (rOut != NULL) {
        if (!ch_bi_reserve(rOut, r.count)) { ch_bigint_buf_free(&r); return 0; }
        if (r.count > 0u) memcpy(rOut->limbs, r.limbs, (size_t)r.count * 8u);
        rOut->count = r.count;
        ch_bi_normalize(rOut);
    }
    ch_bigint_buf_free(&r);
    return 1;
#endif
}

/* ---- Signed operations ---- */

static int ch_bi_add_signed(
    const uint64_t *a, uint32_t an, uint8_t aNeg,
    const uint64_t *b, uint32_t bn, uint8_t bNeg,
    ChBigIntBuf *out
) {
    if (aNeg == bNeg) {
        if (!ch_bi_add_mag(a, an, b, bn, out)) return 0;
        out->isNeg = out->count > 0u ? aNeg : 0u;
        return 1;
    }
    const int cmp = ch_bi_cmp_mag(a, an, b, bn);
    if (cmp == 0) {
        out->count = 0u;
        out->isNeg = 0u;
        return 1;
    }
    if (cmp > 0) {
        if (!ch_bi_sub_mag(a, an, b, bn, out)) return 0;
        out->isNeg = out->count > 0u ? aNeg : 0u;
        return 1;
    }
    if (!ch_bi_sub_mag(b, bn, a, an, out)) return 0;
    out->isNeg = out->count > 0u ? bNeg : 0u;
    return 1;
}

static int ch_bi_to_twos(const uint64_t *a, uint32_t an, uint8_t isNeg, uint32_t words, ChBigIntBuf *out) {
    if (!ch_bi_reserve(out, words)) return 0;
    const uint32_t copyN = an < words ? an : words;
    if (copyN > 0u) memcpy(out->limbs, a, (size_t)copyN * 8u);
    if (copyN < words) memset(out->limbs + copyN, 0, (size_t)(words - copyN) * 8u);
    if (isNeg) {
        uint64_t carry = 1u;
        for (uint32_t i = 0u; i < words; i++) {
            const uint64_t inv = ~out->limbs[i];
            const uint64_t s = inv + carry;
            carry = s < inv ? 1u : 0u;
            out->limbs[i] = s;
        }
    }
    out->count = words;
    out->isNeg = 0u;
    return 1;
}

static int ch_bi_from_twos_inplace(ChBigIntBuf *b, uint8_t isNeg) {
    if (!isNeg) {
        b->isNeg = 0u;
        ch_bi_normalize(b);
        return 1;
    }
    uint64_t carry = 1u;
    for (uint32_t i = 0u; i < b->count; i++) {
        const uint64_t inv = ~b->limbs[i];
        const uint64_t s = inv + carry;
        carry = s < inv ? 1u : 0u;
        b->limbs[i] = s;
    }
    if (carry != 0u) {
        if (!ch_bi_reserve(b, b->count + 1u)) return 0;
        b->limbs[b->count++] = carry;
    }
    b->isNeg = 1u;
    ch_bi_normalize(b);
    return 1;
}

static int ch_bi_shift_left(const uint64_t *a, uint32_t an, uint8_t isNeg, uint32_t bits, ChBigIntBuf *out) {
    if (an == 0u) { out->count = 0u; out->isNeg = 0u; return 1; }
    if (bits == 0u) {
        if (!ch_bi_reserve(out, an)) return 0;
        memcpy(out->limbs, a, (size_t)an * 8u);
        out->count = an;
        out->isNeg = isNeg;
        return 1;
    }
    const uint32_t wordShift = bits >> 6;
    const uint32_t bitShift = bits & 63u;
    const uint32_t outCount = an + wordShift + (bitShift != 0u ? 1u : 0u);
    if (!ch_bi_reserve(out, outCount)) return 0;
    if (wordShift > 0u) memset(out->limbs, 0, (size_t)wordShift * 8u);
    if (bitShift == 0u) {
        memcpy(out->limbs + wordShift, a, (size_t)an * 8u);
    } else {
        uint64_t carry = 0u;
        for (uint32_t i = 0u; i < an; i++) {
            out->limbs[i + wordShift] = (a[i] << bitShift) | carry;
            carry = a[i] >> (64u - bitShift);
        }
        out->limbs[an + wordShift] = carry;
    }
    out->count = outCount;
    out->isNeg = isNeg;
    ch_bi_normalize(out);
    return 1;
}

static int ch_bi_shift_right(const uint64_t *a, uint32_t an, uint8_t isNeg, uint32_t bits, ChBigIntBuf *out) {
    if (an == 0u) { out->count = 0u; out->isNeg = 0u; return 1; }
    if (bits == 0u) {
        if (!ch_bi_reserve(out, an)) return 0;
        memcpy(out->limbs, a, (size_t)an * 8u);
        out->count = an;
        out->isNeg = isNeg;
        return 1;
    }
    const uint32_t wordShift = bits >> 6;
    const uint32_t bitShift = bits & 63u;
    if (wordShift >= an) {
        if (isNeg) {
            if (!ch_bi_reserve(out, 1u)) return 0;
            out->limbs[0] = 1u;
            out->count = 1u;
            out->isNeg = 1u;
        } else {
            out->count = 0u;
            out->isNeg = 0u;
        }
        return 1;
    }
    int shiftedRem = 0;
    if (isNeg) {
        for (uint32_t i = 0u; i < wordShift; i++) {
            if (a[i] != 0u) { shiftedRem = 1; break; }
        }
        if (!shiftedRem && bitShift > 0u) {
            const uint64_t mask = (1ULL << bitShift) - 1u;
            if ((a[wordShift] & mask) != 0u) shiftedRem = 1;
        }
    }
    const uint32_t newCount = an - wordShift;
    if (!ch_bi_reserve(out, newCount + 1u)) return 0;
    if (bitShift == 0u) {
        memcpy(out->limbs, a + wordShift, (size_t)newCount * 8u);
    } else {
        for (uint32_t i = 0u; i < newCount; i++) {
            const uint64_t lo = a[i + wordShift] >> bitShift;
            const uint64_t hi = (i + wordShift + 1u < an) ? (a[i + wordShift + 1u] << (64u - bitShift)) : 0u;
            out->limbs[i] = lo | hi;
        }
    }
    out->count = newCount;
    out->isNeg = isNeg;
    ch_bi_normalize(out);
    if (isNeg && shiftedRem) {
        uint64_t carry = 1u;
        for (uint32_t i = 0u; i < out->count && carry != 0u; i++) {
            const uint64_t s = out->limbs[i] + carry;
            carry = s < out->limbs[i] ? 1u : 0u;
            out->limbs[i] = s;
        }
        if (carry != 0u) out->limbs[out->count++] = carry;
        out->isNeg = 1u;
    }
    return 1;
}

/* ---- Direct read/compare/conversion exports ---- */

int ch_bigint_is_cell(const uint8_t *cage, uint64_t val) {
    ChBigIntView v;
    return ch_bi_read_view(cage, val, &v);
}

int ch_bigint_equals(const uint8_t *cage, uint64_t a, uint64_t b) {
    ChBigIntView va, vb;
    if (!ch_bi_read_view(cage, a, &va)) return 0;
    if (a == b) return 1;
    if (!ch_bi_read_view(cage, b, &vb)) return 0;
    if (va.isNeg != vb.isNeg || va.count != vb.count) return 0;
    if (va.count == 0u) return 1;
    return memcmp(va.limbBytes, vb.limbBytes, (size_t)va.count * 8u) == 0;
}

int ch_bigint_compare(const uint8_t *cage, uint64_t a, uint64_t b) {
    ChBigIntView va, vb;
    if (!ch_bi_read_view(cage, a, &va) || !ch_bi_read_view(cage, b, &vb)) return 0;
    if (va.isNeg != vb.isNeg) return va.isNeg ? -1 : 1;
    if (va.count != vb.count) {
        int mag = va.count < vb.count ? -1 : 1;
        return va.isNeg ? -mag : mag;
    }
    for (uint32_t i = va.count; i > 0u; i--) {
        const uint64_t la = ch_bi_view_limb(&va, i - 1u);
        const uint64_t lb = ch_bi_view_limb(&vb, i - 1u);
        if (la != lb) {
            int mag = la < lb ? -1 : 1;
            return va.isNeg ? -mag : mag;
        }
    }
    return 0;
}

int ch_bigint_to_int64(const uint8_t *cage, uint64_t val, int64_t *out) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, val, &v)) return 0;
    if (v.count == 0u) { *out = 0; return 1; }
    if (v.count > 1u) return 0;
    const uint64_t mag = ch_bi_view_limb(&v, 0u);
    if (v.isNeg) {
        const uint64_t minMag = 1ULL << 63;
        if (mag > minMag) return 0;
        if (mag == minMag) { *out = INT64_MIN; return 1; }
        *out = -(int64_t)mag;
        return 1;
    }
    if (mag > (uint64_t)INT64_MAX) return 0;
    *out = (int64_t)mag;
    return 1;
}

int ch_bigint_to_uint64(const uint8_t *cage, uint64_t val, uint64_t *out) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, val, &v)) return 0;
    if (v.isNeg) return 0;
    if (v.count == 0u) { *out = 0u; return 1; }
    if (v.count > 1u) return 0;
    *out = ch_bi_view_limb(&v, 0u);
    return 1;
}

uint64_t ch_bigint_to_uint64_trunc(const uint8_t *cage, uint64_t val) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, val, &v) || v.count == 0u) return 0u;
    const uint64_t low = ch_bi_view_limb(&v, 0u);
    return v.isNeg ? (0ULL - low) : low;
}

double ch_bigint_to_double(const uint8_t *cage, uint64_t val) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, val, &v) || v.count == 0u) return 0.0;
    double acc = 0.0;
    const double scale = 18446744073709551616.0; /* 2^64 */
    for (uint32_t i = v.count; i > 0u; i--) {
        acc = acc * scale + (double)ch_bi_view_limb(&v, i - 1u);
    }
    return v.isNeg ? -acc : acc;
}

int ch_bigint_compare_double(const uint8_t *cage, uint64_t biVal, double d, int *outCmp) {
    if (isnan(d)) return 0;
    ChBigIntView v;
    if (!ch_bi_read_view(cage, biVal, &v)) return 0;
    if (isinf(d)) { *outCmp = d > 0.0 ? -1 : 1; return 1; }
    if (d == 0.0) {
        *outCmp = (v.count == 0u) ? 0 : (v.isNeg ? -1 : 1);
        return 1;
    }
    const int dNeg = d < 0.0 ? 1 : 0;
    if (v.count == 0u) { *outCmp = dNeg ? 1 : -1; return 1; }
    if ((int)v.isNeg != dNeg) { *outCmp = v.isNeg ? -1 : 1; return 1; }

    const double absD = fabs(d);
    const double floorD = floor(absD);
    const int hasFrac = absD != floorD;
    uint64_t bits = 0u;
    memcpy(&bits, &floorD, 8u);
    const int exp = (int)((bits >> 52) & 0x7FFu) - 1023;
    const uint64_t mant = (bits & 0x000FFFFFFFFFFFFFULL) | 0x0010000000000000ULL;

    ChBigIntBuf pBuf, dBuf;
    ch_bigint_buf_init(&pBuf);
    ch_bigint_buf_init(&dBuf);
    (void)ch_bi_load_buf(&v, &pBuf);
    if (floorD == 0.0) {
        dBuf.count = 0u;
    } else if (exp >= 52) {
        (void)ch_bi_shift_left(&mant, 1u, 0u, (uint32_t)(exp - 52), &dBuf);
    } else {
        const uint64_t sh = mant >> (52 - exp);
        if (sh != 0u) { dBuf.limbs[0] = sh; dBuf.count = 1u; }
    }
    int magCmp = ch_bi_cmp_mag(pBuf.limbs, pBuf.count, dBuf.limbs, dBuf.count);
    if (magCmp == 0 && hasFrac) magCmp = -1;
    ch_bigint_buf_free(&pBuf);
    ch_bigint_buf_free(&dBuf);
    *outCmp = v.isNeg ? -magCmp : magCmp;
    return 1;
}

int ch_bigint_equals_double(const uint8_t *cage, uint64_t biVal, double d) {
    if (!isfinite(d) || trunc(d) != d) return 0;
    int cmp = 0;
    return ch_bigint_compare_double(cage, biVal, d, &cmp) && cmp == 0;
}

/* ---- Buffered operations ---- */

ChBigIntStatus ch_bigint_from_double_buf(double d, ChBigIntBuf *out) {
    if (!isfinite(d) || trunc(d) != d) return CH_BI_ERR_RANGE;
    if (d == 0.0) { out->count = 0u; out->isNeg = 0u; return CH_BI_OK; }
    const uint8_t neg = d < 0.0 ? 1u : 0u;
    const double absD = fabs(d);
    uint64_t bits = 0u;
    memcpy(&bits, &absD, 8u);
    const int exp = (int)((bits >> 52) & 0x7FFu) - 1023;
    const uint64_t mant = (bits & 0x000FFFFFFFFFFFFFULL) | 0x0010000000000000ULL;
    if (exp >= 52) {
        if (!ch_bi_shift_left(&mant, 1u, neg, (uint32_t)(exp - 52), out)) return CH_BI_ERR_OOM;
    } else {
        if (!ch_bi_reserve(out, 1u)) return CH_BI_ERR_OOM;
        out->limbs[0] = mant >> (52 - exp);
        out->count = 1u;
        out->isNeg = neg;
        ch_bi_normalize(out);
    }
    return CH_BI_OK;
}

ChBigIntStatus ch_bigint_unary_op_buf(const uint8_t *cage, uint32_t op, uint64_t val, ChBigIntBuf *out) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, val, &v)) return CH_BI_ERR_TYPE;
    ChBigIntBuf a;
    ch_bigint_buf_init(&a);
    if (!ch_bi_load_buf(&v, &a)) return CH_BI_ERR_OOM;
    const uint64_t one = 1u;
    ChBigIntStatus st = CH_BI_OK;
    if (op == (uint32_t)CH_OP_NEG) {
        if (!ch_bi_reserve(out, a.count)) { st = CH_BI_ERR_OOM; }
        else {
            if (a.count > 0u) memcpy(out->limbs, a.limbs, (size_t)a.count * 8u);
            out->count = a.count;
            out->isNeg = a.count > 0u ? (uint8_t)!a.isNeg : 0u;
        }
    } else if (op == (uint32_t)CH_OP_BIT_NOT) {
        if (!ch_bi_add_signed(a.limbs, a.count, a.isNeg, &one, 1u, 0u, out)) { st = CH_BI_ERR_OOM; }
        else if (out->count > 0u) { out->isNeg = (uint8_t)!out->isNeg; }
    } else if (op == (uint32_t)CH_OP_INC_REG) {
        if (!ch_bi_add_signed(a.limbs, a.count, a.isNeg, &one, 1u, 0u, out)) st = CH_BI_ERR_OOM;
    } else if (op == (uint32_t)CH_OP_DEC_REG) {
        if (!ch_bi_add_signed(a.limbs, a.count, a.isNeg, &one, 1u, 1u, out)) st = CH_BI_ERR_OOM;
    } else {
        st = CH_BI_ERR_TYPE;
    }
    ch_bigint_buf_free(&a);
    return st;
}

ChBigIntStatus ch_bigint_binary_op_buf(const uint8_t *cage, uint32_t op, uint64_t lhs, uint64_t rhs, ChBigIntBuf *out) {
    ChBigIntView va, vb;
    if (!ch_bi_read_view(cage, lhs, &va) || !ch_bi_read_view(cage, rhs, &vb)) return CH_BI_ERR_TYPE;
    if (op == (uint32_t)CH_OP_USHR) return CH_BI_ERR_TYPE;

    ChBigIntBuf a, b;
    ch_bigint_buf_init(&a);
    ch_bigint_buf_init(&b);
    if (!ch_bi_load_buf(&va, &a) || !ch_bi_load_buf(&vb, &b)) {
        ch_bigint_buf_free(&a);
        ch_bigint_buf_free(&b);
        return CH_BI_ERR_OOM;
    }

    ChBigIntStatus st = CH_BI_OK;
    switch (op) {
        case CH_OP_ADD:
            if (!ch_bi_add_signed(a.limbs, a.count, a.isNeg, b.limbs, b.count, b.isNeg, out)) st = CH_BI_ERR_OOM;
            break;
        case CH_OP_SUB:
            if (!ch_bi_add_signed(a.limbs, a.count, a.isNeg, b.limbs, b.count, b.count > 0u ? (uint8_t)!b.isNeg : 0u, out)) st = CH_BI_ERR_OOM;
            break;
        case CH_OP_MUL:
            if (a.count + b.count > CH_BIGINT_MAX_LIMBS + 1u) { st = CH_BI_ERR_RANGE; break; }
            if (!ch_bi_mul_mag(a.limbs, a.count, b.limbs, b.count, out)) { st = CH_BI_ERR_OOM; break; }
            out->isNeg = (out->count > 0u && a.isNeg != b.isNeg) ? 1u : 0u;
            break;
        case CH_OP_DIV:
            if (b.count == 0u) { st = CH_BI_ERR_DIV_ZERO; break; }
            if (!ch_bi_divmod_mag(a.limbs, a.count, b.limbs, b.count, out, NULL)) { st = CH_BI_ERR_OOM; break; }
            out->isNeg = (out->count > 0u && a.isNeg != b.isNeg) ? 1u : 0u;
            break;
        case CH_OP_MOD:
            if (b.count == 0u) { st = CH_BI_ERR_DIV_ZERO; break; }
            if (!ch_bi_divmod_mag(a.limbs, a.count, b.limbs, b.count, NULL, out)) { st = CH_BI_ERR_OOM; break; }
            out->isNeg = (out->count > 0u && a.isNeg) ? 1u : 0u;
            break;
        case CH_OP_BIT_AND:
        case CH_OP_BIT_OR:
        case CH_OP_BIT_XOR: {
            const uint32_t words = (a.count > b.count ? a.count : b.count) + 1u;
            ChBigIntBuf wa, wb;
            ch_bigint_buf_init(&wa);
            ch_bigint_buf_init(&wb);
            if (!ch_bi_to_twos(a.limbs, a.count, a.isNeg, words, &wa) ||
                !ch_bi_to_twos(b.limbs, b.count, b.isNeg, words, &wb) ||
                !ch_bi_reserve(out, words + 1u)) {
                ch_bigint_buf_free(&wa);
                ch_bigint_buf_free(&wb);
                st = CH_BI_ERR_OOM;
                break;
            }
            uint8_t negRes;
            if (op == (uint32_t)CH_OP_BIT_AND) {
                for (uint32_t i = 0u; i < words; i++) out->limbs[i] = wa.limbs[i] & wb.limbs[i];
                negRes = (a.isNeg && b.isNeg) ? 1u : 0u;
            } else if (op == (uint32_t)CH_OP_BIT_OR) {
                for (uint32_t i = 0u; i < words; i++) out->limbs[i] = wa.limbs[i] | wb.limbs[i];
                negRes = (a.isNeg || b.isNeg) ? 1u : 0u;
            } else {
                for (uint32_t i = 0u; i < words; i++) out->limbs[i] = wa.limbs[i] ^ wb.limbs[i];
                negRes = (a.isNeg != b.isNeg) ? 1u : 0u;
            }
            out->count = words;
            if (!ch_bi_from_twos_inplace(out, negRes)) st = CH_BI_ERR_OOM;
            ch_bigint_buf_free(&wa);
            ch_bigint_buf_free(&wb);
            break;
        }
        case CH_OP_SHL:
        case CH_OP_SHR: {
            int64_t shift64 = 0;
            if (!ch_bigint_to_int64(cage, rhs, &shift64) ||
                shift64 > (int64_t)CH_BIGINT_MAX_BITS || shift64 < -(int64_t)CH_BIGINT_MAX_BITS) {
                st = CH_BI_ERR_RANGE;
                break;
            }
            const int doLeft = (op == (uint32_t)CH_OP_SHL) ? (shift64 >= 0) : (shift64 < 0);
            const uint32_t amt = (uint32_t)(shift64 >= 0 ? shift64 : -shift64);
            if (doLeft) {
                if (!ch_bi_shift_left(a.limbs, a.count, a.isNeg, amt, out)) st = CH_BI_ERR_OOM;
            } else {
                if (!ch_bi_shift_right(a.limbs, a.count, a.isNeg, amt, out)) st = CH_BI_ERR_OOM;
            }
            break;
        }
        default:
            st = CH_BI_ERR_TYPE;
            break;
    }

    ch_bigint_buf_free(&a);
    ch_bigint_buf_free(&b);
    return st;
}

ChBigIntStatus ch_bigint_pow_buf(const uint8_t *cage, uint64_t baseVal, uint64_t expVal, ChBigIntBuf *out) {
    ChBigIntView vb, ve;
    if (!ch_bi_read_view(cage, baseVal, &vb) || !ch_bi_read_view(cage, expVal, &ve)) return CH_BI_ERR_TYPE;
    if (ve.isNeg) return CH_BI_ERR_RANGE;
    if (ve.count == 0u) {
        out->limbs[0] = 1u; out->count = 1u; out->isNeg = 0u;
        return CH_BI_OK;
    }
    if (vb.count == 0u) {
        out->count = 0u; out->isNeg = 0u;
        return CH_BI_OK;
    }
    if (vb.count == 1u && ch_bi_view_limb(&vb, 0u) == 1u) {
        const uint64_t e0 = ch_bi_view_limb(&ve, 0u);
        out->limbs[0] = 1u; out->count = 1u;
        out->isNeg = (vb.isNeg && (e0 & 1u) != 0u) ? 1u : 0u;
        return CH_BI_OK;
    }
    uint64_t e = 0u;
    if (!ch_bigint_to_uint64(cage, expVal, &e) || e > (uint64_t)CH_BIGINT_MAX_BITS) return CH_BI_ERR_RANGE;

    ChBigIntBuf cur, tmp;
    ch_bigint_buf_init(&cur);
    ch_bigint_buf_init(&tmp);
    if (!ch_bi_load_buf(&vb, &cur)) return CH_BI_ERR_OOM;

    out->limbs[0] = 1u; out->count = 1u; out->isNeg = 0u;
    ChBigIntStatus st = CH_BI_OK;
    uint64_t n = e;
    while (n > 0u) {
        if ((n & 1u) != 0u) {
            if (!ch_bi_mul_mag(out->limbs, out->count, cur.limbs, cur.count, &tmp)) { st = CH_BI_ERR_OOM; break; }
            const uint8_t neg = (tmp.count > 0u && out->isNeg != cur.isNeg) ? 1u : 0u;
            if (!ch_bi_reserve(out, tmp.count)) { st = CH_BI_ERR_OOM; break; }
            if (tmp.count > 0u) memcpy(out->limbs, tmp.limbs, (size_t)tmp.count * 8u);
            out->count = tmp.count;
            out->isNeg = neg;
        }
        n >>= 1;
        if (n > 0u) {
            if (!ch_bi_mul_mag(cur.limbs, cur.count, cur.limbs, cur.count, &tmp)) { st = CH_BI_ERR_OOM; break; }
            if (tmp.count > CH_BIGINT_MAX_LIMBS) { st = CH_BI_ERR_RANGE; break; }
            if (!ch_bi_reserve(&cur, tmp.count)) { st = CH_BI_ERR_OOM; break; }
            if (tmp.count > 0u) memcpy(cur.limbs, tmp.limbs, (size_t)tmp.count * 8u);
            cur.count = tmp.count;
            cur.isNeg = 0u;
        }
    }
    ch_bigint_buf_free(&cur);
    ch_bigint_buf_free(&tmp);
    return st;
}

ChBigIntStatus ch_bigint_as_int_n_buf(const uint8_t *cage, uint64_t biVal, uint64_t bitsU64, int isSigned, ChBigIntBuf *out) {
    ChBigIntView v;
    if (!ch_bi_read_view(cage, biVal, &v)) return CH_BI_ERR_TYPE;
    if (bitsU64 == 0u) { out->count = 0u; out->isNeg = 0u; return CH_BI_OK; }
    if (!isSigned) {
        if (!v.isNeg && bitsU64 >= (uint64_t)v.count * 64ULL) {
            return ch_bi_load_buf(&v, out) ? CH_BI_OK : CH_BI_ERR_OOM;
        }
    } else {
        if (bitsU64 > (uint64_t)v.count * 64ULL) {
            return ch_bi_load_buf(&v, out) ? CH_BI_OK : CH_BI_ERR_OOM;
        }
    }
    if (bitsU64 > (uint64_t)CH_BIGINT_MAX_BITS) return CH_BI_ERR_RANGE;
    const uint32_t bits = (uint32_t)bitsU64;
    const uint32_t words = (bits + 63u) >> 6;
    ChBigIntBuf a;
    ch_bigint_buf_init(&a);
    if (!ch_bi_load_buf(&v, &a) || !ch_bi_to_twos(a.limbs, a.count, a.isNeg, words, out)) {
        ch_bigint_buf_free(&a);
        return CH_BI_ERR_OOM;
    }
    ch_bigint_buf_free(&a);
    const uint32_t remBits = bits & 63u;
    if (!isSigned) {
        if (remBits != 0u) out->limbs[words - 1u] &= (1ULL << remBits) - 1u;
        out->isNeg = 0u;
        ch_bi_normalize(out);
        return CH_BI_OK;
    }
    uint8_t signBit;
    if (remBits != 0u) {
        signBit = (out->limbs[words - 1u] & (1ULL << (remBits - 1u))) != 0u ? 1u : 0u;
        const uint64_t mask = (1ULL << remBits) - 1u;
        if (signBit) out->limbs[words - 1u] |= ~mask;
        else out->limbs[words - 1u] &= mask;
    } else {
        signBit = (out->limbs[words - 1u] >> 63) != 0u ? 1u : 0u;
    }
    return ch_bi_from_twos_inplace(out, signBit) ? CH_BI_OK : CH_BI_ERR_OOM;
}

/* ---- JS whitespace helper for BigInt parsing ---- */

static inline size_t ch_bi_ws_len(const uint8_t *s, size_t len, size_t pos) {
    const uint8_t b0 = s[pos];
    if (b0 < 0x80u) return (b0 == 0x20u || (b0 >= 0x09u && b0 <= 0x0Du)) ? 1u : 0u;
    if (b0 == 0xC2u && pos + 1u < len && s[pos + 1u] == 0xA0u) return 2u;
    if (b0 >= 0xE1u && b0 <= 0xEFu && pos + 2u < len) {
        const uint32_t cp = ((uint32_t)(b0 & 0x0Fu) << 12) |
                            ((uint32_t)(s[pos + 1u] & 0x3Fu) << 6) |
                            (uint32_t)(s[pos + 2u] & 0x3Fu);
        if (cp == 0x1680u || (cp >= 0x2000u && cp <= 0x200Au) ||
            cp == 0x2028u || cp == 0x2029u || cp == 0x202Fu ||
            cp == 0x205Fu || cp == 0x3000u || cp == 0xFEFFu) {
            return 3u;
        }
    }
    return 0u;
}

ChBigIntStatus ch_bigint_parse_bytes_buf(const uint8_t *bytes, size_t len, ChBigIntBuf *out) {
    out->count = 0u;
    out->isNeg = 0u;
    size_t start = 0u, end = len;
    while (start < end) {
        size_t w = ch_bi_ws_len(bytes, end, start);
        if (w == 0u) break;
        start += w;
    }
    while (end > start) {
        if (ch_bi_ws_len(bytes, end, end - 1u) == 1u) end -= 1u;
        else if (end - start >= 2u && ch_bi_ws_len(bytes, end, end - 2u) == 2u) end -= 2u;
        else if (end - start >= 3u && ch_bi_ws_len(bytes, end, end - 3u) == 3u) end -= 3u;
        else break;
    }
    if (start == end) return CH_BI_OK;

    uint8_t isNeg = 0u;
    int hasSign = 0;
    if (bytes[start] == '-') { isNeg = 1u; hasSign = 1; start++; }
    else if (bytes[start] == '+') { hasSign = 1; start++; }

    uint32_t radix = 10u;
    if (!hasSign && start + 1u < end && bytes[start] == '0') {
        const uint8_t c1 = bytes[start + 1u];
        if (c1 == 'x' || c1 == 'X') { radix = 16u; start += 2u; }
        else if (c1 == 'b' || c1 == 'B') { radix = 2u; start += 2u; }
        else if (c1 == 'o' || c1 == 'O') { radix = 8u; start += 2u; }
    }
    if (start >= end) return CH_BI_ERR_SYNTAX;

    /* Chunk digits into uint64_t blocks (19 decimal, 16 hex, 21 octal, 64 binary digits per multiply). */
    const uint32_t chunkMax = (radix == 16u) ? 16u : (radix == 10u ? 19u : (radix == 8u ? 21u : 64u));
    size_t i = start;
    while (i < end) {
        uint64_t chunkVal = 0u;
        uint64_t chunkMul = 1u;
        uint32_t chunkLen = 0u;
        while (i < end && chunkLen < chunkMax) {
            const uint8_t c = bytes[i];
            uint32_t d;
            if (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
            else if (c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10);
            else if (c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10);
            else return CH_BI_ERR_SYNTAX;
            if (d >= radix) return CH_BI_ERR_SYNTAX;
            chunkVal = chunkVal * (uint64_t)radix + (uint64_t)d;
            chunkMul *= (uint64_t)radix;
            chunkLen++;
            i++;
        }
        if (out->count == 0u) {
            if (chunkVal != 0u) {
                out->limbs[0] = chunkVal;
                out->count = 1u;
            }
            continue;
        }
        if (radix == 16u && chunkLen == 16u) {
            if (!ch_bi_reserve(out, out->count + 1u)) return CH_BI_ERR_OOM;
            memmove(out->limbs + 1u, out->limbs, (size_t)out->count * 8u);
            out->limbs[0] = chunkVal;
            out->count++;
        } else if (radix == 2u && chunkLen == 64u) {
            if (!ch_bi_reserve(out, out->count + 1u)) return CH_BI_ERR_OOM;
            memmove(out->limbs + 1u, out->limbs, (size_t)out->count * 8u);
            out->limbs[0] = chunkVal;
            out->count++;
        } else {
            uint64_t carry = chunkVal;
            for (uint32_t k = 0u; k < out->count; k++) {
                uint64_t hi, lo;
                ch_mul64_full(out->limbs[k], chunkMul, &hi, &lo);
                const uint64_t s = lo + carry;
                const uint64_t c1 = s < lo ? 1u : 0u;
                out->limbs[k] = s;
                carry = hi + c1;
            }
            if (carry != 0u) {
                if (!ch_bi_reserve(out, out->count + 1u)) return CH_BI_ERR_OOM;
                out->limbs[out->count++] = carry;
            }
        }
    }
    out->isNeg = out->count > 0u ? isNeg : 0u;
    ch_bi_normalize(out);
    return CH_BI_OK;
}

/* ---- Formatting to string (radix 2..36) ---- */

const char *ch_bigint_to_string(
    const uint8_t *cage,
    uint64_t biVal,
    int radix,
    char *stackBuf,
    size_t stackCap,
    char **outHeapBuf,
    size_t *outLen
) {
    static const char kDigits[37] = "0123456789abcdefghijklmnopqrstuvwxyz";
    *outHeapBuf = NULL;
    ChBigIntView v;
    if (!ch_bi_read_view(cage, biVal, &v) || v.count == 0u) {
        if (stackCap >= 1u) { stackBuf[0] = '0'; *outLen = 1u; return stackBuf; }
        char *h = (char *)malloc(1u);
        if (h == NULL) return NULL;
        h[0] = '0'; *outHeapBuf = h; *outLen = 1u; return h;
    }
    if (radix < 2) radix = 2;
    if (radix > 36) radix = 36;

    /* Fast single-limb path (<= 65 chars even in base 2). */
    if (v.count == 1u) {
        char tmp[72];
        size_t pos = sizeof(tmp);
        uint64_t x = ch_bi_view_limb(&v, 0u);
        const uint64_t r = (uint64_t)radix;
        while (x > 0u) {
            tmp[--pos] = kDigits[x % r];
            x /= r;
        }
        if (v.isNeg) tmp[--pos] = '-';
        const size_t len = sizeof(tmp) - pos;
        char *dst = (len <= stackCap) ? stackBuf : (char *)malloc(len);
        if (dst == NULL) return NULL;
        if (dst != stackBuf) *outHeapBuf = dst;
        memcpy(dst, tmp + pos, len);
        *outLen = len;
        return dst;
    }

    /* Upper bound on output bytes: base 2 uses 64 chars/limb + sign. */
    const uint32_t bitsPerDigit = (radix >= 32) ? 5u : (radix >= 16 ? 4u : (radix >= 8 ? 3u : (radix >= 4 ? 2u : 1u)));
    const size_t maxChars = ((size_t)v.count * 64u + bitsPerDigit - 1u) / bitsPerDigit + 4u;
    char *buf = (maxChars <= stackCap) ? stackBuf : (char *)malloc(maxChars);
    if (buf == NULL) return NULL;
    if (buf != stackBuf) *outHeapBuf = buf;

    size_t pos = maxChars;

    /* Power-of-two fast path: direct bit extraction, zero divisions! */
    if ((radix & (radix - 1)) == 0) {
        const uint32_t shift = (radix == 2) ? 1u : (radix == 4 ? 2u : (radix == 8 ? 3u : (radix == 16 ? 4u : 5u)));
        const uint32_t mask = (uint32_t)radix - 1u;
        uint32_t bitBuf = 0u;
        uint32_t bitCnt = 0u;
        for (uint32_t i = 0u; i < v.count; i++) {
            uint64_t w = ch_bi_view_limb(&v, i);
            uint32_t rem = 64u;
            if (i + 1u == v.count) {
                /* Emit only significant bits of the top limb. */
                while (w > 0u || bitCnt > 0u) {
                    if (bitCnt < shift && rem > 0u) {
                        while (bitCnt < shift && w > 0u) {
                            bitBuf |= (uint32_t)((w & 1u) << bitCnt);
                            w >>= 1;
                            bitCnt++;
                            rem--;
                        }
                    }
                    buf[--pos] = kDigits[bitBuf & mask];
                    bitBuf >>= shift;
                    bitCnt = (bitCnt >= shift) ? (bitCnt - shift) : 0u;
                    if (w == 0u && bitBuf == 0u) break;
                }
            } else {
                while (rem > 0u) {
                    while (bitCnt < shift && rem > 0u) {
                        bitBuf |= (uint32_t)((w & 1u) << bitCnt);
                        w >>= 1;
                        bitCnt++;
                        rem--;
                    }
                    if (bitCnt >= shift) {
                        buf[--pos] = kDigits[bitBuf & mask];
                        bitBuf >>= shift;
                        bitCnt -= shift;
                    }
                }
            }
        }
        while (pos < maxChars - 1u && buf[pos] == '0') pos++;
    } else {
        /* Chunked division by max power of radix fitting in uint64_t (e.g. 10^19 for decimal). */
        uint64_t chunkBase = (uint64_t)radix;
        uint32_t chunkDigits = 1u;
        const uint64_t limit = UINT64_MAX / (uint64_t)radix;
        while (chunkBase <= limit) {
            chunkBase *= (uint64_t)radix;
            chunkDigits++;
        }

        ChBigIntBuf cur;
        ch_bigint_buf_init(&cur);
        if (!ch_bi_load_buf(&v, &cur)) {
            if (*outHeapBuf != NULL) { free(*outHeapBuf); *outHeapBuf = NULL; }
            return NULL;
        }

        const uint64_t r = (uint64_t)radix;
        while (cur.count > 0u) {
            uint64_t rem = 0u;
            for (uint32_t i = cur.count; i > 0u; i--) {
                cur.limbs[i - 1u] = ch_div128_64(rem, cur.limbs[i - 1u], chunkBase, &rem);
            }
            ch_bi_normalize(&cur);
            if (cur.count > 0u) {
                for (uint32_t d = 0u; d < chunkDigits; d++) {
                    buf[--pos] = kDigits[rem % r];
                    rem /= r;
                }
            } else {
                while (rem > 0u) {
                    buf[--pos] = kDigits[rem % r];
                    rem /= r;
                }
            }
        }
        ch_bigint_buf_free(&cur);
    }

    if (v.isNeg) buf[--pos] = '-';
    const size_t len = maxChars - pos;
    if (pos > 0u) memmove(buf, buf + pos, len);
    *outLen = len;
    return buf;
}

/* ---- Nursery-bump fast path for C interpreter ---- */

static inline int ch_bi_alloc_nursery(ChVmState *vm, const ChBigIntBuf *res, uint64_t *outVal) {
    if (vm->gcStress != 0u) return 0;
    const uint32_t bytes = (uint32_t)((sizeof(ChBigIntCell) + (size_t)res->count * 8u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + bytes > vm->nurseryEnd || off + bytes < off) return 0;
    vm->nurseryPtr = off + bytes;
    ChBigIntCell cell;
    cell.header.kind = (uint8_t)CH_CELL_BIGINT;
    cell.header.flags = vm->allocFlags;
    cell.header.aux = res->isNeg ? 1u : 0u;
    cell.header.extra = res->count;
    uint8_t *dst = vm->cageBase + off;
    memcpy(dst, &cell, sizeof(cell));
    if (res->count > 0u) {
        memcpy(dst + sizeof(ChBigIntCell), res->limbs, (size_t)res->count * 8u);
    }
    *outVal = CH_PTAG_CELL | (uint64_t)off;
    return 1;
}

int ch_bigint_op_fast(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    const uint8_t *cage = vm->cageBase;
    if (op == (uint32_t)CH_OP_LT || op == (uint32_t)CH_OP_LE ||
        op == (uint32_t)CH_OP_GT || op == (uint32_t)CH_OP_GE) {
        if (!ch_bigint_is_cell(cage, lhs) || !ch_bigint_is_cell(cage, rhs)) return 0;
        const int cmp = ch_bigint_compare(cage, lhs, rhs);
        int ok;
        if (op == (uint32_t)CH_OP_LT) ok = cmp < 0;
        else if (op == (uint32_t)CH_OP_LE) ok = cmp <= 0;
        else if (op == (uint32_t)CH_OP_GT) ok = cmp > 0;
        else ok = cmp >= 0;
        *outVal = ok ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }

    ChBigIntBuf res;
    ch_bigint_buf_init(&res);
    ChBigIntStatus st;
    if (op == (uint32_t)CH_OP_NEG || op == (uint32_t)CH_OP_BIT_NOT ||
        op == (uint32_t)CH_OP_INC_REG || op == (uint32_t)CH_OP_DEC_REG) {
        if (!ch_bigint_is_cell(cage, lhs)) return 0;
        st = ch_bigint_unary_op_buf(cage, op, lhs, &res);
    } else {
        if (!ch_bigint_is_cell(cage, lhs) || !ch_bigint_is_cell(cage, rhs)) return 0;
        st = ch_bigint_binary_op_buf(cage, op, lhs, rhs, &res);
    }
    if (st != CH_BI_OK) {
        ch_bigint_buf_free(&res);
        return 0;
    }
    const int ok = ch_bi_alloc_nursery(vm, &res, outVal);
    ch_bigint_buf_free(&res);
    return ok;
}

int ch_bigint_parse_fast(ChVmState *vm, const uint8_t *bytes, size_t len, uint64_t *outVal) {
    ChBigIntBuf res;
    ch_bigint_buf_init(&res);
    if (ch_bigint_parse_bytes_buf(bytes, len, &res) != CH_BI_OK) {
        ch_bigint_buf_free(&res);
        return 0;
    }
    const int ok = ch_bi_alloc_nursery(vm, &res, outVal);
    ch_bigint_buf_free(&res);
    return ok;
}
