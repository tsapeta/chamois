// Checks and copies of UTF-8 for TextEncoder and TextDecoder. A JavaScript string is WTF-8 in the
// heap: UTF-8 that can also have lone surrogates as sequences of three bytes (ED A0..BF xx).

#include "ChamoisPlatform.h"

#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

/* 128-entry byte-shuffle table for compacting 8 UTF-16 lanes after decoding an 8-byte
 * mixed ASCII + 2-byte UTF-8 chunk. Indexed by (contMask >> 1); lane 0 is never a continuation. */
static const uint8_t ch_utf8_mix_compact[128][16] = {
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15}, {0,1,4,5,6,7,8,9,10,11,12,13,14,15,255,255},
    {0,1,2,3,6,7,8,9,10,11,12,13,14,15,255,255}, {0,1,6,7,8,9,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,12,13,14,15,255,255}, {0,1,4,5,8,9,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,8,9,10,11,12,13,14,15,255,255,255,255}, {0,1,8,9,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,12,13,14,15,255,255}, {0,1,4,5,6,7,10,11,12,13,14,15,255,255,255,255},
    {0,1,2,3,6,7,10,11,12,13,14,15,255,255,255,255}, {0,1,6,7,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,12,13,14,15,255,255,255,255}, {0,1,4,5,10,11,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,10,11,12,13,14,15,255,255,255,255,255,255}, {0,1,10,11,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,12,13,14,15,255,255}, {0,1,4,5,6,7,8,9,12,13,14,15,255,255,255,255},
    {0,1,2,3,6,7,8,9,12,13,14,15,255,255,255,255}, {0,1,6,7,8,9,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,12,13,14,15,255,255,255,255}, {0,1,4,5,8,9,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,8,9,12,13,14,15,255,255,255,255,255,255}, {0,1,8,9,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,12,13,14,15,255,255,255,255}, {0,1,4,5,6,7,12,13,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,12,13,14,15,255,255,255,255,255,255}, {0,1,6,7,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,12,13,14,15,255,255,255,255,255,255}, {0,1,4,5,12,13,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,12,13,14,15,255,255,255,255,255,255,255,255}, {0,1,12,13,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,14,15,255,255}, {0,1,4,5,6,7,8,9,10,11,14,15,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,14,15,255,255,255,255}, {0,1,6,7,8,9,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,14,15,255,255,255,255}, {0,1,4,5,8,9,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,14,15,255,255,255,255,255,255}, {0,1,8,9,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,14,15,255,255,255,255}, {0,1,4,5,6,7,10,11,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,14,15,255,255,255,255,255,255}, {0,1,6,7,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,14,15,255,255,255,255,255,255}, {0,1,4,5,10,11,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,14,15,255,255,255,255,255,255,255,255}, {0,1,10,11,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,14,15,255,255,255,255}, {0,1,4,5,6,7,8,9,14,15,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,14,15,255,255,255,255,255,255}, {0,1,6,7,8,9,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,14,15,255,255,255,255,255,255}, {0,1,4,5,8,9,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,14,15,255,255,255,255,255,255,255,255}, {0,1,8,9,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,14,15,255,255,255,255,255,255}, {0,1,4,5,6,7,14,15,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,14,15,255,255,255,255,255,255,255,255}, {0,1,6,7,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,14,15,255,255,255,255,255,255,255,255}, {0,1,4,5,14,15,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,14,15,255,255,255,255,255,255,255,255,255,255}, {0,1,14,15,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,12,13,255,255}, {0,1,4,5,6,7,8,9,10,11,12,13,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,12,13,255,255,255,255}, {0,1,6,7,8,9,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,12,13,255,255,255,255}, {0,1,4,5,8,9,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,12,13,255,255,255,255,255,255}, {0,1,8,9,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,12,13,255,255,255,255}, {0,1,4,5,6,7,10,11,12,13,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,12,13,255,255,255,255,255,255}, {0,1,6,7,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,12,13,255,255,255,255,255,255}, {0,1,4,5,10,11,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,12,13,255,255,255,255,255,255,255,255}, {0,1,10,11,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,12,13,255,255,255,255}, {0,1,4,5,6,7,8,9,12,13,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,12,13,255,255,255,255,255,255}, {0,1,6,7,8,9,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,12,13,255,255,255,255,255,255}, {0,1,4,5,8,9,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,12,13,255,255,255,255,255,255,255,255}, {0,1,8,9,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,12,13,255,255,255,255,255,255}, {0,1,4,5,6,7,12,13,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,12,13,255,255,255,255,255,255,255,255}, {0,1,6,7,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,12,13,255,255,255,255,255,255,255,255}, {0,1,4,5,12,13,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,12,13,255,255,255,255,255,255,255,255,255,255}, {0,1,12,13,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,10,11,255,255,255,255}, {0,1,4,5,6,7,8,9,10,11,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,10,11,255,255,255,255,255,255}, {0,1,6,7,8,9,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,10,11,255,255,255,255,255,255}, {0,1,4,5,8,9,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,10,11,255,255,255,255,255,255,255,255}, {0,1,8,9,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,10,11,255,255,255,255,255,255}, {0,1,4,5,6,7,10,11,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,10,11,255,255,255,255,255,255,255,255}, {0,1,6,7,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,10,11,255,255,255,255,255,255,255,255}, {0,1,4,5,10,11,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,10,11,255,255,255,255,255,255,255,255,255,255}, {0,1,10,11,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,8,9,255,255,255,255,255,255}, {0,1,4,5,6,7,8,9,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,8,9,255,255,255,255,255,255,255,255}, {0,1,6,7,8,9,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,8,9,255,255,255,255,255,255,255,255}, {0,1,4,5,8,9,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,8,9,255,255,255,255,255,255,255,255,255,255}, {0,1,8,9,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,6,7,255,255,255,255,255,255,255,255}, {0,1,4,5,6,7,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,6,7,255,255,255,255,255,255,255,255,255,255}, {0,1,6,7,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,4,5,255,255,255,255,255,255,255,255,255,255}, {0,1,4,5,255,255,255,255,255,255,255,255,255,255,255,255},
    {0,1,2,3,255,255,255,255,255,255,255,255,255,255,255,255}, {0,1,255,255,255,255,255,255,255,255,255,255,255,255,255,255},
};

