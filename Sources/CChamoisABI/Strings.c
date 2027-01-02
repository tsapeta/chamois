/*
 * Native C11 WTF-8 String operations and interpreter/AOT fast paths (Strings.c).
 *
 * Implements ES2024 isWellFormed / toWellFormed, codePointAt, String.fromCodePoint,
 * and UTF-16-indexed non-ASCII WTF-8 slice/substring/substr, indexOf/lastIndexOf/
 * includes/startsWith/endsWith, repeat, padStart/padEnd, and replaceAll without
 * Swift [UInt16] allocations.
 *
 * Strict-aliasing and Clang UBSan clean.
 */

#include "include/Strings.h"
#include "include/ChamoisPlatform.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

static inline int ch_str_get_span(
    const uint8_t *cage,
    uint64_t val,
    const uint8_t **outBytes,
    uint32_t *outByteLen,
    uint8_t *outFlags
) {
    if (!ch_is_string(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *outBytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        const uint8_t *p = NULL;
        memcpy(&p, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(p));
        if (p == NULL && hdr.extra > 0u) return 0;
        *outBytes = p;
    } else {
        return 0;
    }
    *outByteLen = hdr.extra;
    *outFlags = hdr.flags;
    return 1;
}

static inline uint32_t ch_str_utf16_count_span(const uint8_t *p, size_t n) {
    uint32_t u = 0u;
    size_t i = 0u;
    while (i < n) {
        const uint8_t b = p[i];
        if (b < 0x80u) { u += 1u; i += 1u; }
        else if (b < 0xE0u) { u += 1u; i += 2u; }
        else if (b < 0xF0u) { u += 1u; i += 3u; }
        else { u += 2u; i += 4u; }
    }
    return u;
}

static inline int ch_str_bytes_are_ascii(const uint8_t *p, size_t n) {
    size_t i = 0u;
    while (i + 8u <= n) {
        uint64_t w;
        memcpy(&w, p + i, 8u);
        if ((w & 0x8080808080808080ULL) != 0u) return 0;
        i += 8u;
    }
    while (i < n) {
        if (p[i++] >= 0x80u) return 0;
    }
    return 1;
}

static inline int ch_wtf8_ends_high_surr(const uint8_t *p, size_t n) {
    return n >= 3u && p[n - 3u] == 0xEDu && (p[n - 2u] & 0xF0u) == 0xA0u;
}

static inline int ch_wtf8_starts_low_surr(const uint8_t *p, size_t n) {
    return n >= 3u && p[0] == 0xEDu && (p[1] & 0xF0u) == 0xB0u;
}

static inline uint32_t ch_wtf8_encode_cp(uint32_t cp, uint8_t *dst) {
    if (cp < 0x80u) {
        dst[0] = (uint8_t)cp;
        return 1u;
    }
    if (cp < 0x800u) {
        dst[0] = (uint8_t)(0xC0u | (cp >> 6));
        dst[1] = (uint8_t)(0x80u | (cp & 0x3Fu));
        return 2u;
    }
    if (cp < 0x10000u) {
        dst[0] = (uint8_t)(0xE0u | (cp >> 12));
        dst[1] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[2] = (uint8_t)(0x80u | (cp & 0x3Fu));
        return 3u;
    }
    dst[0] = (uint8_t)(0xF0u | (cp >> 18));
    dst[1] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
    dst[2] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
    dst[3] = (uint8_t)(0x80u | (cp & 0x3Fu));
    return 4u;
}

/* Appends canonical WTF-8 `src[0..srcLen)` onto `dst[*pos]`, merging a trailing lone high
 * surrogate in `dst` with a leading lone low surrogate in `src` to preserve canonical WTF-8. */
static inline void ch_wtf8_append_canonical(uint8_t *dst, size_t *pos, const uint8_t *src, size_t srcLen) {
    if (srcLen == 0u) return;
    if (ch_wtf8_ends_high_surr(dst, *pos) && ch_wtf8_starts_low_surr(src, srcLen)) {
        const size_t p = *pos;
        const uint32_t hi = ((uint32_t)(dst[p - 3u] & 0x0Fu) << 12) |
                            ((uint32_t)(dst[p - 2u] & 0x3Fu) << 6) |
                            (uint32_t)(dst[p - 1u] & 0x3Fu);
        const uint32_t lo = ((uint32_t)(src[0] & 0x0Fu) << 12) |
                            ((uint32_t)(src[1] & 0x3Fu) << 6) |
                            (uint32_t)(src[2] & 0x3Fu);
        const uint32_t cp = 0x10000u + ((hi - 0xD800u) << 10) + (lo - 0xDC00u);
        *pos = p - 3u + ch_wtf8_encode_cp(cp, dst + p - 3u);
        if (srcLen > 3u) {
            memcpy(dst + *pos, src + 3u, srcLen - 3u);
            *pos += srcLen - 3u;
        }
        return;
    }
    memcpy(dst + *pos, src, srcLen);
    *pos += srcLen;
}

static inline uint8_t *ch_str_alloc_tmp(size_t need, uint8_t *stackBuf, size_t stackCap, uint8_t **outHeapBuf) {
    if (need <= stackCap) {
        *outHeapBuf = NULL;
        return stackBuf;
    }
    uint8_t *h = (uint8_t *)malloc(need > 0u ? need : 1u);
    *outHeapBuf = h;
    return h;
}

static inline int ch_str_alloc_nursery_inline(
    ChVmState *vm,
    const uint8_t *bytes,
    uint32_t byteLen,
    int isAscii,
    uint32_t cachedUtf16Len,
    uint64_t *out
) {
    if (vm->gcStress != 0) return 0;
    if (byteLen == 0u && vm->regExpEmptyStrOff != 0u) {
        *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
        return 1;
    }
    if (byteLen == 1u && isAscii && vm->asciiCharStrings != NULL) {
        const uint64_t cached = vm->asciiCharStrings[bytes[0]];
        if (cached != 0u) {
            *out = cached;
            return 1;
        }
    }
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)byteLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    const uint8_t flags = (uint8_t)(vm->allocFlags | (isAscii ? CH_FLAG_ASCII : 0u));
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, flags, 0u, byteLen }, 0u, isAscii ? 0u : cachedUtf16Len };
    memcpy(vm->cageBase + off, &hdr, sizeof(hdr));
    if (byteLen > 0u) memcpy(vm->cageBase + off + sizeof(ChStringInlineCell), bytes, byteLen);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

