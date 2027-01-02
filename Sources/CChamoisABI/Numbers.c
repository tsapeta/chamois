/*
 * Pure C11 ECMA-262 Number formatting (toFixed, toExponential, toPrecision),
 * IEEE-754 binary16 (Float16) conversion, Math unary dispatcher, and exact
 * 2176-bit Kulisch Math.sumPrecise accumulator (Numbers.c).
 *
 * Strict-aliasing and Clang UBSan clean.
 */

#include "include/Numbers.h"
#include "include/ChamoisPlatform.h"
#include <math.h>
#include <string.h>

/* ---- IEEE-754 binary16 (Float16) ---- */

uint16_t ch_f64_to_f16_bits(double x) {
    uint64_t bits;
    memcpy(&bits, &x, sizeof(bits));
    const uint16_t sign = (uint16_t)((bits >> 48) & 0x8000u);
    const uint32_t exp = (uint32_t)((bits >> 52) & 0x7FFu);
    const uint64_t mant = bits & 0x000FFFFFFFFFFFFFULL;

    if (exp == 0x7FFu) {
        if (mant != 0ULL) return 0x7E00u; /* Canonical quiet NaN */
        return (uint16_t)(sign | 0x7C00u); /* +-Infinity */
    }
    if (exp == 0u) {
        return sign; /* +-0.0 and binary64 subnormals underflow to +-0.0 */
    }

    const int32_t e = (int32_t)exp - 1023;
    if (e > 15) {
        return (uint16_t)(sign | 0x7C00u); /* Overflow to +-Infinity */
    }
    if (e < -25) {
        return sign; /* Underflow to +-0.0 */
    }
    if (e < -14) {
        /* Binary16 subnormal range: e in [-25, -15], shift in [43, 53]. */
        const uint64_t sig = (1ULL << 52) | mant;
        const uint32_t shift = (uint32_t)(28 - e);
        uint64_t q = sig >> shift;
        const uint64_t half = 1ULL << (shift - 1u);
        const uint64_t rem = sig & ((1ULL << shift) - 1ULL);
        if (rem > half || (rem == half && (q & 1ULL) != 0ULL)) {
            q++;
        }
        return (uint16_t)(sign | (uint16_t)q);
    }

    /* Binary16 normal range: e in [-14, 15]. Keep top 10 mantissa bits, round bottom 42 bits. */
    uint32_t m10 = (uint32_t)(mant >> 42);
    const uint64_t rem = mant & ((1ULL << 42) - 1ULL);
    const uint64_t half = 1ULL << 41;
    uint32_t hExp = (uint32_t)(e + 15);
    if (rem > half || (rem == half && (m10 & 1u) != 0u)) {
        m10++;
        if (m10 == 1024u) {
            m10 = 0u;
            hExp++;
            if (hExp >= 31u) {
                return (uint16_t)(sign | 0x7C00u);
            }
        }
    }
    return (uint16_t)(sign | (uint16_t)(hExp << 10) | (uint16_t)m10);
}

double ch_f16_bits_to_f64(uint16_t h) {
    const uint64_t sign = (uint64_t)(h & 0x8000u) << 48;
    const uint32_t exp = (uint32_t)((h >> 10) & 0x1Fu);
    const uint32_t mant = (uint32_t)(h & 0x03FFu);
    uint64_t outBits;
    if (exp == 0u) {
        if (mant == 0u) {
            outBits = sign;
        } else {
            const uint32_t lz = (uint32_t)__builtin_clz(mant) - 21u; /* 1..10 */
            const uint64_t fExp = (uint64_t)(1009u - lz);
            const uint64_t fMant = (uint64_t)((mant << lz) & 0x03FFu) << 42;
            outBits = sign | (fExp << 52) | fMant;
        }
    } else if (exp == 31u) {
        outBits = (mant == 0u) ? (sign | 0x7FF0000000000000ULL) : CH_CANONICAL_NAN_BITS;
    } else {
        const uint64_t fExp = (uint64_t)(exp + (1023u - 15u));
        outBits = sign | (fExp << 52) | ((uint64_t)mant << 42);
    }
    double d;
    memcpy(&d, &outBits, sizeof(d));
    return d;
}

/* ---- Stack-Allocated Exact Decimal BigInt (for toExponential / toPrecision) ---- */