static const uint8_t ch_utf16_mix_pack[16][8] = {
    {0,2,4,6,255,255,255,255}, {0,1,2,4,6,255,255,255},
    {0,2,3,4,6,255,255,255},   {0,1,2,3,4,6,255,255},
    {0,2,4,5,6,255,255,255},   {0,1,2,4,5,6,255,255},
    {0,2,3,4,5,6,255,255},     {0,1,2,3,4,5,6,255},
    {0,2,4,6,7,255,255,255},   {0,1,2,4,6,7,255,255},
    {0,2,3,4,6,7,255,255},     {0,1,2,3,4,6,7,255},
    {0,2,4,5,6,7,255,255},     {0,1,2,4,5,6,7,255},
    {0,2,3,4,5,6,7,255},       {0,1,2,3,4,5,6,7},
};

static inline void ch_neon_decode_mix_ascii_2byte(
    const uint8_t *src, size_t len, uint16_t *dst, size_t *ioI, size_t *ioOut
) {
    size_t i = *ioI;
    size_t out = *ioOut;
    static const uint8_t kBits[16] = { 1u, 2u, 4u, 8u, 16u, 32u, 64u, 128u, 1u, 2u, 4u, 8u, 16u, 32u, 64u, 128u };
    const uint8x16_t vC0 = vdupq_n_u8(0xC0u);
    const uint8x16_t v1F = vdupq_n_u8(0x1Fu);
    const uint8x16_t v3F = vdupq_n_u8(0x3Fu);
    const int8x16_t vNeg64 = vdupq_n_s8(-64);
    const uint8x16_t vBits = vld1q_u8(kBits);
    const uint8x16_t vZero = vdupq_n_u8(0u);
    while (i + 17u <= len) {
        const uint32_t extra = src[i + 15u] >= 0xC0u ? 1u : 0u;
        const size_t nextI = i + 16u + extra;
        uint8x16_t v = vld1q_u8(src + i);
        if (vmaxvq_u8(v) >= 0xE0u) break;
        if (extra != 0u && (src[i + 16u] & 0xC0u) != 0x80u) break;
        uint8x16_t isLead = vcgeq_u8(v, vC0);
        uint8x16_t isCont = vcltq_s8(vreinterpretq_s8_u8(v), vNeg64);
        uint8x16_t leadBits = vandq_u8(isLead, vBits);
        uint8x16_t contBits = vandq_u8(isCont, vBits);
        uint32_t leadLo = vaddv_u8(vget_low_u8(leadBits));
        uint32_t leadHi = vaddv_u8(vget_high_u8(leadBits));
        uint32_t contLo = vaddv_u8(vget_low_u8(contBits));
        uint32_t contHi = vaddv_u8(vget_high_u8(contBits));
        uint32_t leadMask = leadLo | (leadHi << 8);
        uint32_t contMask = contLo | (contHi << 8);
        if (((leadMask << 1) & 0xFFFFu) != contMask) break;
        uint8x16_t vNext = vld1q_u8(src + i + 1u);
        uint8x16_t vMasked = vandq_u8(v, v1F);
        uint8x16_t vNextMasked = vandq_u8(vNext, v3F);
        uint16x8_t loAscii = vmovl_u8(vget_low_u8(v));
        uint16x8_t loTwoB = vorrq_u16(
            vshlq_n_u16(vmovl_u8(vget_low_u8(vMasked)), 6),
            vmovl_u8(vget_low_u8(vNextMasked)));
        uint16x8_t loLead16 = vreinterpretq_u16_s16(vmovl_s8(vreinterpret_s8_u8(vget_low_u8(isLead))));
        uint16x8_t loUnits = vbslq_u16(loLead16, loTwoB, loAscii);
        uint16x8_t hiAscii = vmovl_high_u8(v);
        uint16x8_t hiTwoB = vorrq_u16(
            vshlq_n_u16(vmovl_high_u8(vMasked), 6),
            vmovl_high_u8(vNextMasked));
        uint16x8_t hiLead16 = vreinterpretq_u16_s16(vmovl_high_s8(vreinterpretq_s8_u8(isLead)));
        uint16x8_t hiUnits = vbslq_u16(hiLead16, hiTwoB, hiAscii);
        uint8x16_t loPacked = vqtbl1q_u8(vreinterpretq_u8_u16(loUnits), vld1q_u8(ch_utf8_mix_compact[contLo >> 1]));
        uint8x16_t hiPacked = vqtbl1q_u8(vreinterpretq_u8_u16(hiUnits), vld1q_u8(ch_utf8_mix_compact[contHi >> 1]));
        if ((contHi & 1u) != 0u) hiPacked = vextq_u8(hiPacked, vZero, 2);
        const size_t loCount = 8u - (size_t)__builtin_popcount(contLo);
        const size_t hiCount = 8u - (size_t)__builtin_popcount(contHi);
        vst1q_u16(dst + out, vreinterpretq_u16_u8(loPacked));
        vst1q_u16(dst + out + loCount, vreinterpretq_u16_u8(hiPacked));
        out += loCount + hiCount;
        i = nextI;
    }
    *ioI = i;
    *ioOut = out;
}
#endif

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