static inline uint32_t ch_str_resolve_rel(double d, uint32_t len) {
    if (d != d) return 0u;
    if (!isfinite(d)) return d < 0.0 ? 0u : len;
    const double t = trunc(d);
    if (t < 0.0) {
        const double r = (double)len + t;
        return r <= 0.0 ? 0u : (uint32_t)r;
    }
    return t >= (double)len ? len : (uint32_t)t;
}

/* ---- Core C WTF-8 API ---- */

int ch_str_is_well_formed(const uint8_t *wtf8, size_t byteLen) {
    if (wtf8 == NULL || byteLen == 0u) return 1;
    const uint8_t *cur = wtf8;
    const uint8_t *end = wtf8 + byteLen;
    while (cur < end) {
        const uint8_t *hit = (const uint8_t *)memchr(cur, 0xED, (size_t)(end - cur));
        if (hit == NULL) return 1;
        /* In canonical WTF-8, 0xED is always a 3-byte lead byte; 0xED 0xA0..0xBF is U+D800..U+DFFF. */
        if (hit + 1u < end && hit[1] >= 0xA0u) return 0;
        cur = hit + 1u;
    }
    return 1;
}

void ch_str_to_well_formed(const uint8_t *wtf8, size_t byteLen, uint8_t *dst) {
    if (byteLen == 0u || wtf8 == NULL || dst == NULL) return;
    memcpy(dst, wtf8, byteLen);
    uint8_t *cur = dst;
    uint8_t *end = dst + byteLen;
    while (cur < end) {
        uint8_t *hit = (uint8_t *)memchr(cur, 0xED, (size_t)(end - cur));
        if (hit == NULL) return;
        if (hit + 2u < end && hit[1] >= 0xA0u) {
            hit[0] = 0xEFu;
            hit[1] = 0xBFu;
            hit[2] = 0xBDu;
            cur = hit + 3u;
        } else {
            cur = hit + 1u;
        }
    }
}