#define CH_DEC_MAX_LIMBS 48

typedef struct {
    uint32_t limbs[CH_DEC_MAX_LIMBS];
    int len;
} ChDecBigInt;

static inline void ch_dec_init_u64(ChDecBigInt *a, uint64_t v) {
    if (v == 0ULL) {
        a->len = 0;
    } else if (v <= 0xFFFFFFFFULL) {
        a->limbs[0] = (uint32_t)v;
        a->len = 1;
    } else {
        a->limbs[0] = (uint32_t)v;
        a->limbs[1] = (uint32_t)(v >> 32);
        a->len = 2;
    }
}

static inline void ch_dec_trim(ChDecBigInt *a) {
    while (a->len > 0 && a->limbs[a->len - 1] == 0u) {
        a->len--;
    }
}

static void ch_dec_mul_small(ChDecBigInt *a, uint32_t m) {
    if (a->len == 0 || m == 1u) return;
    if (m == 0u) { a->len = 0; return; }
    uint64_t carry = 0ULL;
    const uint64_t m64 = (uint64_t)m;
    for (int i = 0; i < a->len; i++) {
        const uint64_t prod = (uint64_t)a->limbs[i] * m64 + carry;
        a->limbs[i] = (uint32_t)prod;
        carry = prod >> 32;
    }
    if (carry != 0ULL && a->len < CH_DEC_MAX_LIMBS) {
        a->limbs[a->len++] = (uint32_t)carry;
    }
}

static void ch_dec_shl(ChDecBigInt *a, int bits) {
    if (a->len == 0 || bits <= 0) return;
    const int wordShift = bits >> 5;
    const int bitShift = bits & 31;
    if (bitShift != 0) {
        uint32_t carry = 0u;
        for (int i = 0; i < a->len; i++) {
            const uint32_t v = a->limbs[i];
            a->limbs[i] = (v << bitShift) | carry;
            carry = v >> (32 - bitShift);
        }
        if (carry != 0u && a->len < CH_DEC_MAX_LIMBS) {
            a->limbs[a->len++] = carry;
        }
    }
    if (wordShift > 0) {
        const int copyLen = (a->len + wordShift <= CH_DEC_MAX_LIMBS)
            ? a->len
            : (CH_DEC_MAX_LIMBS - wordShift);
        if (copyLen > 0) {
            memmove(a->limbs + wordShift, a->limbs, (size_t)copyLen * sizeof(uint32_t));
            memset(a->limbs, 0, (size_t)wordShift * sizeof(uint32_t));
            a->len = copyLen + wordShift;
        }
    }
}

static void ch_dec_mul_pow5(ChDecBigInt *a, int exp) {
    int rem = exp;
    while (rem >= 13) {
        ch_dec_mul_small(a, 1220703125u); /* 5^13 */
        rem -= 13;
    }
    uint32_t p = 1u;
    while (rem > 0) {
        p *= 5u;
        rem--;
    }
    if (p > 1u) ch_dec_mul_small(a, p);
}

static int ch_dec_cmp(const ChDecBigInt *a, const ChDecBigInt *b) {
    if (a->len != b->len) return a->len < b->len ? -1 : 1;
    for (int i = a->len - 1; i >= 0; i--) {
        if (a->limbs[i] != b->limbs[i]) return a->limbs[i] < b->limbs[i] ? -1 : 1;
    }
    return 0;
}

static void ch_dec_sub_in_place(ChDecBigInt *a, const ChDecBigInt *b) {
    int64_t borrow = 0;
    for (int i = 0; i < a->len; i++) {
        const int64_t av = (int64_t)a->limbs[i];
        const int64_t bv = i < b->len ? (int64_t)b->limbs[i] : 0;
        int64_t diff = av - bv - borrow;
        if (diff < 0) {
            diff += ((int64_t)1 << 32);
            borrow = 1;
        } else {
            borrow = 0;
        }
        a->limbs[i] = (uint32_t)diff;
    }
    ch_dec_trim(a);
}

/* Computes k exact significant decimal digits (ASCII '0'..'9') of positive finite `mag`
 * using ECMA-262 round-half-away-from-zero, and sets *outExp to the base-10 exponent. */