size_t ch_utf16_to_wtf8_len(const uint16_t *src, size_t len, int32_t *outIsAscii) {
    size_t i = 0;
    size_t out = 0;
    int32_t isAscii = 1;
    while (i < len) {
#if defined(__aarch64__)
        if (i + 8u <= len) {
            uint16x8_t v = vld1q_u16(src + i);
            if (vmaxvq_u16(v) < 0x80u) {
                do {
                    i += 8u;
                    out += 8u;
                    if (i + 8u > len) break;
                    v = vld1q_u16(src + i);
                } while (vmaxvq_u16(v) < 0x80u);
                continue;
            }
        }
#else
        while (i + 4u <= len) {
            uint64_t w;
            memcpy(&w, src + i, sizeof(w));
            if ((w & 0xFF80FF80FF80FF80ull) != 0u) break;
            i += 4u;
            out += 4u;
        }
        if (i >= len) break;
#endif
        const uint32_t u = src[i];
        if (u < 0x80u) {
            out += 1u;
            i += 1u;
        } else if (u < 0x800u) {
            isAscii = 0;
            out += 2u;
            i += 1u;
        } else if (u >= 0xD800u && u <= 0xDBFFu && i + 1u < len &&
                   src[i + 1u] >= 0xDC00u && src[i + 1u] <= 0xDFFFu) {
            isAscii = 0;
            out += 4u;
            i += 2u;
        } else {
            isAscii = 0;
            out += 3u;
            i += 1u;
        }
    }
    if (outIsAscii != NULL) *outIsAscii = isAscii;
    return out;
}