int32_t ch_str_code_point_at_wtf8(const uint8_t *wtf8, size_t byteLen, uint32_t utf16Idx) {
    if (wtf8 == NULL) return -1;
    uint32_t u = 0u;
    size_t i = 0u;
    while (i < byteLen) {
        const uint8_t b0 = wtf8[i];
        if (b0 < 0x80u) {
            if (u == utf16Idx) return (int32_t)b0;
            u += 1u;
            i += 1u;
        } else if (b0 < 0xE0u) {
            if (u == utf16Idx) {
                if (i + 1u >= byteLen) return -1;
                return (int32_t)(((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(wtf8[i + 1u] & 0x3Fu));
            }
            u += 1u;
            i += 2u;
        } else if (b0 < 0xF0u) {
            if (u == utf16Idx) {
                if (i + 2u >= byteLen) return -1;
                return (int32_t)(((uint32_t)(b0 & 0x0Fu) << 12) |
                                 ((uint32_t)(wtf8[i + 1u] & 0x3Fu) << 6) |
                                 (uint32_t)(wtf8[i + 2u] & 0x3Fu));
            }
            u += 1u;
            i += 3u;
        } else {
            if (u == utf16Idx || u + 1u == utf16Idx) {
                if (i + 3u >= byteLen) return -1;
                const uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18) |
                                    ((uint32_t)(wtf8[i + 1u] & 0x3Fu) << 12) |
                                    ((uint32_t)(wtf8[i + 2u] & 0x3Fu) << 6) |
                                    (uint32_t)(wtf8[i + 3u] & 0x3Fu);
                if (u == utf16Idx) return (int32_t)cp;
                return (int32_t)(0xDC00u + ((cp - 0x10000u) & 0x3FFu));
            }
            u += 2u;
            i += 4u;
        }
    }
    return -1;
}

int ch_str_from_code_points_wtf8(
    const uint32_t *cps,
    size_t count,
    uint8_t *stackBuf,
    size_t stackCap,
    uint8_t **outHeapBuf,
    const uint8_t **outPtr,
    size_t *outLen,
    int *outIsAscii
) {
    *outHeapBuf = NULL;
    if (count == 0u) {
        *outPtr = stackBuf;
        *outLen = 0u;
        *outIsAscii = 1;
        return 1;
    }
    if (count > SIZE_MAX / 4u) return 0;
    uint8_t *dst = ch_str_alloc_tmp(count * 4u, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return 0;

    size_t pos = 0u;
    int ascii = 1;
    for (size_t i = 0u; i < count; i++) {
        uint32_t cp = cps[i];
        if (cp < 0x80u) {
            dst[pos++] = (uint8_t)cp;
            continue;
        }
        ascii = 0;
        if (cp >= 0xD800u && cp <= 0xDBFFu && i + 1u < count &&
            cps[i + 1u] >= 0xDC00u && cps[i + 1u] <= 0xDFFFu) {
            cp = 0x10000u + ((cp - 0xD800u) << 10) + (cps[i + 1u] - 0xDC00u);
            i++;
        }
        pos += ch_wtf8_encode_cp(cp, dst + pos);
    }
    *outPtr = dst;
    *outLen = pos;
    *outIsAscii = ascii;
    return 1;
}

int ch_str_slice_wtf8(
    const uint8_t *wtf8,
    size_t byteLen,
    uint32_t utf16Start,
    uint32_t utf16End,
    uint8_t *stackBuf,
    size_t stackCap,
    uint8_t **outHeapBuf,
    const uint8_t **outPtr,
    size_t *outLen,
    int *outIsAscii
) {
    *outHeapBuf = NULL;
    if (utf16Start >= utf16End || byteLen == 0u) {
        *outPtr = stackBuf;
        *outLen = 0u;
        *outIsAscii = 1;
        return 1;
    }

    /* Locate UTF-16 start and end byte offsets, detecting any split 4-byte astral sequences. */
    uint32_t u = 0u;
    size_t i = 0u;
    uint32_t leadLowSurr = 0u;
    uint32_t trailHighSurr = 0u;
    size_t midStart = byteLen;
    size_t midEnd = byteLen;

    while (i < byteLen && u < utf16Start) {
        const uint8_t b0 = wtf8[i];
        if (b0 < 0x80u) { u += 1u; i += 1u; }
        else if (b0 < 0xE0u) { u += 1u; i += 2u; }
        else if (b0 < 0xF0u) { u += 1u; i += 3u; }
        else {
            if (u + 1u == utf16Start) {
                /* Start splits this 4-byte char: emit its trailing low surrogate. */
                if (i + 3u < byteLen) {
                    const uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18) |
                                        ((uint32_t)(wtf8[i + 1u] & 0x3Fu) << 12) |
                                        ((uint32_t)(wtf8[i + 2u] & 0x3Fu) << 6) |
                                        (uint32_t)(wtf8[i + 3u] & 0x3Fu);
                    leadLowSurr = 0xDC00u + ((cp - 0x10000u) & 0x3FFu);
                }
                u += 2u;
                i += 4u;
                break;
            }
            u += 2u;
            i += 4u;
        }
    }
    midStart = i;

    while (i < byteLen && u < utf16End) {
        const uint8_t b0 = wtf8[i];
        if (b0 < 0x80u) { u += 1u; i += 1u; }
        else if (b0 < 0xE0u) { u += 1u; i += 2u; }
        else if (b0 < 0xF0u) { u += 1u; i += 3u; }
        else {
            if (u + 1u == utf16End) {
                /* End splits this 4-byte char: emit its leading high surrogate. */
                if (i + 3u < byteLen) {
                    const uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18) |
                                        ((uint32_t)(wtf8[i + 1u] & 0x3Fu) << 12) |
                                        ((uint32_t)(wtf8[i + 2u] & 0x3Fu) << 6) |
                                        (uint32_t)(wtf8[i + 3u] & 0x3Fu);
                    trailHighSurr = 0xD800u + ((cp - 0x10000u) >> 10);
                }
                break;
            }
            u += 2u;
            i += 4u;
        }
    }
    midEnd = i;
    const size_t midLen = (midEnd > midStart) ? (midEnd - midStart) : 0u;

    if (leadLowSurr == 0u && trailHighSurr == 0u) {
        *outPtr = wtf8 + midStart;
        *outLen = midLen;
        *outIsAscii = ch_str_bytes_are_ascii(wtf8 + midStart, midLen);
        return 1;
    }

    const size_t total = (leadLowSurr != 0u ? 3u : 0u) + midLen + (trailHighSurr != 0u ? 3u : 0u);
    uint8_t *dst = ch_str_alloc_tmp(total, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return 0;
    size_t pos = 0u;
    if (leadLowSurr != 0u) pos += ch_wtf8_encode_cp(leadLowSurr, dst + pos);
    if (midLen > 0u) {
        memcpy(dst + pos, wtf8 + midStart, midLen);
        pos += midLen;
    }
    if (trailHighSurr != 0u) pos += ch_wtf8_encode_cp(trailHighSurr, dst + pos);
    *outPtr = dst;
    *outLen = pos;
    *outIsAscii = 0;
    return 1;
}

static int64_t ch_str_match_utf16_fallback(
    const uint8_t *hay,
    size_t hayByteLen,
    uint32_t hayUtf16Len,
    const uint8_t *needle,
    size_t needleByteLen,
    uint32_t needleUtf16Len,
    uint32_t posUtf16,
    int mode
) {
    uint16_t hStack[256], nStack[128];
    uint16_t *hHeap = NULL, *nHeap = NULL;
    uint16_t *hu = (hayUtf16Len <= 256u) ? hStack : (uint16_t *)malloc((size_t)hayUtf16Len * 2u);
    uint16_t *nu = (needleUtf16Len <= 128u) ? nStack : (uint16_t *)malloc((size_t)needleUtf16Len * 2u);
    if (hu != hStack) hHeap = hu;
    if (nu != nStack) nHeap = nu;
    if ((hayUtf16Len > 0u && hu == NULL) || (needleUtf16Len > 0u && nu == NULL)) {
        free(hHeap);
        free(nHeap);
        return (mode == CH_STR_MATCH_INDEX_OF || mode == CH_STR_MATCH_LAST_INDEX_OF) ? -1 : 0;
    }
    if (hayUtf16Len > 0u) (void)ch_wtf8_to_utf16(hay, hayByteLen, hu);
    if (needleUtf16Len > 0u) (void)ch_wtf8_to_utf16(needle, needleByteLen, nu);

    int64_t res = 0;
    if (mode == CH_STR_MATCH_STARTS_WITH) {
        if (posUtf16 > hayUtf16Len || needleUtf16Len > hayUtf16Len - posUtf16) {
            res = 0;
        } else {
            res = (needleUtf16Len == 0u || memcmp(hu + posUtf16, nu, (size_t)needleUtf16Len * 2u) == 0) ? 1 : 0;
        }
    } else if (mode == CH_STR_MATCH_ENDS_WITH) {
        const uint32_t endPos = posUtf16 <= hayUtf16Len ? posUtf16 : hayUtf16Len;
        if (needleUtf16Len > endPos) {
            res = 0;
        } else {
            res = (needleUtf16Len == 0u || memcmp(hu + (endPos - needleUtf16Len), nu, (size_t)needleUtf16Len * 2u) == 0) ? 1 : 0;
        }
    } else if (mode == CH_STR_MATCH_LAST_INDEX_OF) {
        if (needleUtf16Len > hayUtf16Len) {
            res = -1;
        } else {
            const uint32_t maxStart = hayUtf16Len - needleUtf16Len;
            const uint32_t start = posUtf16 < maxStart ? posUtf16 : maxStart;
            if (needleUtf16Len == 0u) {
                res = (int64_t)start;
            } else {
                res = -1;
                const uint16_t first = nu[0];
                for (int64_t i = (int64_t)start; i >= 0; i--) {
                    if (hu[i] == first && (needleUtf16Len == 1u || memcmp(hu + i + 1, nu + 1, (size_t)(needleUtf16Len - 1u) * 2u) == 0)) {
                        res = i;
                        break;
                    }
                }
            }
        }
    } else {
        /* INDEX_OF / INCLUDES */
        const int isInc = (mode == CH_STR_MATCH_INCLUDES);
        const uint32_t start = posUtf16 <= hayUtf16Len ? posUtf16 : hayUtf16Len;
        if (needleUtf16Len == 0u) {
            res = isInc ? 1 : (int64_t)start;
        } else if (needleUtf16Len > hayUtf16Len || start > hayUtf16Len - needleUtf16Len) {
            res = isInc ? 0 : -1;
        } else {
            res = isInc ? 0 : -1;
            const uint16_t first = nu[0];
            const uint32_t limit = hayUtf16Len - needleUtf16Len;
            for (uint32_t i = start; i <= limit; i++) {
                if (hu[i] == first && (needleUtf16Len == 1u || memcmp(hu + i + 1u, nu + 1u, (size_t)(needleUtf16Len - 1u) * 2u) == 0)) {
                    res = isInc ? 1 : (int64_t)i;
                    break;
                }
            }
        }
    }
    free(hHeap);
    free(nHeap);
    return res;
}

int64_t ch_str_match_wtf8(
    const uint8_t *hay,
    size_t hayByteLen,
    uint32_t hayUtf16Len,
    const uint8_t *needle,
    size_t needleByteLen,
    uint32_t needleUtf16Len,
    uint32_t posUtf16,
    int mode
) {
    if (needleByteLen == 0u) {
        switch (mode) {
        case CH_STR_MATCH_INCLUDES:
            return 1;
        case CH_STR_MATCH_STARTS_WITH:
            return posUtf16 <= hayUtf16Len ? 1 : 0;
        case CH_STR_MATCH_ENDS_WITH:
            return 1;
        case CH_STR_MATCH_LAST_INDEX_OF:
            return (int64_t)(posUtf16 <= hayUtf16Len ? posUtf16 : hayUtf16Len);
        default:
            return (int64_t)(posUtf16 <= hayUtf16Len ? posUtf16 : hayUtf16Len);
        }
    }

    /* If needle contains a lone surrogate, fall back to exact UTF-16 match in C so partial
     * matches against 4-byte astral sequences match ECMA-262 code-unit semantics. */
    if (!ch_str_is_well_formed(needle, needleByteLen)) {
        return ch_str_match_utf16_fallback(hay, hayByteLen, hayUtf16Len, needle, needleByteLen, needleUtf16Len, posUtf16, mode);
    }

    if (mode == CH_STR_MATCH_STARTS_WITH) {
        if (posUtf16 > hayUtf16Len || needleUtf16Len > hayUtf16Len - posUtf16) return 0;
        size_t i = 0u;
        uint32_t u = 0u;
        while (i < hayByteLen && u < posUtf16) {
            const uint8_t b = hay[i];
            if (b < 0x80u) { u += 1u; i += 1u; }
            else if (b < 0xE0u) { u += 1u; i += 2u; }
            else if (b < 0xF0u) { u += 1u; i += 3u; }
            else {
                if (u + 1u == posUtf16) return 0; /* Splits 4-byte char; well-formed needle cannot start with low surrogate. */
                u += 2u;
                i += 4u;
            }
        }
        return (i + needleByteLen <= hayByteLen && memcmp(hay + i, needle, needleByteLen) == 0) ? 1 : 0;
    }

    if (mode == CH_STR_MATCH_ENDS_WITH) {
        const uint32_t endPos = posUtf16 <= hayUtf16Len ? posUtf16 : hayUtf16Len;
        if (needleUtf16Len > endPos) return 0;
        size_t i = hayByteLen;
        if (endPos < hayUtf16Len) {
            i = 0u;
            uint32_t u = 0u;
            while (i < hayByteLen && u < endPos) {
                const uint8_t b = hay[i];
                if (b < 0x80u) { u += 1u; i += 1u; }
                else if (b < 0xE0u) { u += 1u; i += 2u; }
                else if (b < 0xF0u) { u += 1u; i += 3u; }
                else {
                    if (u + 1u == endPos) return 0; /* Splits 4-byte char; well-formed needle cannot end with high surrogate. */
                    u += 2u;
                    i += 4u;
                }
            }
        }
        return (i >= needleByteLen && memcmp(hay + (i - needleByteLen), needle, needleByteLen) == 0) ? 1 : 0;
    }

    if (mode == CH_STR_MATCH_LAST_INDEX_OF) {
        if (needleUtf16Len > hayUtf16Len || needleByteLen > hayByteLen) return -1;
        const uint32_t maxStartUtf16 = (posUtf16 < hayUtf16Len - needleUtf16Len) ? posUtf16 : (hayUtf16Len - needleUtf16Len);
        /* Find largest byte index whose UTF-16 offset <= maxStartUtf16. */
        size_t maxStartByte = 0u;
        uint32_t u = 0u;
        size_t i = 0u;
        while (i < hayByteLen && u <= maxStartUtf16) {
            maxStartByte = i;
            if (u == maxStartUtf16) break;
            const uint8_t b = hay[i];
            if (b < 0x80u) { u += 1u; i += 1u; }
            else if (b < 0xE0u) { u += 1u; i += 2u; }
            else if (b < 0xF0u) { u += 1u; i += 3u; }
            else {
                if (u + 1u == maxStartUtf16) break;
                u += 2u;
                i += 4u;
            }
        }
        if (maxStartByte > hayByteLen - needleByteLen) maxStartByte = hayByteLen - needleByteLen;
        const uint8_t b0 = needle[0];
        for (size_t k = maxStartByte + 1u; k > 0u; k--) {
            const size_t pos = k - 1u;
            if (hay[pos] == b0 && (needleByteLen == 1u || memcmp(hay + pos + 1u, needle + 1u, needleByteLen - 1u) == 0)) {
                return (int64_t)ch_str_utf16_count_span(hay, pos);
            }
        }
        return -1;
    }

    /* INDEX_OF / INCLUDES */
    const int isInc = (mode == CH_STR_MATCH_INCLUDES);
    if (needleUtf16Len > hayUtf16Len || posUtf16 > hayUtf16Len - needleUtf16Len || needleByteLen > hayByteLen) {
        return isInc ? 0 : -1;
    }
    size_t startByte = 0u;
    uint32_t startUtf16 = 0u;
    while (startByte < hayByteLen && startUtf16 < posUtf16) {
        const uint8_t b = hay[startByte];
        if (b < 0x80u) { startUtf16 += 1u; startByte += 1u; }
        else if (b < 0xE0u) { startUtf16 += 1u; startByte += 2u; }
        else if (b < 0xF0u) { startUtf16 += 1u; startByte += 3u; }
        else { startUtf16 += 2u; startByte += 4u; }
    }
    if (startByte + needleByteLen > hayByteLen) return isInc ? 0 : -1;
    const uint8_t *hit = (const uint8_t *)ch_memmem(hay + startByte, hayByteLen - startByte, needle, needleByteLen);
    if (hit == NULL) return isInc ? 0 : -1;
    if (isInc) return 1;
    return (int64_t)(startUtf16 + ch_str_utf16_count_span(hay + startByte, (size_t)(hit - (hay + startByte))));
}

int ch_str_pad_wtf8(
    const uint8_t *src,
    size_t srcByteLen,
    uint32_t srcUtf16Len,
    const uint8_t *fill,
    size_t fillByteLen,
    uint32_t fillUtf16Len,
    uint32_t targetUtf16Len,
    int isStart,
    uint8_t *stackBuf,
    size_t stackCap,
    uint8_t **outHeapBuf,
    const uint8_t **outPtr,
    size_t *outLen,
    int *outIsAscii
) {
    *outHeapBuf = NULL;
    if (targetUtf16Len <= srcUtf16Len || fillUtf16Len == 0u) {
        *outPtr = src;
        *outLen = srcByteLen;
        *outIsAscii = ch_str_bytes_are_ascii(src, srcByteLen);
        return 1;
    }
    const uint32_t padUnits = targetUtf16Len - srcUtf16Len;
    const uint32_t fullRepeats = padUnits / fillUtf16Len;
    const uint32_t remUnits = padUnits % fillUtf16Len;

    /* Slice the remainder prefix of `fill` if needed. */
    uint8_t remStack[256];
    uint8_t *remHeap = NULL;
    const uint8_t *remPtr = NULL;
    size_t remByteLen = 0u;
    int remAscii = 1;
    if (remUnits > 0u) {
        if (!ch_str_slice_wtf8(fill, fillByteLen, 0u, remUnits, remStack, sizeof(remStack), &remHeap, &remPtr, &remByteLen, &remAscii)) {
            return 0;
        }
    }

    const size_t maxPadBytes = (size_t)fullRepeats * fillByteLen + remByteLen;
    const size_t maxTotal = srcByteLen + maxPadBytes;
    uint8_t *dst = ch_str_alloc_tmp(maxTotal, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) {
        free(remHeap);
        return 0;
    }

    size_t pos = 0u;
    if (!isStart && srcByteLen > 0u) {
        memcpy(dst, src, srcByteLen);
        pos = srcByteLen;
    }
    for (uint32_t r = 0u; r < fullRepeats; r++) {
        ch_wtf8_append_canonical(dst, &pos, fill, fillByteLen);
    }
    if (remByteLen > 0u) {
        ch_wtf8_append_canonical(dst, &pos, remPtr, remByteLen);
    }
    if (isStart && srcByteLen > 0u) {
        ch_wtf8_append_canonical(dst, &pos, src, srcByteLen);
    }
    free(remHeap);
    *outPtr = dst;
    *outLen = pos;
    *outIsAscii = ch_str_bytes_are_ascii(dst, pos);
    return 1;
}

/* ---- Interpreter / AOT Fast Paths ---- */

int ch_str_call_is_well_formed_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &bytes, &byteLen, &flags)) return 0;
    if ((flags & CH_FLAG_ASCII) != 0u) {
        *out = CH_ETAG_TRUE;
        return 1;
    }
    *out = ch_str_is_well_formed(bytes, byteLen) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