static void ch_exact_sig_digits(double mag, int k, char *digitsOut, int *outExp) {
    uint64_t bits;
    memcpy(&bits, &mag, sizeof(bits));
    const int rawExp = (int)((bits >> 52) & 0x7FFu);
    const uint64_t frac = bits & ((1ULL << 52) - 1ULL);
    const uint64_t mant = rawExp == 0 ? frac : ((1ULL << 52) | frac);
    const int binExp = rawExp == 0 ? -1074 : (rawExp - 1075);

    int e = (int)floor(log10(mag));
    const int p2 = binExp - e;
    const int p5 = -e;

    ChDecBigInt num, den;
    ch_dec_init_u64(&num, mant);
    ch_dec_init_u64(&den, 1ULL);
    if (p2 >= 0) ch_dec_shl(&num, p2); else ch_dec_shl(&den, -p2);
    if (p5 >= 0) ch_dec_mul_pow5(&num, p5); else ch_dec_mul_pow5(&den, -p5);

    while (ch_dec_cmp(&num, &den) < 0) {
        ch_dec_mul_small(&num, 10u);
        e--;
    }
    ChDecBigInt tenDen = den;
    ch_dec_mul_small(&tenDen, 10u);
    while (ch_dec_cmp(&num, &tenDen) >= 0) {
        den = tenDen;
        ch_dec_mul_small(&tenDen, 10u);
        e++;
    }

    for (int i = 0; i < k; i++) {
        uint8_t d = 0u;
        while (ch_dec_cmp(&num, &den) >= 0) {
            ch_dec_sub_in_place(&num, &den);
            d++;
        }
        digitsOut[i] = (char)('0' + d);
        if (i + 1 < k) {
            ch_dec_mul_small(&num, 10u);
        }
    }

    /* ES round-half-away-from-zero: round up when 2 * rem >= den. */
    ch_dec_shl(&num, 1);
    if (ch_dec_cmp(&num, &den) >= 0) {
        int carry = 1;
        for (int i = k - 1; i >= 0; i--) {
            if (digitsOut[i] < '9') {
                digitsOut[i] = (char)(digitsOut[i] + 1);
                carry = 0;
                break;
            }
            digitsOut[i] = '0';
        }
        if (carry) {
            e++;
            memset(digitsOut, '0', (size_t)k);
            digitsOut[0] = '1';
        }
    }
    *outExp = e;
}

static inline char *ch_put_exp_suffix(char *p, int exp) {
    *p++ = 'e';
    if (exp < 0) {
        *p++ = '-';
        exp = -exp;
    } else {
        *p++ = '+';
    }
    if (exp >= 100) {
        *p++ = (char)('0' + (exp / 100));
        exp %= 100;
        *p++ = (char)('0' + (exp / 10));
        *p++ = (char)('0' + (exp % 10));
    } else if (exp >= 10) {
        *p++ = (char)('0' + (exp / 10));
        *p++ = (char)('0' + (exp % 10));
    } else {
        *p++ = (char)('0' + exp);
    }
    return p;
}

/* ---- Number.prototype.toFixed / toExponential / toPrecision ---- */