size_t ch_utf16_to_wtf8(const uint16_t *src, size_t len, uint8_t *dst) {
    size_t i = 0;
    size_t out = 0;
    while (i < len) {
#if defined(__aarch64__)
        if (i + 8u <= len) {
            uint16x8_t v = vld1q_u16(src + i);
            uint16_t vmax = vmaxvq_u16(v);
            if (vmax < 0x80u) {
                do {
                    vst1_u8(dst + out, vmovn_u16(v));
                    i += 8u;
                    out += 8u;
                    if (i + 8u > len) break;
                    v = vld1q_u16(src + i);
                } while (vmaxvq_u16(v) < 0x80u);
                continue;
            }
            if (vmax < 0x800u) {
                if (vminvq_u16(v) >= 0x80u) {
                    do {
                        uint8x8_t b0 = vorr_u8(vdup_n_u8(0xC0u), vmovn_u16(vshrq_n_u16(v, 6)));
                        uint8x8_t b1 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(v), vdup_n_u8(0x3Fu)));
                        uint8x8x2_t pair = { { b0, b1 } };
                        vst2_u8(dst + out, pair);
                        i += 8u;
                        out += 16u;
                        if (i + 8u > len) break;
                        v = vld1q_u16(src + i);
                    } while (vmaxvq_u16(v) < 0x800u && vminvq_u16(v) >= 0x80u);
                    continue;
                }
                if (i + 12u <= len) {
                    static const uint8_t kBits[8] = { 1u, 2u, 4u, 8u, 16u, 32u, 64u, 128u };
                    const uint8x8_t vBits = vld1_u8(kBits);
                    const uint16x8_t v80 = vdupq_n_u16(0x80u);
                    const uint8x8_t vC0 = vdup_n_u8(0xC0u);
                    const uint8x8_t v80b = vdup_n_u8(0x80u);
                    const uint8x8_t v3F = vdup_n_u8(0x3Fu);
                    do {
                        uint8x8_t asc = vmovn_u16(v);
                        uint8x8_t b0 = vorr_u8(vC0, vmovn_u16(vshrq_n_u16(v, 6)));
                        uint8x8_t b1 = vorr_u8(v80b, vand_u8(asc, v3F));
                        uint8x8_t is2 = vmovn_u16(vcgeq_u16(v, v80));
                        uint8x8_t first = vbsl_u8(is2, b0, asc);
                        uint32_t m = vaddv_u8(vand_u8(is2, vBits));
                        uint32_t mLo = m & 0xFu;
                        uint32_t mHi = m >> 4;
                        uint8x8_t loPacked = vtbl1_u8(vzip1_u8(first, b1), vld1_u8(ch_utf16_mix_pack[mLo]));
                        uint8x8_t hiPacked = vtbl1_u8(vzip2_u8(first, b1), vld1_u8(ch_utf16_mix_pack[mHi]));
                        const size_t loCount = 4u + (size_t)__builtin_popcount(mLo);
                        const size_t hiCount = 4u + (size_t)__builtin_popcount(mHi);
                        vst1_u8(dst + out, loPacked);
                        vst1_u8(dst + out + loCount, hiPacked);
                        out += loCount + hiCount;
                        i += 8u;
                        if (i + 12u > len) break;
                        v = vld1q_u16(src + i);
                    } while (vmaxvq_u16(v) < 0x800u);
                    continue;
                }
            }
            if (vmax < 0xD800u && vminvq_u16(v) >= 0x800u) {
                do {
                    uint8x8_t b0 = vorr_u8(vdup_n_u8(0xE0u), vmovn_u16(vshrq_n_u16(v, 12)));
                    uint8x8_t b1 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(vshrq_n_u16(v, 6)), vdup_n_u8(0x3Fu)));
                    uint8x8_t b2 = vorr_u8(vdup_n_u8(0x80u), vand_u8(vmovn_u16(v), vdup_n_u8(0x3Fu)));
                    uint8x8x3_t tri = { { b0, b1, b2 } };
                    vst3_u8(dst + out, tri);
                    i += 8u;
                    out += 24u;
                    if (i + 8u > len) break;
                    v = vld1q_u16(src + i);
                } while (vmaxvq_u16(v) < 0xD800u && vminvq_u16(v) >= 0x800u);
                continue;
            }
        }