int ch_str_call_to_well_formed_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &bytes, &byteLen, &flags)) return 0;
    if ((flags & CH_FLAG_ASCII) != 0u || ch_str_is_well_formed(bytes, byteLen)) {
        *out = thisVal;
        return 1;
    }
    if (vm->gcStress != 0 || byteLen > 16384u) return 0;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)byteLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, vm->allocFlags, 0u, byteLen }, 0u, 0u };
    memcpy(vm->cageBase + off, &hdr, sizeof(hdr));
    ch_str_to_well_formed(bytes, byteLen, vm->cageBase + off + sizeof(ChStringInlineCell));
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

int ch_str_call_code_point_at_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &bytes, &byteLen, &flags)) return 0;
    int64_t idx = 0;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d == d) {
            const double t = trunc(d);
            if (!isfinite(t) || t < 0.0 || t >= (double)byteLen) {
                /* For non-ASCII, utf16Len <= byteLen, so t >= byteLen is always OOB too. */
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            idx = (int64_t)t;
        }
    }
    if ((flags & CH_FLAG_ASCII) != 0u) {
        if (idx < 0 || (uint64_t)idx >= (uint64_t)byteLen) {
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        *out = ch_f64_to_u64_nonan((double)bytes[idx]);
        return 1;
    }
    const int32_t cp = ch_str_code_point_at_wtf8(bytes, byteLen, (uint32_t)idx);
    *out = cp < 0 ? CH_ETAG_UNDEFINED : ch_f64_to_u64_nonan((double)cp);
    return 1;
}