/* @ref LLP 0001#number-text -- printf rounds halfway numbers to even; JavaScript rounds away from zero */
uint32_t ch_number_to_fixed(double n, int32_t digits, char *out, size_t cap) {
    if (!isfinite(n) || fabs(n) >= 1e21) {
        if (cap < 36u) return 0u;
        return chamois_ecma_number_to_ascii(n, (uint8_t *)out);
    }
    if (n == 0.0) n = 0.0; /* (-0).toFixed(...) has no minus sign */
    const int neg = (n < 0.0);
    const double mag = neg ? -n : n;

    /* Fast integer path for common small numbers with <= 6 decimals away from halfway ties. */
    if (digits <= 6 && mag < 1e11) {
        static const double kPow10[7] = { 1.0, 10.0, 100.0, 1000.0, 10000.0, 100000.0, 1000000.0 };
        const double scaled = mag * kPow10[digits];
        if (scaled < 1e12) {
            const double fl = floor(scaled);
            const double frac = scaled - fl;
            if (frac < 0.499 || frac > 0.501) {
                uint64_t val = (uint64_t)fl + (frac > 0.5 ? 1ULL : 0ULL);
                char rev[40];
                uint32_t len = 0u;
                if (digits > 0) {
                    for (int32_t i = 0; i < digits; i++) {
                        rev[len++] = (char)('0' + (val % 10ULL));
                        val /= 10ULL;
                    }
                    rev[len++] = '.';
                }
                if (val == 0ULL) {
                    rev[len++] = '0';
                } else {
                    while (val > 0ULL) {
                        rev[len++] = (char)('0' + (val % 10ULL));
                        val /= 10ULL;
                    }
                }
                if (neg) rev[len++] = '-';
                if ((size_t)len > cap) return 0u;
                for (uint32_t i = 0u; i < len; i++) {
                    out[i] = rev[len - 1u - i];
                }
                return len;
            }
        }
    }

    uint64_t bits;
    memcpy(&bits, &n, sizeof(bits));
    const int rawExp = (int)((bits >> 52) & 0x7FFu);
    const uint64_t frac = bits & ((1ULL << 52) - 1ULL);
    const uint64_t mantissa = rawExp == 0 ? frac : ((1ULL << 52) | frac);
    const int tz = mantissa != 0ULL ? __builtin_ctzll(mantissa) : 64;
    const int lowestBit = (rawExp > 1 ? rawExp : 1) - 1075 + tz;
    if (mantissa == 0ULL || -lowestBit != digits + 1) {
        const int32_t len = ch_format_fixed(n, digits, out, cap);
        return len > 0 ? (uint32_t)len : 0u;
    }

    /* Exact binary halfway tie: format with digits + 1 (ends in '5'), drop last digit, round away from zero. */
    char tmp[448];
    int32_t len = ch_format_fixed(n, digits + 1, tmp, sizeof(tmp));
    const int32_t drop = (digits == 0) ? 2 : 1;
    if (len <= drop) return 0u;
    len -= drop;
    int32_t i = len - 1;
    while (i >= 0 && tmp[i] != '-') {
        if (tmp[i] == '9') {
            tmp[i] = '0';
        } else if (tmp[i] != '.') {
            tmp[i] = (char)(tmp[i] + 1);
            if ((size_t)len > cap) return 0u;
            memcpy(out, tmp, (size_t)len);
            return (uint32_t)len;
        }
        i--;
    }
    if ((size_t)(len + 1) > cap) return 0u;
    const int32_t ins = i + 1;
    if (ins > 0) memcpy(out, tmp, (size_t)ins);
    out[ins] = '1';
    memcpy(out + ins + 1, tmp + ins, (size_t)(len - ins));
    return (uint32_t)(len + 1);
}

uint32_t ch_number_to_exponential(double n, int32_t digits, int32_t hasDigits, char *out, size_t cap) {
    if (!isfinite(n)) {
        if (cap < 36u) return 0u;
        return chamois_ecma_number_to_ascii(n, (uint8_t *)out);
    }
    if (cap < 128u) return 0u;
    char *p = out;
    if (n == 0.0) {
        *p++ = '0';
        if (hasDigits && digits > 0) {
            *p++ = '.';
            memset(p, '0', (size_t)digits);
            p += digits;
        }
        memcpy(p, "e+0", 3u);
        p += 3;
        return (uint32_t)(p - out);
    }
    if (n < 0.0) *p++ = '-';
    const double mag = fabs(n);

    if (!hasDigits) {
        uint8_t disp[40];
        const uint32_t dLen = chamois_ecma_number_to_ascii(mag, disp);
        uint32_t ePos = dLen;
        for (uint32_t i = 0u; i < dLen; i++) {
            if (disp[i] == 'e') { ePos = i; break; }
        }
        int baseExp = 0;
        if (ePos < dLen) {
            uint32_t j = ePos + 1u;
            int eSign = 1;
            if (j < dLen && (disp[j] == '+' || disp[j] == '-')) {
                eSign = (disp[j] == '-') ? -1 : 1;
                j++;
            }
            while (j < dLen && disp[j] >= '0' && disp[j] <= '9') {
                baseExp = baseExp * 10 + (int)(disp[j] - '0');
                j++;
            }
            baseExp *= eSign;
        }
        char raw[32];
        uint32_t rLen = 0u;
        uint32_t dotIdx = ePos;
        for (uint32_t i = 0u; i < ePos; i++) {
            if (disp[i] == '.') {
                dotIdx = i;
            } else {
                raw[rLen++] = (char)disp[i];
            }
        }
        int exp = (int)dotIdx - 1 + baseExp;
        uint32_t start = 0u;
        while (start < rLen && raw[start] == '0') {
            start++;
            exp--;
        }
        uint32_t end = rLen;
        while (end > start + 1u && raw[end - 1u] == '0') {
            end--;
        }
        if (start >= end) {
            *p++ = '0';
            exp = 0;
        } else {
            *p++ = raw[start];
            if (end - start > 1u) {
                *p++ = '.';
                const uint32_t rest = end - start - 1u;
                memcpy(p, raw + start + 1u, rest);
                p += rest;
            }
        }
        p = ch_put_exp_suffix(p, exp);
        return (uint32_t)(p - out);
    }

    char sig[104];
    int exp = 0;
    ch_exact_sig_digits(mag, digits + 1, sig, &exp);
    *p++ = sig[0];
    if (digits > 0) {
        *p++ = '.';
        memcpy(p, sig + 1, (size_t)digits);
        p += digits;
    }
    p = ch_put_exp_suffix(p, exp);
    return (uint32_t)(p - out);
}