#endif
        const uint32_t u = src[i];
        if (u < 0x80u) {
            dst[out++] = (uint8_t)u;
            i += 1u;
        } else if (u < 0x800u) {
            dst[out++] = (uint8_t)(0xC0u | (u >> 6));
            dst[out++] = (uint8_t)(0x80u | (u & 0x3Fu));
            i += 1u;
        } else if (u >= 0xD800u && u <= 0xDBFFu && i + 1u < len) {
            const uint32_t low = src[i + 1u];
            if (low >= 0xDC00u && low <= 0xDFFFu) {
                const uint32_t cp = 0x10000u + ((u - 0xD800u) << 10) + (low - 0xDC00u);
                dst[out++] = (uint8_t)(0xF0u | (cp >> 18));
                dst[out++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
                dst[out++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
                dst[out++] = (uint8_t)(0x80u | (cp & 0x3Fu));
                i += 2u;
                continue;
            }
            dst[out++] = (uint8_t)(0xE0u | (u >> 12));
            dst[out++] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
            dst[out++] = (uint8_t)(0x80u | (u & 0x3Fu));
            i += 1u;
        } else {
            dst[out++] = (uint8_t)(0xE0u | (u >> 12));
            dst[out++] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
            dst[out++] = (uint8_t)(0x80u | (u & 0x3Fu));
            i += 1u;
        }
    }
    return out;
}

size_t ch_wtf8_to_utf16(const uint8_t *src, size_t len, uint16_t *dst) {
    size_t i = 0;
    size_t out = 0;
    while (i < len) {
        uint8_t b0 = src[i];
        if (b0 < 0x80u) {
#if defined(__aarch64__)
            if (i + 16u <= len) {
                uint8x16_t v = vld1q_u8(src + i);
                if (vmaxvq_u8(v) < 0x80u) {
                    do {
                        vst1q_u16(dst + out, vmovl_u8(vget_low_u8(v)));
                        vst1q_u16(dst + out + 8u, vmovl_high_u8(v));
                        i += 16u;
                        out += 16u;
                        if (i + 16u > len) break;
                        v = vld1q_u8(src + i);
                    } while (vmaxvq_u8(v) < 0x80u);
                    continue;
                }
                if (vmaxv_u8(vget_low_u8(v)) < 0x80u) {
                    vst1q_u16(dst + out, vmovl_u8(vget_low_u8(v)));
                    i += 8u;
                    out += 8u;
                    continue;
                }
                const size_t savedI = i;
                ch_neon_decode_mix_ascii_2byte(src, len, dst, &i, &out);
                if (i != savedI) continue;
            } else if (i + 8u <= len) {
                uint8x8_t v = vld1_u8(src + i);
                if (vmaxv_u8(v) < 0x80u) {
                    vst1q_u16(dst + out, vmovl_u8(v));
                    i += 8u;
                    out += 8u;
                    continue;
                }
            }
#endif
            do {
                dst[out++] = (uint16_t)b0;
                i += 1u;
            } while (i < len && (b0 = src[i]) < 0x80u);
        } else if ((b0 & 0xE0u) == 0xC0u && i + 1u < len) {
#if defined(__aarch64__)
            if (i + 16u <= len) {
                uint8x8x2_t p = vld2_u8(src + i);
                uint8x8_t bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xE0u)), vdup_n_u8(0xC0u));
                uint8x8_t bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                if (vmaxv_u8(vorr_u8(bad0, bad1)) == 0u) {
                    do {
                        uint16x8_t hi = vshlq_n_u16(vmovl_u8(vand_u8(p.val[0], vdup_n_u8(0x1Fu))), 6);
                        uint16x8_t lo = vmovl_u8(vand_u8(p.val[1], vdup_n_u8(0x3Fu)));
                        vst1q_u16(dst + out, vorrq_u16(hi, lo));
                        i += 16u;
                        out += 8u;
                        if (i + 16u > len) break;
                        p = vld2_u8(src + i);
                        bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xE0u)), vdup_n_u8(0xC0u));
                        bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                    } while (vmaxv_u8(vorr_u8(bad0, bad1)) == 0u);
                    continue;
                }
            }
            if (i + 17u <= len) {
                const size_t savedI = i;
                ch_neon_decode_mix_ascii_2byte(src, len, dst, &i, &out);
                if (i != savedI) continue;
            }