int ch_str_call_from_code_point_fast(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || argc > 128u) return 0;
    uint32_t cps[128];
    for (uint32_t i = 0u; i < argc; i++) {
        if (!ch_is_number(args[i])) return 0;
        const double d = ch_u64_to_f64(args[i]);
        if (!isfinite(d) || trunc(d) != d || d < 0.0 || d > 1114111.0) return 0;
        cps[i] = (uint32_t)d;
    }
    uint8_t stackBuf[512];
    uint8_t *heapBuf = NULL;
    const uint8_t *outPtr = NULL;
    size_t outLen = 0u;
    int isAscii = 1;
    if (!ch_str_from_code_points_wtf8(cps, argc, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen, &isAscii)) {
        return 0;
    }
    const int ok = ch_str_alloc_nursery_inline(vm, outPtr, (uint32_t)outLen, isAscii, 0u, out);
    free(heapBuf);
    return ok;
}

int ch_str_call_slice_non_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED && !ch_is_number(args[0])) return 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &bytes, &byteLen, &flags)) return 0;
    const uint32_t uLen = ch_string_utf16_len(vm->cageBase, ch_as_ptr(thisVal));
    uint32_t s, e;
    if (kind == CH_NATIVE_FAST_STR_SUBSTR) {
        s = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) ? ch_str_resolve_rel(ch_u64_to_f64(args[0]), uLen) : 0u;
        e = uLen;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (d != d || d <= 0.0) e = s;
            else if (d < (double)(uLen - s)) e = s + (uint32_t)trunc(d);
        }
    } else if (kind == CH_NATIVE_FAST_STR_SUBSTRING) {
        s = 0u;
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[0]);
            if (d == d && d > 0.0) s = (d >= (double)uLen) ? uLen : (uint32_t)trunc(d);
        }
        e = uLen;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (d != d || d <= 0.0) e = 0u;
            else if (d < (double)uLen) e = (uint32_t)trunc(d);
        }
        if (s > e) { uint32_t tmp = s; s = e; e = tmp; }
    } else {
        s = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) ? ch_str_resolve_rel(ch_u64_to_f64(args[0]), uLen) : 0u;
        e = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) ? ch_str_resolve_rel(ch_u64_to_f64(args[1]), uLen) : uLen;
        if (s >= e) e = s;
    }
    if (s == 0u && e == uLen) {
        *out = thisVal;
        return 1;
    }
    if (s >= e) {
        return ch_str_alloc_nursery_inline(vm, NULL, 0u, 1, 0u, out);
    }
    uint8_t stackBuf[512];
    uint8_t *heapBuf = NULL;
    const uint8_t *outPtr = NULL;
    size_t outLen = 0u;
    int isAscii = 0;
    if (!ch_str_slice_wtf8(bytes, byteLen, s, e, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen, &isAscii)) {
        return 0;
    }
    if (outLen > 8192u) {
        free(heapBuf);
        return 0;
    }
    const int ok = ch_str_alloc_nursery_inline(vm, outPtr, (uint32_t)outLen, isAscii, e - s, out);
    free(heapBuf);
    return ok;
}