uint32_t ch_number_to_precision(double n, int32_t prec, char *out, size_t cap) {
    if (!isfinite(n)) {
        if (cap < 36u) return 0u;
        return chamois_ecma_number_to_ascii(n, (uint8_t *)out);
    }
    if (cap < 128u) return 0u;
    char *p = out;
    if (n == 0.0) {
        *p++ = '0';
        if (prec > 1) {
            *p++ = '.';
            memset(p, '0', (size_t)(prec - 1));
            p += (prec - 1);
        }
        return (uint32_t)(p - out);
    }
    if (n < 0.0) *p++ = '-';
    const double mag = fabs(n);

    char sig[104];
    int exp = 0;
    ch_exact_sig_digits(mag, prec, sig, &exp);

    if (exp < -6 || exp >= prec) {
        *p++ = sig[0];
        if (prec > 1) {
            *p++ = '.';
            memcpy(p, sig + 1, (size_t)(prec - 1));
            p += (prec - 1);
        }
        p = ch_put_exp_suffix(p, exp);
        return (uint32_t)(p - out);
    }
    if (exp == prec - 1) {
        memcpy(p, sig, (size_t)prec);
        p += prec;
        return (uint32_t)(p - out);
    }
    if (exp >= 0) {
        const int intCount = exp + 1;
        memcpy(p, sig, (size_t)intCount);
        p += intCount;
        *p++ = '.';
        memcpy(p, sig + intCount, (size_t)(prec - intCount));
        p += (prec - intCount);
        return (uint32_t)(p - out);
    }
    *p++ = '0';
    *p++ = '.';
    const int leadZeros = -exp - 1;
    if (leadZeros > 0) {
        memset(p, '0', (size_t)leadZeros);
        p += leadZeros;
    }
    memcpy(p, sig, (size_t)prec);
    p += prec;
    return (uint32_t)(p - out);
}

/* ---- Interpreter / AOT Fast Paths for Number Formatting ---- */

static inline int ch_num_alloc_ascii(ChVmState *vm, const char *buf, uint32_t len, uint64_t *out) {
    if (len == 0u) return 0;
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    uint8_t *cage = vm->cageBase;
    ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0u, len }, 0u, 0u };
    memcpy(cage + off, &sc, sizeof(sc));
    memcpy(cage + off + sizeof(ChStringInlineCell), buf, len);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

int ch_number_to_fixed_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_number(thisVal)) return 0;
    int32_t digits = 0;
    if (argc > 0u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double da = ch_u64_to_f64(args[0]);
        if (isnan(da)) {
            digits = 0;
        } else if (!isfinite(da)) {
            return 0; /* RangeError in Swift */
        } else {
            const double dt = trunc(da);
            if (dt < 0.0 || dt > 100.0) return 0;
            digits = (int32_t)dt;
        }
    }
    char buf[256];
    const uint32_t len = ch_number_to_fixed(ch_u64_to_f64(thisVal), digits, buf, sizeof(buf));
    return ch_num_alloc_ascii(vm, buf, len, out);
}

