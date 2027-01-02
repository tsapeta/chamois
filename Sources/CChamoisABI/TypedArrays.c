/*
 * Native C11 TypedArray operations and interpreter/AOT fast paths (TypedArrays.c).
 *
 * Covers all 11 TypedArray kinds (Int8/Uint8/Uint8Clamped/Int16/Uint16/Int32/Uint32/
 * Float32/Float64/BigInt64/BigUint64): fill, reverse, copyWithin, cross-kind set/copy,
 * default numeric sort (counting sort for 1-byte + in-place introsort for 2/4/8-byte
 * with exact IEEE-754 -0 < +0 and NaN-last ordering), search (indexOf/lastIndexOf/includes),
 * join, at, and ArrayBuffer.isView.
 *
 * Strict-aliasing and Clang UBSan clean (all multi-byte accesses use memcpy).
 */

#include "include/TypedArrays.h"
#include "include/BigInt.h"
#include "include/Numbers.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

static inline int ch_ta_is_bigint(uint16_t kind) {
    return kind == CH_TA_BIGINT64 || kind == CH_TA_BIGUINT64;
}

static inline uint32_t ch_ta_clamp_rel(double d, uint32_t len) {
    if (d != d) return 0u;
    if (!isfinite(d)) return d < 0.0 ? 0u : len;
    const double t = trunc(d);
    if (t < 0.0) {
        const double r = (double)len + t;
        return r <= 0.0 ? 0u : (uint32_t)r;
    }
    return t >= (double)len ? len : (uint32_t)t;
}