int ch_str_call_match_non_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc < 1u || !ch_is_string(thisVal) || !ch_is_string(args[0])) return 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
    const uint8_t *hay = NULL, *needle = NULL;
    uint32_t hayBLen = 0u, needleBLen = 0u;
    uint8_t hFlags = 0u, nFlags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &hay, &hayBLen, &hFlags) ||
        !ch_str_get_span(vm->cageBase, args[0], &needle, &needleBLen, &nFlags)) {
        return 0;
    }
    const uint32_t hayULen = ((hFlags & CH_FLAG_ASCII) != 0u) ? hayBLen : ch_string_utf16_len(vm->cageBase, ch_as_ptr(thisVal));
    const uint32_t needleULen = ((nFlags & CH_FLAG_ASCII) != 0u) ? needleBLen : ch_string_utf16_len(vm->cageBase, ch_as_ptr(args[0]));

    uint32_t pos = 0u;
    int mode;
    if (kind == CH_NATIVE_FAST_STR_ENDS_WITH) {
        mode = CH_STR_MATCH_ENDS_WITH;
        pos = hayULen;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (d != d || d <= 0.0) pos = 0u;
            else if (d < (double)hayULen) pos = (uint32_t)trunc(d);
        }
    } else if (kind == CH_NATIVE_FAST_STR_LAST_INDEX_OF) {
        mode = CH_STR_MATCH_LAST_INDEX_OF;
        pos = hayULen;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (d == d) {
                if (d < 0.0) pos = 0u;
                else if (d < (double)hayULen) pos = (uint32_t)trunc(d);
            }
        }
    } else {
        if (kind == CH_NATIVE_FAST_STR_STARTS_WITH) mode = CH_STR_MATCH_STARTS_WITH;
        else if (kind == CH_NATIVE_FAST_STR_INCLUDES) mode = CH_STR_MATCH_INCLUDES;
        else mode = CH_STR_MATCH_INDEX_OF;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (d == d && d > 0.0) pos = (d >= (double)hayULen) ? hayULen : (uint32_t)trunc(d);
        }
    }

    const int64_t r = ch_str_match_wtf8(hay, hayBLen, hayULen, needle, needleBLen, needleULen, pos, mode);
    if (mode == CH_STR_MATCH_INDEX_OF || mode == CH_STR_MATCH_LAST_INDEX_OF) {
        *out = ch_f64_to_u64_nonan((double)r);
    } else {
        *out = r != 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    }
    return 1;
}