int ch_number_to_exponential_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_number(thisVal)) return 0;
    const int hasDigits = (argc > 0u && args[0] != CH_ETAG_UNDEFINED);
    double da = 0.0;
    if (hasDigits) {
        if (!ch_is_number(args[0])) return 0;
        da = ch_u64_to_f64(args[0]);
    }
    const double n = ch_u64_to_f64(thisVal);
    int32_t digits = 0;
    if (isfinite(n) && hasDigits) {
        if (isnan(da)) {
            digits = 0;
        } else if (!isfinite(da)) {
            return 0; /* RangeError in Swift */
        } else {
            const double dt = trunc(da);
            if (dt < 0.0 || dt > 100.0) return 0;
            digits = (int32_t)dt;
        }
    }
    char buf[160];
    const uint32_t len = ch_number_to_exponential(n, digits, hasDigits, buf, sizeof(buf));
    return ch_num_alloc_ascii(vm, buf, len, out);
}

int ch_number_to_precision_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_number(thisVal)) return 0;
    const double n = ch_u64_to_f64(thisVal);
    char buf[160];
    if (argc == 0u || args[0] == CH_ETAG_UNDEFINED) {
        const uint32_t len = chamois_ecma_number_to_ascii(n, (uint8_t *)buf);
        return ch_num_alloc_ascii(vm, buf, len, out);
    }
    if (!ch_is_number(args[0])) return 0;
    const double pa = ch_u64_to_f64(args[0]);
    if (!isfinite(n)) {
        const uint32_t len = chamois_ecma_number_to_ascii(n, (uint8_t *)buf);
        return ch_num_alloc_ascii(vm, buf, len, out);
    }
    if (!isfinite(pa)) return 0; /* RangeError in Swift */
    const double pt = trunc(pa);
    if (pt < 1.0 || pt > 100.0) return 0;
    const uint32_t len = ch_number_to_precision(n, (int32_t)pt, buf, sizeof(buf));
    return ch_num_alloc_ascii(vm, buf, len, out);
}

/* ---- Math Unary Dispatcher ---- */

double ch_math_unary(int32_t op, double x) {
    switch (op) {
    case CH_MATH_OP_ABS:      return fabs(x);
    case CH_MATH_OP_ACOS:     return acos(x);
    case CH_MATH_OP_ACOSH:    return acosh(x);
    case CH_MATH_OP_ASIN:     return asin(x);
    case CH_MATH_OP_ASINH:    return asinh(x);
    case CH_MATH_OP_ATAN:     return atan(x);
    case CH_MATH_OP_ATANH:    return atanh(x);
    case CH_MATH_OP_CBRT:     return cbrt(x);
    case CH_MATH_OP_CEIL:     return ceil(x);
    case CH_MATH_OP_CLZ32: {
        const uint32_t u = (uint32_t)ch_f64_to_i32(x);
        return u == 0u ? 32.0 : (double)__builtin_clz(u);
    }
    case CH_MATH_OP_COS:      return cos(x);
    case CH_MATH_OP_COSH:     return cosh(x);
    case CH_MATH_OP_EXP:      return exp(x);
    case CH_MATH_OP_EXPM1:    return expm1(x);
    case CH_MATH_OP_FLOOR:    return floor(x);
    case CH_MATH_OP_FROUND:   return (double)(float)x;
    case CH_MATH_OP_F16ROUND: return ch_f16_bits_to_f64(ch_f64_to_f16_bits(x));
    case CH_MATH_OP_LOG:      return log(x);
    case CH_MATH_OP_LOG1P:    return log1p(x);
    case CH_MATH_OP_LOG10:    return log10(x);
    case CH_MATH_OP_LOG2:     return log2(x);
    case CH_MATH_OP_ROUND: {
        if (!isfinite(x) || x == 0.0) return x;
        if (x < 0.0 && x >= -0.5) return -0.0;
        if (x > 0.0 && x < 0.5) return 0.0;
        const double f = floor(x);
        return (x - f >= 0.5) ? (f + 1.0) : f;
    }
    case CH_MATH_OP_SIGN:
        if (isnan(x) || x == 0.0) return x;
        return x > 0.0 ? 1.0 : -1.0;
    case CH_MATH_OP_SIN:      return sin(x);
    case CH_MATH_OP_SINH:     return sinh(x);
    case CH_MATH_OP_SQRT:     return sqrt(x);
    case CH_MATH_OP_TAN:      return tan(x);
    case CH_MATH_OP_TANH:     return tanh(x);
    case CH_MATH_OP_TRUNC:    return trunc(x);
    default:                  return NAN;
    }
}