static inline int ch_ta_validate_view(
    const uint8_t *cage,
    uint64_t val,
    int forWrite,
    uint16_t *outKind,
    uint32_t *outLen,
    uint8_t **outBase,
    uint32_t *outBufOff
) {
    if (!ch_is_object(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY || ta.buffer == 0u) return 0;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    if ((ab.header.flags & CH_FLAG_DETACHED) != 0u) return 0;
    if (forWrite && (ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0u) return 0;

    uint32_t liveLen;
    if (__builtin_expect((ab.header.flags & CH_FLAG_AB_RESIZABLE) == 0u, 1)) {
        liveLen = ta.header.extra;
    } else {
        const uint32_t abLen = ab.header.extra;
        if (ta.byteOffset > abLen) return 0;
        const uint32_t elemSize = ch_typed_array_elem_size(ta.header.aux);
        if ((ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0u) {
            liveLen = (abLen - ta.byteOffset) / elemSize;
        } else {
            const uint64_t endByte = (uint64_t)ta.byteOffset + (uint64_t)ta.header.extra * (uint64_t)elemSize;
            if (endByte > (uint64_t)abLen) return 0;
            liveLen = ta.header.extra;
        }
    }
    if (liveLen > 0u && ab.data == NULL) return 0;
    *outKind = ta.header.aux;
    *outLen = liveLen;
    *outBase = ab.data != NULL ? (ab.data + ta.byteOffset) : NULL;
    if (outBufOff != NULL) *outBufOff = ta.buffer;
    return 1;
}

static inline double ch_ta_read_num(const uint8_t *base, uint16_t kind, size_t idx) {
    switch (kind) {
    case CH_TA_UINT8:
    case CH_TA_UINT8_CLAMPED:
        return (double)base[idx];
    case CH_TA_INT8:
        return (double)(int8_t)base[idx];
    case CH_TA_INT16: {
        int16_t v;
        memcpy(&v, base + idx * 2u, 2u);
        return (double)v;
    }
    case CH_TA_UINT16: {
        uint16_t v;
        memcpy(&v, base + idx * 2u, 2u);
        return (double)v;
    }
    case CH_TA_INT32: {
        int32_t v;
        memcpy(&v, base + idx * 4u, 4u);
        return (double)v;
    }
    case CH_TA_UINT32: {
        uint32_t v;
        memcpy(&v, base + idx * 4u, 4u);
        return (double)v;
    }
    case CH_TA_FLOAT32: {
        float v;
        memcpy(&v, base + idx * 4u, 4u);
        return (double)v;
    }
    case CH_TA_FLOAT64: {
        double v;
        memcpy(&v, base + idx * 8u, 8u);
        return v;
    }
    default:
        return 0.0;
    }
}

static inline void ch_ta_write_num(uint8_t *base, uint16_t kind, size_t idx, double d) {
    switch (kind) {
    case CH_TA_UINT8:
        base[idx] = (uint8_t)ch_f64_to_u32(d);
        break;
    case CH_TA_INT8:
        base[idx] = (uint8_t)(int8_t)ch_f64_to_i32(d);
        break;
    case CH_TA_UINT8_CLAMPED:
        base[idx] = ch_f64_to_u8_clamped(d);
        break;
    case CH_TA_INT16: {
        const int16_t v = (int16_t)ch_f64_to_i32(d);
        memcpy(base + idx * 2u, &v, 2u);
        break;
    }
    case CH_TA_UINT16: {
        const uint16_t v = (uint16_t)ch_f64_to_u32(d);
        memcpy(base + idx * 2u, &v, 2u);
        break;
    }
    case CH_TA_INT32: {
        const int32_t v = ch_f64_to_i32(d);
        memcpy(base + idx * 4u, &v, 4u);
        break;
    }
    case CH_TA_UINT32: {
        const uint32_t v = ch_f64_to_u32(d);
        memcpy(base + idx * 4u, &v, 4u);
        break;
    }
    case CH_TA_FLOAT32: {
        const float v = (float)d;
        memcpy(base + idx * 4u, &v, 4u);
        break;
    }
    case CH_TA_FLOAT64:
        memcpy(base + idx * 8u, &d, 8u);
        break;
    default:
        break;
    }
}

double ch_ta_read_elem_num(const uint8_t *base, uint16_t kind, size_t idx) {
    return ch_ta_read_num(base, kind, idx);
}

void ch_ta_write_elem_num(uint8_t *base, uint16_t kind, size_t idx, double val) {
    ch_ta_write_num(base, kind, idx, val);
}

int ch_ta_is_oob(const uint8_t *cage, uint32_t taOff) {
    if (taOff == 0u) return 1;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + taOff, sizeof(ta));
    if (ta.buffer == 0u) return 1;
    ChCellHeader abHdr;
    memcpy(&abHdr, cage + ta.buffer, sizeof(abHdr));
    if ((abHdr.flags & CH_FLAG_DETACHED) != 0u) return 1;
    if ((abHdr.flags & CH_FLAG_AB_RESIZABLE) == 0u) return 0;
    const uint32_t abLen = abHdr.extra;
    if (ta.byteOffset > abLen) return 1;
    if ((ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0u) return 0;
    const uint32_t elemSize = ch_typed_array_elem_size(ta.header.aux);
    return (uint64_t)ta.byteOffset + (uint64_t)ta.header.extra * (uint64_t)elemSize > (uint64_t)abLen;
}

/* ---- Fill ---- */

void ch_ta_fill_numeric(uint8_t *base, uint16_t kind, size_t start, size_t end, double val) {
    if (start >= end || base == NULL) return;
    const size_t count = end - start;
    switch (kind) {
    case CH_TA_UINT8:
        memset(base + start, (int)(ch_f64_to_u32(val) & 0xFFu), count);
        return;
    case CH_TA_INT8:
        memset(base + start, (int)((uint8_t)(int8_t)ch_f64_to_i32(val)), count);
        return;
    case CH_TA_UINT8_CLAMPED:
        memset(base + start, (int)ch_f64_to_u8_clamped(val), count);
        return;
    case CH_TA_INT16:
    case CH_TA_UINT16: {
        const uint16_t v = (kind == CH_TA_INT16)
            ? (uint16_t)(int16_t)ch_f64_to_i32(val)
            : (uint16_t)ch_f64_to_u32(val);
        if (v == 0u) {
            memset(base + start * 2u, 0, count * 2u);
            return;
        }
        uint8_t *p = base + start * 2u;
        for (size_t i = 0u; i < count; i++) memcpy(p + i * 2u, &v, 2u);
        return;
    }
    case CH_TA_INT32:
    case CH_TA_UINT32:
    case CH_TA_FLOAT32: {
        uint32_t bits;
        if (kind == CH_TA_FLOAT32) {
            const float f = (float)val;
            memcpy(&bits, &f, 4u);
        } else if (kind == CH_TA_INT32) {
            const int32_t iv = ch_f64_to_i32(val);
            memcpy(&bits, &iv, 4u);
        } else {
            bits = ch_f64_to_u32(val);
        }
        if (bits == 0u) {
            memset(base + start * 4u, 0, count * 4u);
            return;
        }
        uint8_t *p = base + start * 4u;
        for (size_t i = 0u; i < count; i++) memcpy(p + i * 4u, &bits, 4u);
        return;
    }
    case CH_TA_FLOAT64: {
        uint64_t bits;
        memcpy(&bits, &val, 8u);
        if (bits == 0u) {
            memset(base + start * 8u, 0, count * 8u);
            return;
        }
        uint8_t *p = base + start * 8u;
        for (size_t i = 0u; i < count; i++) memcpy(p + i * 8u, &bits, 8u);
        return;
    }
    default:
        return;
    }
}

void ch_ta_fill_i64(uint8_t *base, uint16_t kind, size_t start, size_t end, uint64_t bits) {
    (void)kind;
    if (start >= end || base == NULL) return;
    const size_t count = end - start;
    if (bits == 0u) {
        memset(base + start * 8u, 0, count * 8u);
        return;
    }
    uint8_t *p = base + start * 8u;
    for (size_t i = 0u; i < count; i++) memcpy(p + i * 8u, &bits, 8u);
}

/* ---- Reverse / Copy-Reversed ---- */

void ch_ta_reverse(uint8_t *base, uint16_t kind, size_t len) {
    if (len <= 1u || base == NULL) return;
    const uint32_t elemSize = ch_typed_array_elem_size(kind);
    size_t lo = 0u, hi = len - 1u;
    if (elemSize == 1u) {
        while (lo < hi) {
            const uint8_t t = base[lo];
            base[lo] = base[hi];
            base[hi] = t;
            lo++;
            hi--;
        }
    } else if (elemSize == 2u) {
        while (lo < hi) {
            uint16_t a, b;
            memcpy(&a, base + lo * 2u, 2u);
            memcpy(&b, base + hi * 2u, 2u);
            memcpy(base + lo * 2u, &b, 2u);
            memcpy(base + hi * 2u, &a, 2u);
            lo++;
            hi--;
        }
    } else if (elemSize == 4u) {
        while (lo < hi) {
            uint32_t a, b;
            memcpy(&a, base + lo * 4u, 4u);
            memcpy(&b, base + hi * 4u, 4u);
            memcpy(base + lo * 4u, &b, 4u);
            memcpy(base + hi * 4u, &a, 4u);
            lo++;
            hi--;
        }
    } else {
        while (lo < hi) {
            uint64_t a, b;
            memcpy(&a, base + lo * 8u, 8u);
            memcpy(&b, base + hi * 8u, 8u);
            memcpy(base + lo * 8u, &b, 8u);
            memcpy(base + hi * 8u, &a, 8u);
            lo++;
            hi--;
        }
    }
}

void ch_ta_copy_reversed(uint8_t *dst, const uint8_t *src, uint16_t kind, size_t len) {
    if (len == 0u || dst == NULL || src == NULL) return;
    const uint32_t elemSize = ch_typed_array_elem_size(kind);
    if (elemSize == 1u) {
        for (size_t i = 0u; i < len; i++) dst[i] = src[len - 1u - i];
    } else if (elemSize == 2u) {
        for (size_t i = 0u; i < len; i++) memcpy(dst + i * 2u, src + (len - 1u - i) * 2u, 2u);
    } else if (elemSize == 4u) {
        for (size_t i = 0u; i < len; i++) memcpy(dst + i * 4u, src + (len - 1u - i) * 4u, 4u);
    } else {
        for (size_t i = 0u; i < len; i++) memcpy(dst + i * 8u, src + (len - 1u - i) * 8u, 8u);
    }
}

/* ---- Cross-kind conversion copy ---- */

int ch_ta_convert_copy(
    uint8_t *dst,
    uint16_t dstKind,
    const uint8_t *src,
    uint16_t srcKind,
    size_t len,
    int mayOverlap
) {
    if (len == 0u) return 1;
    if (dst == NULL || src == NULL) return 0;
    if (dstKind == srcKind) {
        memmove(dst, src, len * (size_t)ch_typed_array_elem_size(dstKind));
        return 1;
    }
    if (ch_ta_is_bigint(dstKind) && ch_ta_is_bigint(srcKind)) {
        /* BigInt64 and BigUint64 have identical two's-complement 64-bit representations. */
        memmove(dst, src, len * 8u);
        return 1;
    }
    if (ch_ta_is_bigint(dstKind) != ch_ta_is_bigint(srcKind)) return 0;

    const size_t srcBytes = len * (size_t)ch_typed_array_elem_size(srcKind);
    uint8_t stackCopy[1024];
    uint8_t *heapCopy = NULL;
    const uint8_t *readSrc = src;
    if (mayOverlap) {
        const size_t dstBytes = len * (size_t)ch_typed_array_elem_size(dstKind);
        /* Copy source snapshot if ranges actually overlap. */
        const uintptr_t dStart = (uintptr_t)dst;
        const uintptr_t dEnd = dStart + dstBytes;
        const uintptr_t sStart = (uintptr_t)src;
        const uintptr_t sEnd = sStart + srcBytes;
        if (dStart < sEnd && sStart < dEnd) {
            if (srcBytes <= sizeof(stackCopy)) {
                memcpy(stackCopy, src, srcBytes);
                readSrc = stackCopy;
            } else {
                heapCopy = (uint8_t *)malloc(srcBytes);
                if (heapCopy == NULL) return 0;
                memcpy(heapCopy, src, srcBytes);
                readSrc = heapCopy;
            }
        }
    }

    /* Fast specialized pairs */
    if (dstKind == CH_TA_FLOAT32 && srcKind == CH_TA_FLOAT64) {
        for (size_t i = 0u; i < len; i++) {
            double d;
            memcpy(&d, readSrc + i * 8u, 8u);
            const float f = (float)d;
            memcpy(dst + i * 4u, &f, 4u);
        }
    } else if (dstKind == CH_TA_FLOAT64 && srcKind == CH_TA_FLOAT32) {
        for (size_t i = 0u; i < len; i++) {
            float f;
            memcpy(&f, readSrc + i * 4u, 4u);
            const double d = (double)f;
            memcpy(dst + i * 8u, &d, 8u);
        }
    } else if (dstKind == CH_TA_FLOAT64 && srcKind == CH_TA_INT32) {
        for (size_t i = 0u; i < len; i++) {
            int32_t v;
            memcpy(&v, readSrc + i * 4u, 4u);
            const double d = (double)v;
            memcpy(dst + i * 8u, &d, 8u);
        }
    } else if (dstKind == CH_TA_FLOAT32 && srcKind == CH_TA_UINT8) {
        for (size_t i = 0u; i < len; i++) {
            const float f = (float)readSrc[i];
            memcpy(dst + i * 4u, &f, 4u);
        }
    } else if (dstKind == CH_TA_UINT8 && srcKind == CH_TA_UINT8_CLAMPED) {
        memcpy(dst, readSrc, len);
    } else if (dstKind == CH_TA_UINT8_CLAMPED && srcKind == CH_TA_UINT8) {
        memcpy(dst, readSrc, len);
    } else {
        for (size_t i = 0u; i < len; i++) {
            ch_ta_write_num(dst, dstKind, i, ch_ta_read_num(readSrc, srcKind, i));
        }
    }
    free(heapCopy);
    return 1;
}

/* ---- Default Numeric Sort (all 11 TypedArray kinds) ---- */

static inline uint32_t ch_f32_order_key(float f) {
    if (f != f) return UINT32_MAX;
    uint32_t u;
    memcpy(&u, &f, 4u);
    return (u >> 31) ? ~u : (u ^ 0x80000000u);
}

static inline uint64_t ch_f64_order_key(double d) {
    if (d != d) return UINT64_MAX;
    uint64_t u;
    memcpy(&u, &d, 8u);
    return (u >> 63) ? ~u : (u ^ 0x8000000000000000ULL);
}

/* Unaligned-safe typed introsort generator (median-of-3 quicksort + heapsort depth guard + insertion sort). */
#define CH_TA_DEFINE_INTROSORT(NAME, T, LESS) \
static inline T NAME##_load(const uint8_t *base, size_t idx) { \
    T v; \
    memcpy(&v, base + idx * sizeof(T), sizeof(T)); \
    return v; \
} \
static inline void NAME##_store(uint8_t *base, size_t idx, T v) { \
    memcpy(base + idx * sizeof(T), &v, sizeof(T)); \
} \
static inline void NAME##_swap(uint8_t *base, size_t a, size_t b) { \
    const T va = NAME##_load(base, a); \
    const T vb = NAME##_load(base, b); \
    NAME##_store(base, a, vb); \
    NAME##_store(base, b, va); \
} \
static void NAME##_insertion(uint8_t *base, size_t lo, size_t hi) { \
    for (size_t i = lo + 1u; i < hi; i++) { \
        const T key = NAME##_load(base, i); \
        size_t j = i; \
        while (j > lo) { \
            const T prev = NAME##_load(base, j - 1u); \
            if (!LESS(key, prev)) break; \
            NAME##_store(base, j, prev); \
            j--; \
        } \
        NAME##_store(base, j, key); \
    } \
} \
static void NAME##_sift_down(uint8_t *base, size_t off, size_t n, size_t root) { \
    const T val = NAME##_load(base, off + root); \
    while (1) { \
        size_t child = root * 2u + 1u; \
        if (child >= n) break; \
        T cval = NAME##_load(base, off + child); \
        if (child + 1u < n) { \
            const T rval = NAME##_load(base, off + child + 1u); \
            if (LESS(cval, rval)) { child++; cval = rval; } \
        } \
        if (!LESS(val, cval)) break; \
        NAME##_store(base, off + root, cval); \
        root = child; \
    } \
    NAME##_store(base, off + root, val); \
} \
static void NAME##_heapsort(uint8_t *base, size_t lo, size_t hi) { \
    const size_t n = hi - lo; \
    if (n <= 1u) return; \
    for (size_t i = n / 2u; i > 0u; i--) NAME##_sift_down(base, lo, n, i - 1u); \
    for (size_t i = n - 1u; i > 0u; i--) { \
        NAME##_swap(base, lo, lo + i); \
        NAME##_sift_down(base, lo, i, 0u); \
    } \
} \
static void NAME##_intro(uint8_t *base, size_t lo, size_t hi, int depthLimit) { \
    while (hi - lo > 24u) { \
        if (depthLimit == 0) { \
            NAME##_heapsort(base, lo, hi); \
            return; \
        } \
        depthLimit--; \
        const size_t mid = lo + ((hi - lo) >> 1); \
        const size_t last = hi - 1u; \
        if (LESS(NAME##_load(base, mid), NAME##_load(base, lo))) NAME##_swap(base, lo, mid); \
        if (LESS(NAME##_load(base, last), NAME##_load(base, lo))) NAME##_swap(base, lo, last); \
        if (LESS(NAME##_load(base, last), NAME##_load(base, mid))) NAME##_swap(base, mid, last); \
        const T pivot = NAME##_load(base, mid); \
        size_t i = lo, j = last; \
        while (1) { \
            while (LESS(NAME##_load(base, i), pivot)) i++; \
            while (LESS(pivot, NAME##_load(base, j))) j--; \
            if (i >= j) break; \
            NAME##_swap(base, i, j); \
            i++; \
            j--; \
        } \
        const size_t split = j + 1u; \
        if (split - lo < hi - split) { \
            NAME##_intro(base, lo, split, depthLimit); \
            lo = split; \
        } else { \
            NAME##_intro(base, split, hi, depthLimit); \
            hi = split; \
        } \
    } \
    NAME##_insertion(base, lo, hi); \
} \
static void NAME##_sort(uint8_t *base, size_t len) { \
    if (len <= 1u) return; \
    int depth = 0; \
    for (size_t n = len; n > 1u; n >>= 1) depth++; \
    NAME##_intro(base, 0u, len, depth * 2); \
}

#define CH_LESS_STD(a, b) ((a) < (b))
#define CH_LESS_F32(a, b) (ch_f32_order_key(a) < ch_f32_order_key(b))
#define CH_LESS_F64(a, b) (ch_f64_order_key(a) < ch_f64_order_key(b))

CH_TA_DEFINE_INTROSORT(ch_ta_s_i16, int16_t, CH_LESS_STD)
CH_TA_DEFINE_INTROSORT(ch_ta_s_u16, uint16_t, CH_LESS_STD)
CH_TA_DEFINE_INTROSORT(ch_ta_s_i32, int32_t, CH_LESS_STD)
CH_TA_DEFINE_INTROSORT(ch_ta_s_u32, uint32_t, CH_LESS_STD)
CH_TA_DEFINE_INTROSORT(ch_ta_s_f32, float, CH_LESS_F32)
CH_TA_DEFINE_INTROSORT(ch_ta_s_f64, double, CH_LESS_F64)
CH_TA_DEFINE_INTROSORT(ch_ta_s_i64, int64_t, CH_LESS_STD)
CH_TA_DEFINE_INTROSORT(ch_ta_s_u64, uint64_t, CH_LESS_STD)

void ch_ta_sort_default(uint8_t *base, uint16_t kind, size_t len) {
    if (len <= 1u || base == NULL) return;
    switch (kind) {
    case CH_TA_UINT8:
    case CH_TA_UINT8_CLAMPED: {
        if (len < 64u) {
            for (size_t i = 1u; i < len; i++) {
                const uint8_t key = base[i];
                size_t j = i;
                while (j > 0u && base[j - 1u] > key) { base[j] = base[j - 1u]; j--; }
                base[j] = key;
            }
            return;
        }
        size_t counts[256] = { 0 };
        for (size_t i = 0u; i < len; i++) counts[base[i]]++;
        size_t pos = 0u;
        for (uint32_t b = 0u; b < 256u; b++) {
            const size_t c = counts[b];
            if (c > 0u) {
                memset(base + pos, (int)b, c);
                pos += c;
            }
        }
        return;
    }
    case CH_TA_INT8: {
        if (len < 64u) {
            for (size_t i = 1u; i < len; i++) {
                const int8_t key = (int8_t)base[i];
                size_t j = i;
                while (j > 0u && (int8_t)base[j - 1u] > key) { base[j] = base[j - 1u]; j--; }
                base[j] = (uint8_t)key;
            }
            return;
        }
        size_t counts[256] = { 0 };
        for (size_t i = 0u; i < len; i++) counts[(uint8_t)(base[i] ^ 0x80u)]++;
        size_t pos = 0u;
        for (uint32_t b = 0u; b < 256u; b++) {
            const size_t c = counts[b];
            if (c > 0u) {
                memset(base + pos, (int)(uint8_t)(b ^ 0x80u), c);
                pos += c;
            }
        }
        return;
    }
    case CH_TA_INT16: ch_ta_s_i16_sort(base, len); return;
    case CH_TA_UINT16: ch_ta_s_u16_sort(base, len); return;
    case CH_TA_INT32: ch_ta_s_i32_sort(base, len); return;
    case CH_TA_UINT32: ch_ta_s_u32_sort(base, len); return;
    case CH_TA_FLOAT32: ch_ta_s_f32_sort(base, len); return;
    case CH_TA_FLOAT64: ch_ta_s_f64_sort(base, len); return;
    case CH_TA_BIGINT64: ch_ta_s_i64_sort(base, len); return;
    case CH_TA_BIGUINT64: ch_ta_s_u64_sort(base, len); return;
    default: return;
    }
}

/* ---- Search (indexOf / lastIndexOf / includes) ---- */

int64_t ch_ta_search_numeric(
    const uint8_t *base,
    uint16_t kind,
    size_t len,
    size_t from,
    int backwards,
    int isIncludes,
    uint64_t searchVal
) {
    if (len == 0u || base == NULL || !ch_is_number(searchVal)) return -1;
    if (!backwards && from >= len) return -1;
    if (backwards && from >= len) from = len - 1u;

    const double sd = ch_u64_to_f64(searchVal);
    if (sd != sd) {
        if (!isIncludes) return -1;
        if (kind == CH_TA_FLOAT32) {
            if (!backwards) {
                for (size_t i = from; i < len; i++) {
                    float f;
                    memcpy(&f, base + i * 4u, 4u);
                    if (f != f) return (int64_t)i;
                }
            } else {
                for (size_t i = from + 1u; i > 0u; i--) {
                    float f;
                    memcpy(&f, base + (i - 1u) * 4u, 4u);
                    if (f != f) return (int64_t)(i - 1u);
                }
            }
        } else if (kind == CH_TA_FLOAT64) {
            if (!backwards) {
                for (size_t i = from; i < len; i++) {
                    double d;
                    memcpy(&d, base + i * 8u, 8u);
                    if (d != d) return (int64_t)i;
                }
            } else {
                for (size_t i = from + 1u; i > 0u; i--) {
                    double d;
                    memcpy(&d, base + (i - 1u) * 8u, 8u);
                    if (d != d) return (int64_t)(i - 1u);
                }
            }
        }
        return -1;
    }

    switch (kind) {
    case CH_TA_UINT8:
    case CH_TA_UINT8_CLAMPED: {
        if (!isfinite(sd) || sd < 0.0 || sd > 255.0 || trunc(sd) != sd) return -1;
        const uint8_t target = (uint8_t)sd;
        if (!backwards) {
            const uint8_t *hit = (const uint8_t *)memchr(base + from, target, len - from);
            return hit != NULL ? (int64_t)(hit - base) : -1;
        }
        for (size_t i = from + 1u; i > 0u; i--) {
            if (base[i - 1u] == target) return (int64_t)(i - 1u);
        }
        return -1;
    }
    case CH_TA_INT8: {
        if (!isfinite(sd) || sd < -128.0 || sd > 127.0 || trunc(sd) != sd) return -1;
        const uint8_t target = (uint8_t)(int8_t)sd;
        if (!backwards) {
            const uint8_t *hit = (const uint8_t *)memchr(base + from, target, len - from);
            return hit != NULL ? (int64_t)(hit - base) : -1;
        }
        for (size_t i = from + 1u; i > 0u; i--) {
            if (base[i - 1u] == target) return (int64_t)(i - 1u);
        }
        return -1;
    }
    case CH_TA_INT16: {
        if (!isfinite(sd) || sd < -32768.0 || sd > 32767.0 || trunc(sd) != sd) return -1;
        const int16_t target = (int16_t)sd;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                int16_t v;
                memcpy(&v, base + i * 2u, 2u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                int16_t v;
                memcpy(&v, base + (i - 1u) * 2u, 2u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    case CH_TA_UINT16: {
        if (!isfinite(sd) || sd < 0.0 || sd > 65535.0 || trunc(sd) != sd) return -1;
        const uint16_t target = (uint16_t)sd;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                uint16_t v;
                memcpy(&v, base + i * 2u, 2u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                uint16_t v;
                memcpy(&v, base + (i - 1u) * 2u, 2u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    case CH_TA_INT32: {
        if (!isfinite(sd) || sd < -2147483648.0 || sd > 2147483647.0 || trunc(sd) != sd) return -1;
        const int32_t target = (int32_t)sd;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                int32_t v;
                memcpy(&v, base + i * 4u, 4u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                int32_t v;
                memcpy(&v, base + (i - 1u) * 4u, 4u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    case CH_TA_UINT32: {
        if (!isfinite(sd) || sd < 0.0 || sd > 4294967295.0 || trunc(sd) != sd) return -1;
        const uint32_t target = (uint32_t)sd;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                uint32_t v;
                memcpy(&v, base + i * 4u, 4u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                uint32_t v;
                memcpy(&v, base + (i - 1u) * 4u, 4u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    case CH_TA_FLOAT32: {
        const float target = (float)sd;
        if ((double)target != sd) return -1;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                float v;
                memcpy(&v, base + i * 4u, 4u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                float v;
                memcpy(&v, base + (i - 1u) * 4u, 4u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    case CH_TA_FLOAT64: {
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                double v;
                memcpy(&v, base + i * 8u, 8u);
                if (v == sd) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                double v;
                memcpy(&v, base + (i - 1u) * 8u, 8u);
                if (v == sd) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    default:
        return -1;
    }
}

int64_t ch_ta_search_bigint(
    const uint8_t *cage,
    const uint8_t *base,
    uint16_t kind,
    size_t len,
    size_t from,
    int backwards,
    uint64_t searchVal
) {
    if (len == 0u || base == NULL || !ch_bigint_is_cell(cage, searchVal)) return -1;
    if (!backwards && from >= len) return -1;
    if (backwards && from >= len) from = len - 1u;

    const uint32_t off = ch_as_ptr(searchVal);
    ChBigIntCell cell;
    memcpy(&cell, cage + off, sizeof(cell));
    const uint32_t nLimbs = cell.header.extra;
    const int isNeg = (cell.header.aux & 1u) != 0u;
    if (nLimbs > 1u) return -1;
    uint64_t mag = 0u;
    if (nLimbs == 1u) memcpy(&mag, cage + off + sizeof(ChBigIntCell), 8u);

    if (kind == CH_TA_BIGINT64) {
        if (isNeg) {
            if (mag > 0x8000000000000000ULL) return -1;
        } else {
            if (mag > 0x7FFFFFFFFFFFFFFFULL) return -1;
        }
        const int64_t target = isNeg ? (int64_t)(0ULL - mag) : (int64_t)mag;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                int64_t v;
                memcpy(&v, base + i * 8u, 8u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                int64_t v;
                memcpy(&v, base + (i - 1u) * 8u, 8u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }

    if (kind == CH_TA_BIGUINT64) {
        if (isNeg && mag != 0u) return -1;
        const uint64_t target = mag;
        if (!backwards) {
            for (size_t i = from; i < len; i++) {
                uint64_t v;
                memcpy(&v, base + i * 8u, 8u);
                if (v == target) return (int64_t)i;
            }
        } else {
            for (size_t i = from + 1u; i > 0u; i--) {
                uint64_t v;
                memcpy(&v, base + (i - 1u) * 8u, 8u);
                if (v == target) return (int64_t)(i - 1u);
            }
        }
        return -1;
    }
    return -1;
}

/* ---- Join ---- */

static inline uint32_t ch_ta_fmt_u64(uint8_t *dst, uint64_t v) {
    uint8_t tmp[24];
    uint32_t n = 0u;
    do {
        tmp[n++] = (uint8_t)('0' + (v % 10u));
        v /= 10u;
    } while (v != 0u);
    for (uint32_t i = 0u; i < n; i++) dst[i] = tmp[n - 1u - i];
    return n;
}

static inline uint32_t ch_ta_fmt_i64(uint8_t *dst, int64_t v) {
    if (v < 0) {
        dst[0] = '-';
        return 1u + ch_ta_fmt_u64(dst + 1u, (uint64_t)(0ULL - (uint64_t)v));
    }
    return ch_ta_fmt_u64(dst, (uint64_t)v);
}

static inline int ch_ta_buf_ensure(
    uint8_t **buf,
    size_t *cap,
    size_t need,
    uint8_t *stackBuf,
    uint8_t **heapBuf
) {
    if (need <= *cap) return 1;
    size_t newCap = *cap < 256u ? 256u : *cap;
    while (newCap < need) {
        if (newCap > SIZE_MAX / 2u) return 0;
        newCap *= 2u;
    }
    uint8_t *next;
    if (*buf == stackBuf) {
        next = (uint8_t *)malloc(newCap);
        if (next == NULL) return 0;
        memcpy(next, stackBuf, *cap);
    } else {
        next = (uint8_t *)realloc(*heapBuf, newCap);
        if (next == NULL) return 0;
    }
    *heapBuf = next;
    *buf = next;
    *cap = newCap;
    return 1;
}

int ch_ta_join_to_buf(
    const uint8_t *base,
    uint16_t kind,
    size_t len,
    const uint8_t *sep,
    size_t sepLen,
    uint8_t *stackBuf,
    size_t stackCap,
    uint8_t **outHeapBuf,
    const uint8_t **outPtr,
    size_t *outLen
) {
    *outHeapBuf = NULL;
    if (len == 0u) {
        *outPtr = stackBuf;
        *outLen = 0u;
        return 1;
    }
    if (base == NULL) return 0;

    /* Pre-size conservatively to avoid repeated reallocs on large TypedArrays. */
    const size_t estPerElem = (kind == CH_TA_UINT8 || kind == CH_TA_UINT8_CLAMPED || kind == CH_TA_INT8) ? 4u : 12u;
    size_t cap = stackCap;
    uint8_t *buf = stackBuf;
    uint8_t *heapBuf = NULL;
    if (len > 32u && sepLen <= 1024u) {
        const size_t perElem = estPerElem + sepLen;
        if (len <= (SIZE_MAX - 32u) / perElem) {
            const size_t est = len * perElem + 32u;
            if (est > cap) {
                heapBuf = (uint8_t *)malloc(est);
                if (heapBuf == NULL) return 0;
                buf = heapBuf;
                cap = est;
            }
        }
    }

    size_t pos = 0u;
    for (size_t i = 0u; i < len; i++) {
        if (i > 0u && sepLen > 0u) {
            if (!ch_ta_buf_ensure(&buf, &cap, pos + sepLen + 40u, stackBuf, &heapBuf)) {
                free(heapBuf);
                return 0;
            }
            memcpy(buf + pos, sep, sepLen);
            pos += sepLen;
        } else if (pos + 40u > cap) {
            if (!ch_ta_buf_ensure(&buf, &cap, pos + 40u, stackBuf, &heapBuf)) {
                free(heapBuf);
                return 0;
            }
        }
        switch (kind) {
        case CH_TA_UINT8:
        case CH_TA_UINT8_CLAMPED:
            pos += ch_ta_fmt_u64(buf + pos, base[i]);
            break;
        case CH_TA_INT8:
            pos += ch_ta_fmt_i64(buf + pos, (int8_t)base[i]);
            break;
        case CH_TA_INT16: {
            int16_t v;
            memcpy(&v, base + i * 2u, 2u);
            pos += ch_ta_fmt_i64(buf + pos, v);
            break;
        }
        case CH_TA_UINT16: {
            uint16_t v;
            memcpy(&v, base + i * 2u, 2u);
            pos += ch_ta_fmt_u64(buf + pos, v);
            break;
        }
        case CH_TA_INT32: {
            int32_t v;
            memcpy(&v, base + i * 4u, 4u);
            pos += ch_ta_fmt_i64(buf + pos, v);
            break;
        }
        case CH_TA_UINT32: {
            uint32_t v;
            memcpy(&v, base + i * 4u, 4u);
            pos += ch_ta_fmt_u64(buf + pos, v);
            break;
        }
        case CH_TA_FLOAT32: {
            float f;
            memcpy(&f, base + i * 4u, 4u);
            pos += chamois_ecma_number_to_ascii((double)f, buf + pos);
            break;
        }
        case CH_TA_FLOAT64: {
            double d;
            memcpy(&d, base + i * 8u, 8u);
            pos += chamois_ecma_number_to_ascii(d, buf + pos);
            break;
        }
        case CH_TA_BIGINT64: {
            int64_t v;
            memcpy(&v, base + i * 8u, 8u);
            pos += ch_ta_fmt_i64(buf + pos, v);
            break;
        }
        case CH_TA_BIGUINT64: {
            uint64_t v;
            memcpy(&v, base + i * 8u, 8u);
            pos += ch_ta_fmt_u64(buf + pos, v);
            break;
        }
        default:
            break;
        }
    }

    *outHeapBuf = heapBuf;
    *outPtr = buf;
    *outLen = pos;
    return 1;
}

/* ---- Interpreter / AOT Fast-Path Entry Point ---- */

static inline int ch_ta_alloc_bigint64_nursery(ChVmState *vm, uint64_t bits, int isSigned, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    int isNeg = 0;
    uint64_t mag = bits;
    if (isSigned && (int64_t)bits < 0) {
        isNeg = 1;
        mag = 0ULL - bits;
    }
    const uint32_t limbs = mag == 0u ? 0u : 1u;
    const uint32_t sz = (uint32_t)((sizeof(ChBigIntCell) + (size_t)limbs * 8u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChBigIntCell cell;
    cell.header.kind = CH_CELL_BIGINT;
    cell.header.flags = vm->allocFlags;
    cell.header.aux = (uint16_t)(isNeg ? 1u : 0u);
    cell.header.extra = limbs;
    memcpy(vm->cageBase + off, &cell, sizeof(cell));
    if (limbs != 0u) memcpy(vm->cageBase + off + sizeof(ChBigIntCell), &mag, 8u);
    *out = CH_PTAG_CELL | (uint64_t)off;
    return 1;
}

int ch_ta_call_fast(
    ChVmState *vm,
    uint32_t fastKind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    uint8_t *const cage = vm->cageBase;

    if (fastKind == CH_NATIVE_FAST_AB_IS_VIEW) {
        if (argc == 0u || !ch_is_object(args[0])) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        const uint32_t off = ch_as_ptr(args[0]);
        if (off == 0u) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        const uint8_t k = cage[off];
        *out = (k == CH_CELL_TYPED_ARRAY || k == CH_CELL_DATA_VIEW) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }

    const int forWrite = (fastKind == CH_NATIVE_FAST_TA_FILL ||
                          fastKind == CH_NATIVE_FAST_TA_COPY_WITHIN ||
                          fastKind == CH_NATIVE_FAST_TA_SET ||
                          fastKind == CH_NATIVE_FAST_TA_REVERSE ||
                          fastKind == CH_NATIVE_FAST_TA_SORT);
    uint16_t taKind = 0u;
    uint32_t len = 0u;
    uint8_t *base = NULL;
    uint32_t bufOff = 0u;
    if (!ch_ta_validate_view(cage, thisVal, forWrite, &taKind, &len, &base, &bufOff)) return 0;

    switch (fastKind) {
    case CH_NATIVE_FAST_TA_AT: {
        int64_t rel = 0;
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(args[0])) return 0;
            const double d = ch_u64_to_f64(args[0]);
            if (d == d) {
                if (!isfinite(d) || d >= (double)len || d < -(double)len - 1.0) {
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                rel = (int64_t)trunc(d);
            }
        }
        const int64_t k = rel >= 0 ? rel : (int64_t)len + rel;
        if (k < 0 || k >= (int64_t)len) {
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        if (ch_ta_is_bigint(taKind)) {
            uint64_t bits;
            memcpy(&bits, base + (size_t)k * 8u, 8u);
            return ch_ta_alloc_bigint64_nursery(vm, bits, taKind == CH_TA_BIGINT64, out);
        }
        return ch_typed_array_load(taKind, base, (uint32_t)k, out);
    }

    case CH_NATIVE_FAST_TA_FILL: {
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
        if (argc >= 3u && args[2] != CH_ETAG_UNDEFINED && !ch_is_number(args[2])) return 0;
        const uint32_t start = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[1]), len) : 0u;
        const uint32_t end = (argc >= 3u && args[2] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[2]), len) : len;
        if (ch_ta_is_bigint(taKind)) {
            if (argc == 0u || !ch_bigint_is_cell(cage, args[0])) return 0;
            const uint64_t bits = ch_bigint_to_uint64_trunc(cage, args[0]);
            ch_ta_fill_i64(base, taKind, start, end, bits);
            *out = thisVal;
            return 1;
        }
        double fillNum = NAN;
        if (argc >= 1u) {
            if (!ch_try_prim_to_number(args[0], &fillNum)) return 0;
        }
        ch_ta_fill_numeric(base, taKind, start, end, fillNum);
        *out = thisVal;
        return 1;
    }

    case CH_NATIVE_FAST_TA_COPY_WITHIN: {
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED && !ch_is_number(args[0])) return 0;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
        if (argc >= 3u && args[2] != CH_ETAG_UNDEFINED && !ch_is_number(args[2])) return 0;
        const uint32_t to = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[0]), len) : 0u;
        const uint32_t from = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[1]), len) : 0u;
        const uint32_t fin = (argc >= 3u && args[2] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[2]), len) : len;
        if (fin > from && len > to) {
            const uint32_t a = fin - from;
            const uint32_t b = len - to;
            const uint32_t count = a < b ? a : b;
            if (count > 0u) {
                const size_t es = ch_typed_array_elem_size(taKind);
                memmove(base + (size_t)to * es, base + (size_t)from * es, (size_t)count * es);
            }
        }
        *out = thisVal;
        return 1;
    }

    case CH_NATIVE_FAST_TA_REVERSE:
        ch_ta_reverse(base, taKind, len);
        *out = thisVal;
        return 1;

    case CH_NATIVE_FAST_TA_SORT:
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) return 0;
        ch_ta_sort_default(base, taKind, len);
        *out = thisVal;
        return 1;

    case CH_NATIVE_FAST_TA_INDEX_OF:
    case CH_NATIVE_FAST_TA_INCLUDES: {
        const int isInc = (fastKind == CH_NATIVE_FAST_TA_INCLUDES);
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
        if (len == 0u) {
            *out = isInc ? CH_ETAG_FALSE : ch_f64_to_u64_nonan(-1.0);
            return 1;
        }
        const uint32_t from = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED)
            ? ch_ta_clamp_rel(ch_u64_to_f64(args[1]), len) : 0u;
        const uint64_t search = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
        const int64_t idx = ch_ta_is_bigint(taKind)
            ? ch_ta_search_bigint(cage, base, taKind, len, from, 0, search)
            : ch_ta_search_numeric(base, taKind, len, from, 0, isInc, search);
        *out = isInc ? (idx >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE) : ch_f64_to_u64_nonan((double)idx);
        return 1;
    }

    case CH_NATIVE_FAST_TA_LAST_INDEX_OF: {
        if (argc >= 2u && !ch_is_number(args[1])) return 0;
        if (len == 0u) {
            *out = ch_f64_to_u64_nonan(-1.0);
            return 1;
        }
        int64_t from;
        if (argc >= 2u) {
            const double d = ch_u64_to_f64(args[1]);
            if (d != d) {
                from = 0;
            } else if (!isfinite(d)) {
                from = d < 0.0 ? -1 : (int64_t)len - 1;
            } else {
                const double t = trunc(d);
                from = t >= 0.0 ? (t >= (double)len ? (int64_t)len - 1 : (int64_t)t)
                                : (int64_t)len + (int64_t)t;
            }
        } else {
            from = (int64_t)len - 1;
        }
        if (from < 0) {
            *out = ch_f64_to_u64_nonan(-1.0);
            return 1;
        }
        const uint64_t search = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
        const int64_t idx = ch_ta_is_bigint(taKind)
            ? ch_ta_search_bigint(cage, base, taKind, len, (size_t)from, 1, search)
            : ch_ta_search_numeric(base, taKind, len, (size_t)from, 1, 0, search);
        *out = ch_f64_to_u64_nonan((double)idx);
        return 1;
    }

    case CH_NATIVE_FAST_TA_SET: {
        if (argc < 1u || !ch_is_object(args[0])) return 0;
        uint32_t offset = 0u;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(args[1])) return 0;
            const double od = ch_u64_to_f64(args[1]);
            const double ot = (od != od) ? 0.0 : trunc(od);
            if (!isfinite(ot) || ot < 0.0 || ot > (double)len) return 0;
            offset = (uint32_t)ot;
        }
        const uint32_t srcOff = ch_as_ptr(args[0]);
        if (srcOff == 0u) return 0;
        const uint8_t srcCellKind = cage[srcOff];
        if (srcCellKind == CH_CELL_TYPED_ARRAY) {
            uint16_t srcKind = 0u;
            uint32_t srcLen = 0u;
            uint8_t *srcBase = NULL;
            uint32_t srcBufOff = 0u;
            if (!ch_ta_validate_view(cage, args[0], 0, &srcKind, &srcLen, &srcBase, &srcBufOff)) return 0;
            if (ch_ta_is_bigint(srcKind) != ch_ta_is_bigint(taKind)) return 0;
            if ((uint64_t)offset + (uint64_t)srcLen > (uint64_t)len) return 0;
            if (srcLen == 0u) { *out = CH_ETAG_UNDEFINED; return 1; }
            const size_t dstEs = ch_typed_array_elem_size(taKind);
            if (!ch_ta_convert_copy(base + (size_t)offset * dstEs, taKind, srcBase, srcKind, srcLen, bufOff == srcBufOff)) {
                return 0;
            }
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        if (srcCellKind == CH_CELL_ARRAY && !ch_ta_is_bigint(taKind)) {
            ChArrayCell ac;
            memcpy(&ac, cage + srcOff, sizeof(ac));
            if ((ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u) return 0;
            const uint32_t srcLen = ac.header.extra;
            if ((uint64_t)offset + (uint64_t)srcLen > (uint64_t)len) return 0;
            if (srcLen == 0u) { *out = CH_ETAG_UNDEFINED; return 1; }
            if (ac.storage == 0u) return 0;
            if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                ChDoubleArrayCell dc;
                memcpy(&dc, cage + ac.storage, sizeof(dc));
                if (dc.len < srcLen) return 0;
                const uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
                if (taKind == CH_TA_FLOAT64) {
                    memcpy(base + (size_t)offset * 8u, el, (size_t)srcLen * 8u);
                } else {
                    for (uint32_t i = 0u; i < srcLen; i++) {
                        double d;
                        memcpy(&d, el + (size_t)i * 8u, 8u);
                        ch_ta_write_num(base, taKind, (size_t)offset + i, d);
                    }
                }
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            if (ac.header.aux == CH_ELEM_PACKED_SV) {
                ChSmallValueArrayCell sc;
                memcpy(&sc, cage + ac.storage, sizeof(sc));
                if (sc.len < srcLen) return 0;
                const uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
                /* Pre-check all elements are side-effect-free primitives before mutating buffer. */
                for (uint32_t i = 0u; i < srcLen; i++) {
                    uint32_t sv;
                    memcpy(&sv, el + (size_t)i * 4u, 4u);
                    const uint32_t tag = sv & CH_STAG_MASK;
                    if (tag != CH_STAG_SMI && tag != CH_STAG_BOXED_DOUBLE &&
                        sv != CH_SV_UNDEFINED && sv != CH_SV_NULL && sv != CH_SV_FALSE && sv != CH_SV_TRUE) {
                        return 0;
                    }
                }
                for (uint32_t i = 0u; i < srcLen; i++) {
                    uint32_t sv;
                    memcpy(&sv, el + (size_t)i * 4u, 4u);
                    double d;
                    const uint32_t tag = sv & CH_STAG_MASK;
                    if (tag == CH_STAG_SMI) {
                        d = (double)((int32_t)sv >> 3);
                    } else if (tag == CH_STAG_BOXED_DOUBLE) {
                        memcpy(&d, cage + (sv & ~7u) + offsetof(ChBoxedDoubleCell, value), 8u);
                    } else if (sv == CH_SV_TRUE) {
                        d = 1.0;
                    } else if (sv == CH_SV_UNDEFINED) {
                        d = NAN;
                    } else {
                        d = 0.0;
                    }
                    ch_ta_write_num(base, taKind, (size_t)offset + i, d);
                }
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
        }
        return 0;
    }

    case CH_NATIVE_FAST_TA_JOIN: {
        if (vm->gcStress != 0) return 0;
        const uint8_t *sep = (const uint8_t *)",";
        uint32_t sepLen = 1u;
        uint8_t sepAscii = CH_FLAG_ASCII;
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
            if (!ch_is_string(args[0])) return 0;
            const uint32_t sOff = ch_as_ptr(args[0]);
            if (sOff == 0u) return 0;
            ChCellHeader sh;
            memcpy(&sh, cage + sOff, sizeof(sh));
            if (sh.kind == CH_CELL_STRING_INLINE) {
                sep = cage + sOff + sizeof(ChStringInlineCell);
            } else if (sh.kind == CH_CELL_STRING_EXT) {
                memcpy(&sep, cage + sOff + offsetof(ChStringExternalCell, ptr), sizeof(sep));
                if (sep == NULL && sh.extra > 0u) return 0;
            } else {
                return 0;
            }
            sepLen = sh.extra;
            sepAscii = (sh.flags & CH_FLAG_ASCII);
        }
        uint8_t stackBuf[512];
        uint8_t *heapBuf = NULL;
        const uint8_t *outPtr = NULL;
        size_t outLen = 0u;
        if (!ch_ta_join_to_buf(base, taKind, len, sep, sepLen, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen)) {
            return 0;
        }
        if (outLen > 262144u) {
            free(heapBuf);
            return 0;
        }
        const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + outLen) + 7u) & ~(size_t)7u);
        const uint32_t dstOff = vm->nurseryPtr;
        if (dstOff + sz > vm->nurseryEnd || dstOff + sz < dstOff) {
            free(heapBuf);
            return 0;
        }
        vm->nurseryPtr = dstOff + sz;
        const uint8_t strFlags = (uint8_t)(vm->allocFlags | (len <= 1u ? CH_FLAG_ASCII : sepAscii));
        ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, strFlags, 0u, (uint32_t)outLen }, 0u, 0u };
        memcpy(cage + dstOff, &hdr, sizeof(hdr));
        if (outLen > 0u) memcpy(cage + dstOff + sizeof(ChStringInlineCell), outPtr, outLen);
        free(heapBuf);
        *out = CH_PTAG_STRING | (uint64_t)dstOff;
        return 1;
    }

    default:
        return 0;
    }
}

/* ---- DataView Element Access ---- */

uint32_t ch_dv_kind_width(uint8_t kind) {
    switch (kind) {
    case CH_DV_U8:
    case CH_DV_I8:
        return 1u;
    case CH_DV_I16:
    case CH_DV_U16:
    case CH_DV_F16:
        return 2u;
    case CH_DV_I32:
    case CH_DV_U32:
    case CH_DV_F32:
        return 4u;
    case CH_DV_F64:
    case CH_DV_BI64:
    case CH_DV_BU64:
        return 8u;
    default:
        return 0u;
    }
}

static inline uint16_t ch_dv_load16(const uint8_t *p, int le) {
    return le ? (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8))
              : (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline void ch_dv_store16(uint8_t *p, uint16_t v, int le) {
    if (le) { p[0] = (uint8_t)(v & 0xFFu); p[1] = (uint8_t)(v >> 8); }
    else    { p[0] = (uint8_t)(v >> 8);    p[1] = (uint8_t)(v & 0xFFu); }
}

static inline uint32_t ch_dv_load32(const uint8_t *p, int le) {
    uint32_t raw;
    memcpy(&raw, p, 4u);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    if (le) raw = __builtin_bswap32(raw);
#else
    if (!le) raw = __builtin_bswap32(raw);
#endif
    return raw;
}

static inline void ch_dv_store32(uint8_t *p, uint32_t raw, int le) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    if (le) raw = __builtin_bswap32(raw);
#else
    if (!le) raw = __builtin_bswap32(raw);
#endif
    memcpy(p, &raw, 4u);
}

uint64_t ch_dv_read_u64(const uint8_t *p, int le) {
    uint64_t raw;
    memcpy(&raw, p, 8u);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    if (le) raw = __builtin_bswap64(raw);
#else
    if (!le) raw = __builtin_bswap64(raw);
#endif
    return raw;
}

void ch_dv_write_u64(uint8_t *p, uint64_t raw, int le) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    if (le) raw = __builtin_bswap64(raw);
#else
    if (!le) raw = __builtin_bswap64(raw);
#endif
    memcpy(p, &raw, 8u);
}

double ch_dv_read_num(const uint8_t *p, uint8_t kind, int littleEndian) {
    switch (kind) {
    case CH_DV_U8:  return (double)p[0];
    case CH_DV_I8:  return (double)(int8_t)p[0];
    case CH_DV_I16: return (double)(int16_t)ch_dv_load16(p, littleEndian);
    case CH_DV_U16: return (double)ch_dv_load16(p, littleEndian);
    case CH_DV_F16: return ch_f16_bits_to_f64(ch_dv_load16(p, littleEndian));
    case CH_DV_I32: return (double)(int32_t)ch_dv_load32(p, littleEndian);
    case CH_DV_U32: return (double)ch_dv_load32(p, littleEndian);
    case CH_DV_F32: {
        const uint32_t raw = ch_dv_load32(p, littleEndian);
        float f;
        memcpy(&f, &raw, 4u);
        return (double)f;
    }
    case CH_DV_F64: {
        const uint64_t raw = ch_dv_read_u64(p, littleEndian);
        double d;
        memcpy(&d, &raw, 8u);
        return d;
    }
    default:
        return NAN;
    }
}

void ch_dv_write_num(uint8_t *p, uint8_t kind, double val, int littleEndian) {
    switch (kind) {
    case CH_DV_U8:
        p[0] = (uint8_t)ch_f64_to_u32(val);
        return;
    case CH_DV_I8:
        p[0] = (uint8_t)(int8_t)ch_f64_to_i32(val);
        return;
    case CH_DV_I16:
        ch_dv_store16(p, (uint16_t)(int16_t)ch_f64_to_i32(val), littleEndian);
        return;
    case CH_DV_U16:
        ch_dv_store16(p, (uint16_t)ch_f64_to_u32(val), littleEndian);
        return;
    case CH_DV_F16:
        ch_dv_store16(p, ch_f64_to_f16_bits(val), littleEndian);
        return;
    case CH_DV_I32:
        ch_dv_store32(p, (uint32_t)ch_f64_to_i32(val), littleEndian);
        return;
    case CH_DV_U32:
        ch_dv_store32(p, ch_f64_to_u32(val), littleEndian);
        return;
    case CH_DV_F32: {
        const float f = (float)val;
        uint32_t raw;
        memcpy(&raw, &f, 4u);
        ch_dv_store32(p, raw, littleEndian);
        return;
    }
    case CH_DV_F64: {
        uint64_t raw;
        memcpy(&raw, &val, 8u);
        ch_dv_write_u64(p, raw, littleEndian);
        return;
    }
    default:
        return;
    }
}

static inline int ch_dv_resolve_fast(
    const ChVmState *vm, uint64_t thisVal, uint64_t offVal, uint32_t width, int isWrite, uint8_t **outPtr
) {
    if (!ch_is_object(thisVal)) return 0;
    const uint32_t dvOffCell = ch_as_ptr(thisVal);
    if (dvOffCell == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChDataViewCell dv;
    memcpy(&dv, cage + dvOffCell, sizeof(dv));
    if (dv.header.kind != CH_CELL_DATA_VIEW || dv.buffer == 0u) return 0;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + dv.buffer, sizeof(ab));
    if (ab.header.kind != CH_CELL_ARRAY_BUFFER || ab.data == NULL) return 0;
    if ((ab.header.flags & CH_FLAG_DETACHED) != 0u) return 0;
    if (isWrite && (ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0u) return 0;
    uint32_t off = 0u;
    if (offVal != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(offVal)) return 0;
        const double d = ch_u64_to_f64(offVal);
        if (!isnan(d)) {
            if (!isfinite(d)) return 0;
            const double t = trunc(d);
            if (t < 0.0 || t > (double)UINT32_MAX) return 0;
            off = (uint32_t)t;
        }
    }
    const uint64_t abLen = (uint64_t)ab.header.extra;
    const uint64_t baseOff = (uint64_t)dv.byteOffset;
    if (baseOff > abLen) return 0;
    uint64_t dvLen;
    if ((dv.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0u) {
        dvLen = abLen - baseOff;
    } else {
        dvLen = (uint64_t)dv.header.extra;
        if (baseOff + dvLen > abLen) return 0;
    }
    if ((uint64_t)off + (uint64_t)width > dvLen) return 0;
    *outPtr = ab.data + baseOff + off;
    return 1;
}

static inline int ch_dv_le_arg(const uint64_t *args, uint32_t argc, uint32_t idx, int *outLe) {
    if (idx >= argc) { *outLe = 0; return 1; }
    const uint64_t v = args[idx];
    if (v == CH_ETAG_FALSE || v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL) { *outLe = 0; return 1; }
    if (v == CH_ETAG_TRUE) { *outLe = 1; return 1; }
    if (ch_is_number(v)) {
        const double d = ch_u64_to_f64(v);
        *outLe = (d != 0.0 && !isnan(d)) ? 1 : 0;
        return 1;
    }
    return 0;
}

static inline int ch_dv_num_arg(const uint64_t *args, uint32_t argc, double *outVal) {
    if (argc < 2u || args[1] == CH_ETAG_UNDEFINED) { *outVal = NAN; return 1; }
    const uint64_t v = args[1];
    if (ch_is_number(v)) { *outVal = ch_u64_to_f64(v); return 1; }
    if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL) { *outVal = 0.0; return 1; }
    if (v == CH_ETAG_TRUE) { *outVal = 1.0; return 1; }
    return 0;
}

int ch_dv_call_fast(
    ChVmState *vm,
    uint32_t fastKind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    uint8_t dvKind;
    int isWrite = 0;
    switch (fastKind) {
    case CH_NATIVE_FAST_DV_GET_U8:   dvKind = CH_DV_U8;   break;
    case CH_NATIVE_FAST_DV_SET_U8:   dvKind = CH_DV_U8;   isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_I8:   dvKind = CH_DV_I8;   break;
    case CH_NATIVE_FAST_DV_SET_I8:   dvKind = CH_DV_I8;   isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_U16:  dvKind = CH_DV_U16;  break;
    case CH_NATIVE_FAST_DV_SET_U16:  dvKind = CH_DV_U16;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_I16:  dvKind = CH_DV_I16;  break;
    case CH_NATIVE_FAST_DV_SET_I16:  dvKind = CH_DV_I16;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_F16:  dvKind = CH_DV_F16;  break;
    case CH_NATIVE_FAST_DV_SET_F16:  dvKind = CH_DV_F16;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_U32:  dvKind = CH_DV_U32;  break;
    case CH_NATIVE_FAST_DV_SET_U32:  dvKind = CH_DV_U32;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_I32:  dvKind = CH_DV_I32;  break;
    case CH_NATIVE_FAST_DV_SET_I32:  dvKind = CH_DV_I32;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_F32:  dvKind = CH_DV_F32;  break;
    case CH_NATIVE_FAST_DV_SET_F32:  dvKind = CH_DV_F32;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_F64:  dvKind = CH_DV_F64;  break;
    case CH_NATIVE_FAST_DV_SET_F64:  dvKind = CH_DV_F64;  isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_BI64: dvKind = CH_DV_BI64; break;
    case CH_NATIVE_FAST_DV_SET_BI64: dvKind = CH_DV_BI64; isWrite = 1; break;
    case CH_NATIVE_FAST_DV_GET_BU64: dvKind = CH_DV_BU64; break;
    case CH_NATIVE_FAST_DV_SET_BU64: dvKind = CH_DV_BU64; isWrite = 1; break;
    default:
        return 0;
    }

    const uint32_t width = ch_dv_kind_width(dvKind);
    const uint64_t offVal = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
    uint8_t *p = NULL;

    if (!isWrite) {
        int le = 0;
        if (width > 1u && !ch_dv_le_arg(args, argc, 1u, &le)) return 0;
        if (!ch_dv_resolve_fast(vm, thisVal, offVal, width, 0, &p)) return 0;
        if (dvKind == CH_DV_BI64 || dvKind == CH_DV_BU64) {
            const uint64_t bits = ch_dv_read_u64(p, le);
            return ch_ta_alloc_bigint64_nursery(vm, bits, dvKind == CH_DV_BI64, out);
        }
        *out = ch_f64_to_u64(ch_dv_read_num(p, dvKind, le));
        return 1;
    }

    int le = 0;
    if (width > 1u && !ch_dv_le_arg(args, argc, 2u, &le)) return 0;
    if (dvKind == CH_DV_BI64 || dvKind == CH_DV_BU64) {
        if (argc < 2u || !ch_bigint_is_cell(vm->cageBase, args[1])) return 0;
        if (!ch_dv_resolve_fast(vm, thisVal, offVal, width, 1, &p)) return 0;
        const uint64_t bits = ch_bigint_to_uint64_trunc(vm->cageBase, args[1]);
        ch_dv_write_u64(p, bits, le);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    double dv = NAN;
    if (!ch_dv_num_arg(args, argc, &dv)) return 0;
    if (!ch_dv_resolve_fast(vm, thisVal, offVal, width, 1, &p)) return 0;
    ch_dv_write_num(p, dvKind, dv, le);
    *out = CH_ETAG_UNDEFINED;
    return 1;
}