int ch_str_call_repeat_non_ascii(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    const uint8_t *src = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &src, &byteLen, &flags)) return 0;
    uint32_t count = 0u;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d == d) {
            if (d < 0.0 || !isfinite(d) || d > 4096.0) return 0;
            count = (uint32_t)trunc(d);
        }
    }
    if (count == 0u || byteLen == 0u) {
        return ch_str_alloc_nursery_inline(vm, NULL, 0u, 1, 0u, out);
    }
    if (count == 1u) {
        *out = thisVal;
        return 1;
    }
    /* Surrogate merge across repeat boundary falls back to Swift. */
    if (ch_wtf8_ends_high_surr(src, byteLen) && ch_wtf8_starts_low_surr(src, byteLen)) return 0;
    const uint64_t total64 = (uint64_t)byteLen * (uint64_t)count;
    if (total64 > 4096u) return 0;
    const uint32_t totalLen = (uint32_t)total64;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    const uint8_t isAscii = (flags & CH_FLAG_ASCII);
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | isAscii), 0u, totalLen }, 0u, 0u };
    memcpy(vm->cageBase + off, &hdr, sizeof(hdr));
    uint8_t *dst = vm->cageBase + off + sizeof(ChStringInlineCell);
    memcpy(dst, src, byteLen);
    uint32_t filled = byteLen;
    while (filled < totalLen) {
        const uint32_t chunk = (totalLen - filled < filled) ? (totalLen - filled) : filled;
        memcpy(dst + filled, dst, chunk);
        filled += chunk;
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

int ch_str_call_pad_non_ascii(ChVmState *vm, int isStart, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    const uint8_t *src = NULL;
    uint32_t srcBLen = 0u;
    uint8_t sFlags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &src, &srcBLen, &sFlags)) return 0;
    if (argc == 0u || args[0] == CH_ETAG_UNDEFINED) {
        *out = thisVal;
        return 1;
    }
    if (!ch_is_number(args[0])) return 0;
    const uint32_t srcULen = ((sFlags & CH_FLAG_ASCII) != 0u) ? srcBLen : ch_string_utf16_len(vm->cageBase, ch_as_ptr(thisVal));
    const double td = ch_u64_to_f64(args[0]);
    if (td != td || trunc(td) <= (double)srcULen) {
        *out = thisVal;
        return 1;
    }
    if (td > 16384.0) return 0;
    const uint32_t targetULen = (uint32_t)td;

    const uint8_t space = (uint8_t)' ';
    const uint8_t *fill = &space;
    uint32_t fillBLen = 1u;
    uint32_t fillULen = 1u;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        uint8_t fFlags = 0u;
        if (!ch_str_get_span(vm->cageBase, args[1], &fill, &fillBLen, &fFlags)) return 0;
        if (fillBLen == 0u) {
            *out = thisVal;
            return 1;
        }
        fillULen = ((fFlags & CH_FLAG_ASCII) != 0u) ? fillBLen : ch_string_utf16_len(vm->cageBase, ch_as_ptr(args[1]));
    }

    uint8_t stackBuf[512];
    uint8_t *heapBuf = NULL;
    const uint8_t *outPtr = NULL;
    size_t outLen = 0u;
    int isAscii = 0;
    if (!ch_str_pad_wtf8(src, srcBLen, srcULen, fill, fillBLen, fillULen, targetULen, isStart, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen, &isAscii)) {
        return 0;
    }
    if (outLen > 16384u) {
        free(heapBuf);
        return 0;
    }
    const int ok = ch_str_alloc_nursery_inline(vm, outPtr, (uint32_t)outLen, isAscii, targetULen, out);
    free(heapBuf);
    return ok;
}