/* ---- Exact 2176-bit Kulisch Math.sumPrecise ---- */

static inline void ch_kulisch_add_mag(uint64_t limbs[34], uint64_t sig, int bitPos) {
    int word = bitPos >> 6;
    const int shift = bitPos & 63;
    const uint64_t lo = sig << shift;
    const uint64_t hi = (shift == 0) ? 0ULL : (sig >> (64 - shift));
    const uint64_t s0 = limbs[word] + lo;
    uint64_t carry = (s0 < limbs[word]) ? 1ULL : 0ULL;
    limbs[word] = s0;
    word++;
    if ((hi != 0ULL || carry != 0ULL) && word < 34) {
        const uint64_t s1 = limbs[word] + hi;
        const uint64_t c1 = (s1 < limbs[word]) ? 1ULL : 0ULL;
        const uint64_t s2 = s1 + carry;
        const uint64_t c2 = (s2 < s1) ? 1ULL : 0ULL;
        limbs[word] = s2;
        carry = c1 + c2;
        word++;
        while (carry != 0ULL && word < 34) {
            const uint64_t sn = limbs[word] + carry;
            carry = (sn < limbs[word]) ? 1ULL : 0ULL;
            limbs[word] = sn;
            word++;
        }
    }
}

void ch_sum_precise_init(ChSumPreciseState *s) {
    memset(s, 0, sizeof(*s));
}

void ch_sum_precise_add(ChSumPreciseState *s, double n) {
    if (s->state == 4) return;
    if (isnan(n)) { s->state = 4; return; }
    if (isinf(n)) {
        if (n > 0.0) {
            s->state = (s->state == 3) ? 4 : 2;
        } else {
            s->state = (s->state == 2) ? 4 : 3;
        }
        return;
    }
    if (s->state == 2 || s->state == 3) return;
    if (n == 0.0) {
        if (!signbit(n) && s->state == 0) s->state = 1;
        return;
    }
    s->state = 1;
    uint64_t bits;
    memcpy(&bits, &n, sizeof(bits));
    const int isNeg = (bits >> 63) != 0ULL;
    const int rawExp = (int)((bits >> 52) & 0x7FFu);
    const uint64_t frac = bits & ((1ULL << 52) - 1ULL);
    const uint64_t sig = rawExp == 0 ? frac : ((1ULL << 52) | frac);
    const int bitPos = rawExp == 0 ? 0 : (rawExp - 1);
    ch_kulisch_add_mag(isNeg ? s->neg : s->pos, sig, bitPos);
}

