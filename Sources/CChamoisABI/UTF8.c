// Checks and copies of UTF-8 for TextEncoder and TextDecoder. A JavaScript string is WTF-8 in the
// heap: UTF-8 that can also have lone surrogates as sequences of three bytes (ED A0..BF xx).

#include "ChamoisPlatform.h"

#include <string.h>

static inline size_t ch_ascii_run(const uint8_t *p, size_t i, size_t n) {
    while (i + 32u <= n) {
        uint64_t w[4];
        memcpy(w, p + i, sizeof(w));
        if (((w[0] | w[1] | w[2] | w[3]) & 0x8080808080808080ull) != 0) break;
        i += 32u;
    }
    while (i < n && p[i] < 0x80u) i++;
    return i;
}

/* The length of the sequence that starts with the byte b: 2 to 4, or 0 for a byte that cannot start one. */
static inline size_t ch_utf8_sequence_length(uint8_t b) {
    if (b < 0xC2u) return 0;
    if (b < 0xE0u) return 2;
    if (b < 0xF0u) return 3;
    return b < 0xF5u ? 4 : 0;
}

/* Is c correct as the second byte after b? This excludes overlong forms, surrogates, and code points
 * above U+10FFFF. */
static inline int ch_utf8_second_byte_ok(uint8_t b, uint8_t c) {
    switch (b) {
        case 0xE0u: return c >= 0xA0u && c <= 0xBFu;
        case 0xEDu: return c >= 0x80u && c <= 0x9Fu;
        case 0xF0u: return c >= 0x90u && c <= 0xBFu;
        case 0xF4u: return c >= 0x80u && c <= 0x8Fu;
        default: return (c & 0xC0u) == 0x80u;
    }
}

int32_t ch_utf8_is_valid(const uint8_t *p, size_t n) {
    size_t i = 0;
    for (;;) {
        i = ch_ascii_run(p, i, n);
        if (i >= n) return 1;
        const size_t len = ch_utf8_sequence_length(p[i]);
        if (len == 0 || len > n - i || !ch_utf8_second_byte_ok(p[i], p[i + 1u])) return 0;
        for (size_t k = 2; k < len; k++) {
            if ((p[i + k] & 0xC0u) != 0x80u) return 0;
        }
        i += len;
    }
}

size_t ch_utf8_complete_length(const uint8_t *p, size_t n) {
    for (size_t back = 1; back <= 3u && back <= n; back++) {
        const uint8_t b = p[n - back];
        if ((b & 0xC0u) == 0x80u) continue;
        const size_t len = ch_utf8_sequence_length(b);
        const int incomplete = len > back && (back < 2u || ch_utf8_second_byte_ok(b, p[n - back + 1u]));
        return incomplete ? n - back : n;
    }
    return n;
}

size_t ch_wtf8_encode_into(
    const uint8_t *src, size_t srcLen, uint8_t *dst, size_t dstCap, size_t *unitsRead
) {
    size_t i = 0;
    size_t units = 0;
    const size_t limit = srcLen < dstCap ? srcLen : dstCap; /* Each sequence keeps its length. */
    while (i < limit) {
        const size_t ascii = ch_ascii_run(src, i, limit);
        units += ascii - i;
        i = ascii;
        if (i >= limit) break;
        const uint8_t b = src[i];
        const size_t len = b < 0xE0u ? 2u : (b < 0xF0u ? 3u : 4u);
        if (len > limit - i) break;
        units += len == 4u ? 2u : 1u;
        i += len;
    }
    if (i != 0) memcpy(dst, src, i);
    for (size_t k = 0; k + 2u < i;) {
        const uint8_t *found = memchr(dst + k, 0xED, i - k - 2u);
        if (!found) break;
        k = (size_t)(found - dst);
        if (dst[k + 1u] >= 0xA0u) { /* A lone surrogate: U+FFFD */
            dst[k] = 0xEFu;
            dst[k + 1u] = 0xBFu;
            dst[k + 2u] = 0xBDu;
        }
        k += 3u;
    }
    *unitsRead = units;
    return i;
}