int ch_str_call_replace_all_non_ascii(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || argc < 2u) return 0;
    const uint8_t *s = NULL, *pat = NULL, *rep = NULL;
    uint32_t sLen = 0u, patLen = 0u, repLen = 0u;
    uint8_t sFlags = 0u, pFlags = 0u, rFlags = 0u;
    if (!ch_str_get_span(vm->cageBase, thisVal, &s, &sLen, &sFlags) ||
        !ch_str_get_span(vm->cageBase, args[0], &pat, &patLen, &pFlags) ||
        !ch_str_get_span(vm->cageBase, args[1], &rep, &repLen, &rFlags)) {
        return 0;
    }
    if (patLen == 0u) return 0;
    if (repLen > 0u && memchr(rep, '$', repLen) != NULL) return 0;
    /* Only direct byte replace when pattern is well-formed (so byte matches == UTF-16 matches)
     * and replacement cannot merge surrogates with adjacent bytes. */
    if ((pFlags & CH_FLAG_ASCII) == 0u && !ch_str_is_well_formed(pat, patLen)) return 0;
    if ((rFlags & CH_FLAG_ASCII) == 0u &&
        (ch_wtf8_starts_low_surr(rep, repLen) || ch_wtf8_ends_high_surr(rep, repLen))) {
        return 0;
    }
    if ((sFlags & CH_FLAG_ASCII) == 0u && !ch_str_is_well_formed(s, sLen)) return 0;

    uint32_t count = 0u;
    uint32_t pos = 0u;
    while (pos + patLen <= sLen) {
        const uint8_t *hit = (const uint8_t *)ch_memmem(s + pos, sLen - pos, pat, patLen);
        if (hit == NULL) break;
        count++;
        pos = (uint32_t)(hit - s) + patLen;
    }
    if (count == 0u) {
        *out = thisVal;
        return 1;
    }
    const uint64_t outLen64 = (uint64_t)sLen - (uint64_t)count * (uint64_t)patLen + (uint64_t)count * (uint64_t)repLen;
    if (outLen64 > 262144u) return 0;
    const uint32_t outLen = (uint32_t)outLen64;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)outLen) + 7u) & ~(size_t)7u);
    const uint32_t dstOff = vm->nurseryPtr;
    if (dstOff + sz > vm->nurseryEnd || dstOff + sz < dstOff) return 0;
    vm->nurseryPtr = dstOff + sz;

    const int allAscii = ((sFlags & rFlags & CH_FLAG_ASCII) != 0u);
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | (allAscii ? CH_FLAG_ASCII : 0u)), 0u, outLen }, 0u, 0u };
    memcpy(vm->cageBase + dstOff, &hdr, sizeof(hdr));
    uint8_t *dst = vm->cageBase + dstOff + sizeof(ChStringInlineCell);
    uint32_t w = 0u;
    pos = 0u;
    while (pos + patLen <= sLen) {
        const uint8_t *hit = (const uint8_t *)ch_memmem(s + pos, sLen - pos, pat, patLen);
        if (hit == NULL) break;
        const uint32_t seg = (uint32_t)(hit - (s + pos));
        if (seg > 0u) { memcpy(dst + w, s + pos, seg); w += seg; }
        if (repLen > 0u) { memcpy(dst + w, rep, repLen); w += repLen; }
        pos += seg + patLen;
    }
    if (pos < sLen) memcpy(dst + w, s + pos, sLen - pos);
    *out = CH_PTAG_STRING | (uint64_t)dstOff;
    return 1;
}