#endif
            do {
                const uint32_t cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(src[i + 1u] & 0x3Fu);
                dst[out++] = (uint16_t)cp;
                i += 2u;
                if (i + 1u >= len) break;
                b0 = src[i];
            } while ((b0 & 0xE0u) == 0xC0u);
        } else if ((b0 & 0xF0u) == 0xE0u && i + 2u < len) {
#if defined(__aarch64__)
            if (i + 24u <= len) {
                uint8x8x3_t p = vld3_u8(src + i);
                uint8x8_t bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xF0u)), vdup_n_u8(0xE0u));
                uint8x8_t bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                uint8x8_t bad2 = veor_u8(vand_u8(p.val[2], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                if (vmaxv_u8(vorr_u8(bad0, vorr_u8(bad1, bad2))) == 0u) {
                    do {
                        uint16x8_t h0 = vshlq_n_u16(vmovl_u8(vand_u8(p.val[0], vdup_n_u8(0x0Fu))), 12);
                        uint16x8_t h1 = vshlq_n_u16(vmovl_u8(vand_u8(p.val[1], vdup_n_u8(0x3Fu))), 6);
                        uint16x8_t h2 = vmovl_u8(vand_u8(p.val[2], vdup_n_u8(0x3Fu)));
                        vst1q_u16(dst + out, vorrq_u16(vorrq_u16(h0, h1), h2));
                        i += 24u;
                        out += 8u;
                        if (i + 24u > len) break;
                        p = vld3_u8(src + i);
                        bad0 = veor_u8(vand_u8(p.val[0], vdup_n_u8(0xF0u)), vdup_n_u8(0xE0u));
                        bad1 = veor_u8(vand_u8(p.val[1], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                        bad2 = veor_u8(vand_u8(p.val[2], vdup_n_u8(0xC0u)), vdup_n_u8(0x80u));
                    } while (vmaxv_u8(vorr_u8(bad0, vorr_u8(bad1, bad2))) == 0u);
                    continue;
                }
            }
#endif
            do {
                const uint32_t cp = ((uint32_t)(b0 & 0x0Fu) << 12) |
                                    ((uint32_t)(src[i + 1u] & 0x3Fu) << 6) |
                                    (uint32_t)(src[i + 2u] & 0x3Fu);
                dst[out++] = (uint16_t)cp;
                i += 3u;
                if (i + 2u >= len) break;
                b0 = src[i];
            } while ((b0 & 0xF0u) == 0xE0u);
        } else if ((b0 & 0xF8u) == 0xF0u && i + 3u < len) {
            do {
                const uint32_t cp = ((uint32_t)(b0 & 0x07u) << 18) |
                                    ((uint32_t)(src[i + 1u] & 0x3Fu) << 12) |
                                    ((uint32_t)(src[i + 2u] & 0x3Fu) << 6) |
                                    (uint32_t)(src[i + 3u] & 0x3Fu);
                if (cp >= 0x10000u && cp <= 0x10FFFFu) {
                    const uint32_t v = cp - 0x10000u;
                    dst[out++] = (uint16_t)(0xD800u + (v >> 10));
                    dst[out++] = (uint16_t)(0xDC00u + (v & 0x3FFu));
                } else {
                    dst[out++] = 0xFFFDu;
                }
                i += 4u;
                if (i + 3u >= len) break;
                b0 = src[i];
            } while ((b0 & 0xF8u) == 0xF0u);
        } else {
            dst[out++] = 0xFFFDu;
            i += 1u;
        }
    }
    return out;
}