double ch_sum_precise_finish(const ChSumPreciseState *s) {
    if (s->state == 0) return -0.0;
    if (s->state == 2) return INFINITY;
    if (s->state == 3) return -INFINITY;
    if (s->state == 4) return NAN;

    int cmp = 0;
    for (int i = 33; i >= 0; i--) {
        if (s->pos[i] != s->neg[i]) {
            cmp = s->pos[i] > s->neg[i] ? 1 : -1;
            break;
        }
    }
    if (cmp == 0) return 0.0;
    const int isNeg = (cmp < 0);
    const uint64_t *hiArr = isNeg ? s->neg : s->pos;
    const uint64_t *loArr = isNeg ? s->pos : s->neg;

    uint64_t diff[34];
    uint64_t borrow = 0ULL;
    for (int i = 0; i < 34; i++) {
        const uint64_t a = hiArr[i];
        const uint64_t b = loArr[i];
        const uint64_t d1 = a - b;
        const uint64_t b1 = (a < b) ? 1ULL : 0ULL;
        const uint64_t d2 = d1 - borrow;
        const uint64_t b2 = (d1 < borrow) ? 1ULL : 0ULL;
        diff[i] = d2;
        borrow = (b1 | b2);
    }

    int topWord = 33;
    while (topWord > 0 && diff[topWord] == 0ULL) topWord--;
    const int topBit = topWord * 64 + (63 - __builtin_clzll(diff[topWord]));
    const int msbExp = topBit - 1074;
    if (msbExp > 1023) {
        return isNeg ? -INFINITY : INFINITY;
    }

    const uint64_t signBit = isNeg ? (1ULL << 63) : 0ULL;
    if (topBit < 52) {
        const uint64_t outBits = signBit | diff[0];
        double d;
        memcpy(&d, &outBits, sizeof(d));
        return d;
    }

    const int lsbPos = topBit - 52;
    const int w = lsbPos >> 6;
    const int sh = lsbPos & 63;
    uint64_t mant = diff[w] >> sh;
    if (sh > 11 && w + 1 < 34) {
        mant |= (diff[w + 1] << (64 - sh));
    }
    mant &= (1ULL << 53) - 1ULL;

    int roundBit = 0;
    int sticky = 0;
    if (lsbPos > 0) {
        const int rPos = lsbPos - 1;
        roundBit = (int)((diff[rPos >> 6] >> (rPos & 63)) & 1ULL);
        if (rPos > 0) {
            const int rw = rPos >> 6;
            const int rsh = rPos & 63;
            if (rsh > 0 && (diff[rw] & ((1ULL << rsh) - 1ULL)) != 0ULL) {
                sticky = 1;
            }
            if (!sticky) {
                for (int k = 0; k < rw; k++) {
                    if (diff[k] != 0ULL) { sticky = 1; break; }
                }
            }
        }
    }
    if (roundBit && (sticky || (mant & 1ULL) != 0ULL)) {
        mant++;
    }
    int exp = msbExp;
    if (mant == (1ULL << 53)) {
        mant >>= 1;
        exp++;
        if (exp > 1023) {
            return isNeg ? -INFINITY : INFINITY;
        }
    }
    const uint64_t biasedExp = (uint64_t)(exp + 1023) << 52;
    const uint64_t fracBits = mant & ((1ULL << 52) - 1ULL);
    const uint64_t outBits = signBit | biasedExp | fracBits;
    double d;
    memcpy(&d, &outBits, sizeof(d));
    return d;
}

double ch_math_hypot_arr(const double *vals, size_t count) {
    if (count == 0u) return 0.0;
    int hasInf = 0;
    int hasNaN = 0;
    double maxAbs = 0.0;
    for (size_t i = 0u; i < count; i++) {
        const double n = vals[i];
        if (isinf(n)) {
            hasInf = 1;
        } else if (isnan(n)) {
            hasNaN = 1;
        } else {
            const double av = fabs(n);
            if (av > maxAbs) maxAbs = av;
        }
    }
    if (hasInf) return INFINITY;
    if (hasNaN) return NAN;
    if (maxAbs == 0.0) return 0.0;
    double sum = 0.0;
    double comp = 0.0;
    for (size_t i = 0u; i < count; i++) {
        const double scaled = vals[i] / maxAbs;
        const double sq = scaled * scaled;
        const double y = sq - comp;
        const double t = sum + y;
        comp = (t - sum) - y;
        sum = t;
    }
    return maxAbs * sqrt(sum);
}

int ch_math_call_fast(uint32_t op, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (op <= (uint32_t)CH_MATH_OP_TRUNC) {
        double x = NAN;
        if (argc > 0u) {
            if (!ch_is_number(args[0])) return 0;
            x = ch_u64_to_f64(args[0]);
        }
        *out = ch_f64_to_u64(ch_math_unary((int32_t)op, x));
        return 1;
    }
    if (op == (uint32_t)CH_MATH_OP_HYPOT) {
        if (argc == 0u) {
            *out = 0ULL; /* +0.0 */
            return 1;
        }
        if (argc == 1u) {
            if (!ch_is_number(args[0])) return 0;
            const double a = ch_u64_to_f64(args[0]);
            *out = ch_f64_to_u64(fabs(a));
            return 1;
        }
        double stackVals[16];
        double *vals = stackVals;
        if (argc > 16u) return 0;
        for (uint32_t i = 0u; i < argc; i++) {
            if (!ch_is_number(args[i])) return 0;
            vals[i] = ch_u64_to_f64(args[i]);
        }
        *out = ch_f64_to_u64(ch_math_hypot_arr(vals, (size_t)argc));
        return 1;
    }
    return 0;
}
