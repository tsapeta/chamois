/*
 * Pure C11 codecs (Base64, Hex, btoa/atob, URI, escape/unescape) and
 * ECMA-262 whitespace trimming, StringToNumber, parseInt, and parseFloat.
 */
#include "include/Codecs.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* ---- Lookup tables ---- */

static const uint8_t kB64StdEnc[65] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static const uint8_t kB64UrlEnc[65] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
static const uint8_t kHexLower[17]  = "0123456789abcdef";
static const uint8_t kHexUpper[17]  = "0123456789ABCDEF";

/* -1 = invalid, 0..63 = valid base64 value */
static const int8_t kB64StdDec[256] = {
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,62,-1,-1,-1,63,
    52,53,54,55,56,57,58,59,60,61,-1,-1,-1,-1,-1,-1,
    -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
    15,16,17,18,19,20,21,22,23,24,25,-1,-1,-1,-1,-1,
    -1,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
    41,42,43,44,45,46,47,48,49,50,51,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
};

static const int8_t kB64UrlDec[256] = {
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,62,-1,-1,
    52,53,54,55,56,57,58,59,60,61,-1,-1,-1,-1,-1,-1,
    -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
    15,16,17,18,19,20,21,22,23,24,25,-1,-1,-1,-1,63,
    -1,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
    41,42,43,44,45,46,47,48,49,50,51,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
};

static const int8_t kHexDec[256] = {
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
     0, 1, 2, 3, 4, 5, 6, 7, 8, 9,-1,-1,-1,-1,-1,-1,
    -1,10,11,12,13,14,15,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,10,11,12,13,14,15,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,
    -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1
};

/* Bit 0: encodeURIComponent unescaped; Bit 1: encodeURI reserved + '#' (also unescaped when keepReserved=1). */
static const uint8_t kUriFlags[128] = {
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
    0,1,0,2,2,0,2,1, 1,1,1,2,2,1,1,2, /* '!' '#' '$' '&' '\'' '(' ')' '*' '+' ',' '-' '.' '/' */
    1,1,1,1,1,1,1,1, 1,1,2,2,0,2,0,2, /* '0'-'9' ':' ';' '=' '?' */
    2,1,1,1,1,1,1,1, 1,1,1,1,1,1,1,1, /* '@' 'A'-'O' */
    1,1,1,1,1,1,1,1, 1,1,1,0,0,0,0,1, /* 'P'-'Z' '_' */
    0,1,1,1,1,1,1,1, 1,1,1,1,1,1,1,1, /* 'a'-'o' */
    1,1,1,1,1,1,1,1, 1,1,1,0,0,0,1,0  /* 'p'-'z' '~' */
};

static inline int ch_is_ascii_b64_ws(uint8_t c) {
    return c == 0x20u || c == 0x09u || c == 0x0Au || c == 0x0Cu || c == 0x0Du;
}

static inline uint8_t *ch_codec_alloc_out(size_t need, uint8_t *stackBuf, size_t stackCap, uint8_t **outHeapBuf) {
    *outHeapBuf = NULL;
    if (need <= stackCap) return stackBuf;
    uint8_t *p = (uint8_t *)malloc(need > 0u ? need : 1u);
    if (p != NULL) *outHeapBuf = p;
    return p;
}

/* ---- ES2025 Uint8Array Base64 & Hex ---- */

size_t ch_codec_base64_encode(const uint8_t *src, size_t len, int isUrl, int omitPadding, uint8_t *dst) {
    const uint8_t *tbl = isUrl ? kB64UrlEnc : kB64StdEnc;
    size_t i = 0u, o = 0u;
    while (i + 3u <= len) {
        const uint32_t v = ((uint32_t)src[i] << 16) | ((uint32_t)src[i + 1u] << 8) | (uint32_t)src[i + 2u];
        dst[o]      = tbl[(v >> 18) & 0x3Fu];
        dst[o + 1u] = tbl[(v >> 12) & 0x3Fu];
        dst[o + 2u] = tbl[(v >> 6)  & 0x3Fu];
        dst[o + 3u] = tbl[v & 0x3Fu];
        i += 3u;
        o += 4u;
    }
    const size_t rem = len - i;
    if (rem == 1u) {
        const uint32_t b0 = src[i];
        dst[o++] = tbl[b0 >> 2];
        dst[o++] = tbl[(b0 & 0x03u) << 4];
        if (!omitPadding) { dst[o++] = '='; dst[o++] = '='; }
    } else if (rem == 2u) {
        const uint32_t b0 = src[i], b1 = src[i + 1u];
        dst[o++] = tbl[b0 >> 2];
        dst[o++] = tbl[((b0 & 0x03u) << 4) | (b1 >> 4)];
        dst[o++] = tbl[(b1 & 0x0Fu) << 2];
        if (!omitPadding) { dst[o++] = '='; }
    }
    return o;
}

ChCodecStatus ch_codec_base64_decode(
    const uint8_t *wtf8,
    size_t wtf8Len,
    int isUrl,
    int handling,
    uint8_t *outBytes,
    size_t maxOutBytes,
    size_t *outReadUnits,
    size_t *outWrittenBytes
) {
    if (maxOutBytes == 0u) {
        *outReadUnits = 0u;
        *outWrittenBytes = 0u;
        return CH_CODEC_OK;
    }
    const int8_t *lut = isUrl ? kB64UrlDec : kB64StdDec;
    size_t idx = 0u, read = 0u, written = 0u;
    uint8_t chunk[4];
    int chunkLen = 0;

    for (;;) {
        /* Fast 4-char ASCII burst when aligned and >= 3 output bytes remain. */
        if (chunkLen == 0) {
            while (idx + 4u <= wtf8Len && written + 3u <= maxOutBytes) {
                const int8_t v0 = lut[wtf8[idx]];
                const int8_t v1 = lut[wtf8[idx + 1u]];
                const int8_t v2 = lut[wtf8[idx + 2u]];
                const int8_t v3 = lut[wtf8[idx + 3u]];
                if (__builtin_expect((v0 | v1 | v2 | v3) < 0, 0)) break;
                const uint32_t w = ((uint32_t)v0 << 18) | ((uint32_t)v1 << 12) | ((uint32_t)v2 << 6) | (uint32_t)v3;
                outBytes[written]      = (uint8_t)(w >> 16);
                outBytes[written + 1u] = (uint8_t)(w >> 8);
                outBytes[written + 2u] = (uint8_t)w;
                written += 3u;
                idx += 4u;
                read = idx;
            }
            if (written == maxOutBytes) {
                *outReadUnits = read;
                *outWrittenBytes = written;
                return CH_CODEC_OK;
            }
        }

        while (idx < wtf8Len && ch_is_ascii_b64_ws(wtf8[idx])) idx++;
        if (idx >= wtf8Len) {
            if (chunkLen == 0) {
                *outReadUnits = wtf8Len;
                *outWrittenBytes = written;
                return CH_CODEC_OK;
            }
            if (handling == (int)CH_B64_STOP_BEFORE_PARTIAL) {
                *outReadUnits = read;
                *outWrittenBytes = written;
                return CH_CODEC_OK;
            }
            if (handling == (int)CH_B64_STRICT) {
                return CH_CODEC_ERR_SYNTAX;
            }
            if (chunkLen == 1) return CH_CODEC_ERR_SYNTAX;
            if (chunkLen == 2) {
                outBytes[written++] = (uint8_t)((chunk[0] << 2) | (chunk[1] >> 4));
            } else {
                outBytes[written++] = (uint8_t)((chunk[0] << 2) | (chunk[1] >> 4));
                outBytes[written++] = (uint8_t)(((chunk[1] & 0x0Fu) << 4) | (chunk[2] >> 2));
            }
            *outReadUnits = wtf8Len;
            *outWrittenBytes = written;
            return CH_CODEC_OK;
        }

        const uint8_t ch = wtf8[idx++];
        if (ch == '=') {
            if (chunkLen < 2) return CH_CODEC_ERR_SYNTAX;
            while (idx < wtf8Len && ch_is_ascii_b64_ws(wtf8[idx])) idx++;
            if (chunkLen == 2) {
                if (idx >= wtf8Len) {
                    if (handling == (int)CH_B64_STOP_BEFORE_PARTIAL) {
                        *outReadUnits = read;
                        *outWrittenBytes = written;
                        return CH_CODEC_OK;
                    }
                    return CH_CODEC_ERR_SYNTAX;
                }
                if (wtf8[idx] != '=') return CH_CODEC_ERR_SYNTAX;
                idx++;
                while (idx < wtf8Len && ch_is_ascii_b64_ws(wtf8[idx])) idx++;
            }
            if (idx < wtf8Len) return CH_CODEC_ERR_SYNTAX;
            if (chunkLen == 2) {
                if (handling == (int)CH_B64_STRICT && (chunk[1] & 0x0Fu) != 0u) return CH_CODEC_ERR_SYNTAX;
                outBytes[written++] = (uint8_t)((chunk[0] << 2) | (chunk[1] >> 4));
            } else {
                if (handling == (int)CH_B64_STRICT && (chunk[2] & 0x03u) != 0u) return CH_CODEC_ERR_SYNTAX;
                outBytes[written++] = (uint8_t)((chunk[0] << 2) | (chunk[1] >> 4));
                outBytes[written++] = (uint8_t)(((chunk[1] & 0x0Fu) << 4) | (chunk[2] >> 2));
            }
            *outReadUnits = wtf8Len;
            *outWrittenBytes = written;
            return CH_CODEC_OK;
        }

        const int8_t v = lut[ch];
        if (v < 0) return CH_CODEC_ERR_SYNTAX;

        const size_t remaining = maxOutBytes - written;
        if ((remaining == 1u && chunkLen == 2) || (remaining == 2u && chunkLen == 3)) {
            *outReadUnits = read;
            *outWrittenBytes = written;
            return CH_CODEC_OK;
        }

        chunk[chunkLen++] = (uint8_t)v;
        if (chunkLen == 4) {
            outBytes[written++] = (uint8_t)((chunk[0] << 2) | (chunk[1] >> 4));
            outBytes[written++] = (uint8_t)(((chunk[1] & 0x0Fu) << 4) | (chunk[2] >> 2));
            outBytes[written++] = (uint8_t)(((chunk[2] & 0x03u) << 6) | chunk[3]);
            read = idx;
            chunkLen = 0;
            if (written == maxOutBytes) {
                *outReadUnits = read;
                *outWrittenBytes = written;
                return CH_CODEC_OK;
            }
        }
    }
}

size_t ch_codec_hex_encode(const uint8_t *src, size_t len, uint8_t *dst) {
    for (size_t i = 0u; i < len; i++) {
        const uint8_t b = src[i];
        dst[i * 2u]      = kHexLower[b >> 4];
        dst[i * 2u + 1u] = kHexLower[b & 0x0Fu];
    }
    return len * 2u;
}

ChCodecStatus ch_codec_hex_decode(
    const uint8_t *wtf8,
    size_t wtf8Len,
    size_t utf16Len,
    uint8_t *outBytes,
    size_t maxOutBytes,
    size_t *outReadUnits,
    size_t *outWrittenBytes
) {
    if ((utf16Len & 1u) != 0u) return CH_CODEC_ERR_ODD_HEX;
    const size_t totalPairs = utf16Len >> 1;
    const size_t pairs = totalPairs < maxOutBytes ? totalPairs : maxOutBytes;
    if (pairs == 0u) {
        *outReadUnits = 0u;
        *outWrittenBytes = 0u;
        return CH_CODEC_OK;
    }
    if (pairs * 2u > wtf8Len) return CH_CODEC_ERR_SYNTAX;
    for (size_t i = 0u; i < pairs; i++) {
        const int8_t hi = kHexDec[wtf8[i * 2u]];
        const int8_t lo = kHexDec[wtf8[i * 2u + 1u]];
        if (__builtin_expect((hi | lo) < 0, 0)) return CH_CODEC_ERR_SYNTAX;
        outBytes[i] = (uint8_t)((hi << 4) | lo);
    }
    *outReadUnits = pairs * 2u;
    *outWrittenBytes = pairs;
    return CH_CODEC_OK;
}

/* ---- HTML btoa / atob ---- */

ChCodecStatus ch_codec_btoa(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    if (wtf8Len == 0u) { *outPtr = stackBuf; *outLen = 0u; return CH_CODEC_OK; }

    /* Fast check: pure ASCII? */
    int pureAscii = 1;
    for (size_t i = 0u; i < wtf8Len; i++) {
        if (wtf8[i] >= 0x80u) { pureAscii = 0; break; }
    }
    if (pureAscii) {
        const size_t need = ((wtf8Len + 2u) / 3u) * 4u;
        uint8_t *dst = ch_codec_alloc_out(need, stackBuf, stackCap, outHeapBuf);
        if (dst == NULL) return CH_CODEC_ERR_OOM;
        *outLen = ch_codec_base64_encode(wtf8, wtf8Len, 0, 0, dst);
        *outPtr = dst;
        return CH_CODEC_OK;
    }

    /* Decode WTF-8 Latin-1 (<= 0xFF) into bytes first; reject any code point > 0xFF. */
    uint8_t tmpStack[512];
    uint8_t *latinHeap = NULL;
    uint8_t *latin = (wtf8Len <= sizeof(tmpStack)) ? tmpStack : (uint8_t *)malloc(wtf8Len);
    if (latin == NULL) return CH_CODEC_ERR_OOM;
    if (latin != tmpStack) latinHeap = latin;

    size_t n = 0u;
    size_t i = 0u;
    while (i < wtf8Len) {
        const uint8_t b0 = wtf8[i++];
        if (b0 < 0x80u) {
            latin[n++] = b0;
        } else if ((b0 == 0xC2u || b0 == 0xC3u) && i < wtf8Len) {
            const uint8_t b1 = wtf8[i++];
            latin[n++] = (uint8_t)(((b0 & 0x03u) << 6) | (b1 & 0x3Fu));
        } else {
            free(latinHeap);
            return CH_CODEC_ERR_INVALID_CHAR;
        }
    }

    const size_t need = ((n + 2u) / 3u) * 4u;
    uint8_t *dst = ch_codec_alloc_out(need, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) {
        free(latinHeap);
        return CH_CODEC_ERR_OOM;
    }
    *outLen = ch_codec_base64_encode(latin, n, 0, 0, dst);
    free(latinHeap);
    *outPtr = dst;
    return CH_CODEC_OK;
}

ChCodecStatus ch_codec_atob(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    /* Strip ASCII whitespace and validate <= 0x7F. */
    uint8_t stripStack[512];
    uint8_t *stripHeap = NULL;
    uint8_t *data = (wtf8Len <= sizeof(stripStack)) ? stripStack : (uint8_t *)malloc(wtf8Len > 0u ? wtf8Len : 1u);
    if (data == NULL) return CH_CODEC_ERR_OOM;
    if (data != stripStack) stripHeap = data;

    size_t n = 0u;
    for (size_t i = 0u; i < wtf8Len; i++) {
        const uint8_t c = wtf8[i];
        if (ch_is_ascii_b64_ws(c)) continue;
        if (c > 0x7Fu) { free(stripHeap); return CH_CODEC_ERR_INVALID_CHAR; }
        data[n++] = c;
    }
    if ((n & 3u) == 0u) {
        if (n > 0u && data[n - 1u] == '=') n--;
        if (n > 0u && data[n - 1u] == '=') n--;
    }
    if ((n & 3u) == 1u) { free(stripHeap); return CH_CODEC_ERR_INVALID_CHAR; }

    /* Max UTF-8 length is 2 bytes per decoded Latin-1 byte. */
    const size_t maxBytes = ((n * 3u) / 4u) * 2u + 4u;
    uint8_t *dst = ch_codec_alloc_out(maxBytes, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) { free(stripHeap); return CH_CODEC_ERR_OOM; }

    size_t o = 0u;
    uint32_t acc = 0u;
    int bits = 0;
    for (size_t i = 0u; i < n; i++) {
        const int8_t v = kB64StdDec[data[i]];
        if (__builtin_expect(v < 0, 0)) {
            free(stripHeap);
            if (*outHeapBuf != NULL) { free(*outHeapBuf); *outHeapBuf = NULL; }
            return CH_CODEC_ERR_INVALID_CHAR;
        }
        acc = (acc << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            const uint8_t b = (uint8_t)((acc >> bits) & 0xFFu);
            if (b < 0x80u) {
                dst[o++] = b;
            } else {
                dst[o++] = (uint8_t)(0xC0u | (b >> 6));
                dst[o++] = (uint8_t)(0x80u | (b & 0x3Fu));
            }
        }
    }
    free(stripHeap);
    *outPtr = dst;
    *outLen = o;
    return CH_CODEC_OK;
}

/* ---- ECMA-262 encodeURI / encodeURIComponent / decodeURI / decodeURIComponent ---- */

ChCodecStatus ch_codec_uri_encode(
    const uint8_t *wtf8, size_t wtf8Len, int keepReserved,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    const uint8_t mask = keepReserved ? 3u : 1u;
    /* Worst case: every byte becomes 3 bytes (%XX). */
    if (wtf8Len > SIZE_MAX / 3u) return CH_CODEC_ERR_OOM;
    uint8_t *dst = ch_codec_alloc_out(wtf8Len * 3u, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return CH_CODEC_ERR_OOM;

    size_t o = 0u;
    size_t i = 0u;
    while (i < wtf8Len) {
        const uint8_t b = wtf8[i];
        if (b < 0x80u) {
            if ((kUriFlags[b] & mask) != 0u) {
                dst[o++] = b;
            } else {
                dst[o++] = '%';
                dst[o++] = kHexUpper[b >> 4];
                dst[o++] = kHexUpper[b & 0x0Fu];
            }
            i++;
        } else {
            /* In WTF-8, lone surrogates are 0xED 0xA0..0xBF 0x80..0xBF -> URIError. */
            if (b == 0xEDu && i + 2u < wtf8Len && wtf8[i + 1u] >= 0xA0u) {
                if (*outHeapBuf != NULL) { free(*outHeapBuf); *outHeapBuf = NULL; }
                return CH_CODEC_ERR_URI;
            }
            dst[o++] = '%';
            dst[o++] = kHexUpper[b >> 4];
            dst[o++] = kHexUpper[b & 0x0Fu];
            i++;
        }
    }
    *outPtr = dst;
    *outLen = o;
    return CH_CODEC_OK;
}

ChCodecStatus ch_codec_uri_decode(
    const uint8_t *wtf8, size_t wtf8Len, int preserveReserved,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    /* Decoded UTF-8 length is always <= wtf8Len. */
    uint8_t *dst = ch_codec_alloc_out(wtf8Len, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return CH_CODEC_ERR_OOM;

    size_t o = 0u;
    size_t k = 0u;
    while (k < wtf8Len) {
        const uint8_t c = wtf8[k];
        if (c != '%') {
            dst[o++] = c;
            k++;
            continue;
        }
        const size_t start = k;
        if (k + 2u >= wtf8Len) goto uri_err;
        const int8_t h1 = kHexDec[wtf8[k + 1u]];
        const int8_t h2 = kHexDec[wtf8[k + 2u]];
        if ((h1 | h2) < 0) goto uri_err;
        const uint8_t b0 = (uint8_t)((h1 << 4) | h2);
        k += 3u;
        if ((b0 & 0x80u) == 0u) {
            if (preserveReserved && (kUriFlags[b0] & 2u) != 0u) {
                dst[o++] = wtf8[start];
                dst[o++] = wtf8[start + 1u];
                dst[o++] = wtf8[start + 2u];
            } else {
                dst[o++] = b0;
            }
            continue;
        }
        uint32_t n, cp;
        if ((b0 & 0xE0u) == 0xC0u)      { n = 2u; cp = (uint32_t)(b0 & 0x1Fu); }
        else if ((b0 & 0xF0u) == 0xE0u) { n = 3u; cp = (uint32_t)(b0 & 0x0Fu); }
        else if ((b0 & 0xF8u) == 0xF0u) { n = 4u; cp = (uint32_t)(b0 & 0x07u); }
        else goto uri_err;
        if (k + 3u * (size_t)(n - 1u) > wtf8Len) goto uri_err;
        uint8_t seq[4];
        seq[0] = b0;
        for (uint32_t j = 1u; j < n; j++) {
            if (wtf8[k] != '%') goto uri_err;
            const int8_t ch1 = kHexDec[wtf8[k + 1u]];
            const int8_t ch2 = kHexDec[wtf8[k + 2u]];
            if ((ch1 | ch2) < 0) goto uri_err;
            const uint8_t bx = (uint8_t)((ch1 << 4) | ch2);
            if ((bx & 0xC0u) != 0x80u) goto uri_err;
            seq[j] = bx;
            cp = (cp << 6) | (uint32_t)(bx & 0x3Fu);
            k += 3u;
        }
        if ((n == 2u && cp < 0x80u) || (n == 3u && cp < 0x800u) || (n == 4u && cp < 0x10000u) ||
            (cp >= 0xD800u && cp <= 0xDFFFu) || cp > 0x10FFFFu) {
            goto uri_err;
        }
        for (uint32_t j = 0u; j < n; j++) dst[o++] = seq[j];
    }
    *outPtr = dst;
    *outLen = o;
    return CH_CODEC_OK;

uri_err:
    if (*outHeapBuf != NULL) { free(*outHeapBuf); *outHeapBuf = NULL; }
    return CH_CODEC_ERR_URI;
}

/* ---- Annex B escape / unescape ---- */

static inline void ch_esc_emit_u16(uint16_t u, uint8_t *dst, size_t *o) {
    if ((u >= 'A' && u <= 'Z') || (u >= 'a' && u <= 'z') || (u >= '0' && u <= '9') ||
        u == '@' || u == '*' || u == '_' || u == '+' || u == '-' || u == '.' || u == '/') {
        dst[(*o)++] = (uint8_t)u;
    } else if (u < 0x100u) {
        dst[(*o)++] = '%';
        dst[(*o)++] = kHexUpper[u >> 4];
        dst[(*o)++] = kHexUpper[u & 0xFu];
    } else {
        dst[(*o)++] = '%';
        dst[(*o)++] = 'u';
        dst[(*o)++] = kHexUpper[(u >> 12) & 0xFu];
        dst[(*o)++] = kHexUpper[(u >> 8)  & 0xFu];
        dst[(*o)++] = kHexUpper[(u >> 4)  & 0xFu];
        dst[(*o)++] = kHexUpper[u & 0xFu];
    }
}

ChCodecStatus ch_codec_escape(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    /* Worst case: 2-byte UTF-8 >= 0x100 -> 6 bytes (%uXXXX); 4-byte UTF-8 -> 12 bytes (3x bytes). */
    if (wtf8Len > SIZE_MAX / 6u) return CH_CODEC_ERR_OOM;
    uint8_t *dst = ch_codec_alloc_out(wtf8Len * 6u, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return CH_CODEC_ERR_OOM;

    size_t o = 0u, i = 0u;
    while (i < wtf8Len) {
        const uint8_t b0 = wtf8[i++];
        if (b0 < 0x80u) {
            ch_esc_emit_u16((uint16_t)b0, dst, &o);
        } else if ((b0 & 0xE0u) == 0xC0u && i < wtf8Len) {
            const uint16_t u = (uint16_t)(((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(wtf8[i++] & 0x3Fu));
            ch_esc_emit_u16(u, dst, &o);
        } else if ((b0 & 0xF0u) == 0xE0u && i + 1u < wtf8Len) {
            const uint16_t u = (uint16_t)(((uint32_t)(b0 & 0x0Fu) << 12) |
                                          ((uint32_t)(wtf8[i] & 0x3Fu) << 6) |
                                          (uint32_t)(wtf8[i + 1u] & 0x3Fu));
            i += 2u;
            ch_esc_emit_u16(u, dst, &o);
        } else if ((b0 & 0xF8u) == 0xF0u && i + 2u < wtf8Len) {
            const uint32_t cp = (((uint32_t)(b0 & 0x07u) << 18) |
                                 ((uint32_t)(wtf8[i] & 0x3Fu) << 12) |
                                 ((uint32_t)(wtf8[i + 1u] & 0x3Fu) << 6) |
                                 (uint32_t)(wtf8[i + 2u] & 0x3Fu)) - 0x10000u;
            i += 3u;
            ch_esc_emit_u16((uint16_t)(0xD800u + (cp >> 10)), dst, &o);
            ch_esc_emit_u16((uint16_t)(0xDC00u + (cp & 0x3FFu)), dst, &o);
        }
    }
    *outPtr = dst;
    *outLen = o;
    return CH_CODEC_OK;
}

static inline void ch_unesc_append_u16(uint16_t u, uint8_t *dst, size_t *o) {
    if (u < 0x80u) {
        dst[(*o)++] = (uint8_t)u;
    } else if (u < 0x800u) {
        dst[(*o)++] = (uint8_t)(0xC0u | (u >> 6));
        dst[(*o)++] = (uint8_t)(0x80u | (u & 0x3Fu));
    } else if (u >= 0xDC00u && u <= 0xDFFFu && *o >= 3u &&
               dst[*o - 3u] == 0xEDu && dst[*o - 2u] >= 0xA0u && dst[*o - 2u] <= 0xAFu) {
        /* Merge preceding high surrogate with this low surrogate into canonical 4-byte WTF-8. */
        const uint32_t hi = (((uint32_t)(dst[*o - 2u] & 0x0Fu)) << 6) | (uint32_t)(dst[*o - 1u] & 0x3Fu);
        const uint32_t lo = (uint32_t)(u - 0xDC00u);
        const uint32_t cp = 0x10000u + (hi << 10) + lo;
        *o -= 3u;
        dst[(*o)++] = (uint8_t)(0xF0u | (cp >> 18));
        dst[(*o)++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
        dst[(*o)++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[(*o)++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else {
        dst[(*o)++] = (uint8_t)(0xE0u | (u >> 12));
        dst[(*o)++] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
        dst[(*o)++] = (uint8_t)(0x80u | (u & 0x3Fu));
    }
}

ChCodecStatus ch_codec_unescape(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
) {
    *outHeapBuf = NULL;
    /* Output WTF-8 length is always <= wtf8Len (+4 safety). */
    uint8_t *dst = ch_codec_alloc_out(wtf8Len + 4u, stackBuf, stackCap, outHeapBuf);
    if (dst == NULL) return CH_CODEC_ERR_OOM;

    size_t o = 0u, k = 0u;
    while (k < wtf8Len) {
        const uint8_t b0 = wtf8[k];
        if (b0 == '%') {
            if (k + 6u <= wtf8Len && wtf8[k + 1u] == 'u') {
                const int8_t a = kHexDec[wtf8[k + 2u]], b = kHexDec[wtf8[k + 3u]];
                const int8_t d = kHexDec[wtf8[k + 4u]], e = kHexDec[wtf8[k + 5u]];
                if ((a | b | d | e) >= 0) {
                    const uint16_t u = (uint16_t)(((uint32_t)a << 12) | ((uint32_t)b << 8) | ((uint32_t)d << 4) | (uint32_t)e);
                    ch_unesc_append_u16(u, dst, &o);
                    k += 6u;
                    continue;
                }
            }
            if (k + 3u <= wtf8Len) {
                const int8_t a = kHexDec[wtf8[k + 1u]], b = kHexDec[wtf8[k + 2u]];
                if ((a | b) >= 0) {
                    ch_unesc_append_u16((uint16_t)((a << 4) | b), dst, &o);
                    k += 3u;
                    continue;
                }
            }
            dst[o++] = '%';
            k++;
        } else if (b0 < 0x80u) {
            dst[o++] = b0;
            k++;
        } else if ((b0 & 0xE0u) == 0xC0u && k + 1u < wtf8Len) {
            dst[o++] = b0; dst[o++] = wtf8[k + 1u]; k += 2u;
        } else if ((b0 & 0xF0u) == 0xE0u && k + 2u < wtf8Len) {
            const uint16_t u = (uint16_t)(((uint32_t)(b0 & 0x0Fu) << 12) |
                                          ((uint32_t)(wtf8[k + 1u] & 0x3Fu) << 6) |
                                          (uint32_t)(wtf8[k + 2u] & 0x3Fu));
            ch_unesc_append_u16(u, dst, &o);
            k += 3u;
        } else if ((b0 & 0xF8u) == 0xF0u && k + 3u < wtf8Len) {
            dst[o++] = b0; dst[o++] = wtf8[k + 1u]; dst[o++] = wtf8[k + 2u]; dst[o++] = wtf8[k + 3u];
            k += 4u;
        } else {
            dst[o++] = b0;
            k++;
        }
    }
    *outPtr = dst;
    *outLen = o;
    return CH_CODEC_OK;
}

/* ---- ECMA-262 Whitespace Trim, StringToNumber, parseInt, parseFloat ---- */

static inline size_t ch_js_ws_size(const uint8_t *s, size_t len, size_t pos) {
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

void ch_str_trim_bounds(
    const uint8_t *bytes, size_t len, int trimStart, int trimEnd,
    size_t *outStart, size_t *outEnd
) {
    size_t low = 0u, high = len;
    if (trimStart) {
        while (low < high) {
            const size_t w = ch_js_ws_size(bytes, high, low);
            if (w == 0u) break;
            low += w;
        }
    }
    if (trimEnd) {
        while (high > low) {
            if (ch_js_ws_size(bytes, high, high - 1u) == 1u) high -= 1u;
            else if (high - low >= 2u && ch_js_ws_size(bytes, high, high - 2u) == 2u) high -= 2u;
            else if (high - low >= 3u && ch_js_ws_size(bytes, high, high - 3u) == 3u) high -= 3u;
            else break;
        }
    }
    *outStart = low;
    *outEnd = high;
}

static const double kPow10Exact[23] = {
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
};

/* Parse validated ASCII decimal slice p[0..n) into double, using exact fast path or strtod. */
static double ch_parse_validated_decimal(const uint8_t *p, size_t n) {
    size_t i = 0u;
    int neg = 0;
    if (p[i] == '-') { neg = 1; i++; }
    else if (p[i] == '+') { i++; }

    uint64_t mant = 0u;
    uint32_t sigDigits = 0u;
    int32_t fracDigits = 0;
    int fastOk = 1;

    while (i < n && p[i] >= '0' && p[i] <= '9') {
        const uint8_t d = (uint8_t)(p[i++] - '0');
        if (sigDigits == 0u && d == 0u) continue;
        if (sigDigits < 15u) {
            mant = mant * 10u + (uint64_t)d;
            sigDigits++;
        } else {
            fastOk = 0;
            break;
        }
    }
    if (fastOk && i < n && p[i] == '.') {
        i++;
        while (i < n && p[i] >= '0' && p[i] <= '9') {
            const uint8_t d = (uint8_t)(p[i++] - '0');
            if (sigDigits == 0u && d == 0u) {
                fracDigits++;
            } else if (sigDigits < 15u) {
                mant = mant * 10u + (uint64_t)d;
                sigDigits++;
                fracDigits++;
            } else {
                fastOk = 0;
                break;
            }
        }
    }
    int32_t exp10 = -fracDigits;
    if (fastOk && i < n && (p[i] == 'e' || p[i] == 'E')) {
        i++;
        int expNeg = 0;
        if (i < n && p[i] == '-') { expNeg = 1; i++; }
        else if (i < n && p[i] == '+') { i++; }
        int32_t ev = 0;
        while (i < n && p[i] >= '0' && p[i] <= '9') {
            if (ev < 10000) ev = ev * 10 + (int32_t)(p[i] - '0');
            i++;
        }
        exp10 += expNeg ? -ev : ev;
    }
    if (fastOk && i == n) {
        if (mant == 0u) return neg ? -0.0 : 0.0;
        if (exp10 >= 0 && exp10 <= 22) {
            double res = (double)mant * kPow10Exact[exp10];
            return neg ? -res : res;
        }
        if (exp10 < 0 && exp10 >= -22) {
            double res = (double)mant / kPow10Exact[-exp10];
            return neg ? -res : res;
        }
    }

    char stackTmp[512];
    char *heapTmp = NULL;
    char *buf = (n < sizeof(stackTmp)) ? stackTmp : (char *)malloc(n + 1u);
    if (buf == NULL) return NAN;
    if (buf != stackTmp) heapTmp = buf;
    memcpy(buf, p, n);
    buf[n] = '\0';
    char *endPtr = NULL;
    double res = strtod(buf, &endPtr);
    free(heapTmp);
    return (endPtr == buf + n) ? res : NAN;
}

double ch_str_to_number(const uint8_t *bytes, size_t len) {
    /* Fast path for plain ASCII integer/decimal strings up to 15 chars without surrounding whitespace. */
    if (len > 0u) {
        const size_t sign = bytes[0] == '-' ? 1u : 0u;
        if (len - sign >= 1u && len - sign <= 15u) {
            uint64_t m = 0u;
            size_t k = sign, point = 0u;
            do {
                const uint32_t d = (uint32_t)bytes[k++] - '0';
                if (d <= 9u) {
                    m = m * 10u + d;
                } else if (d == (uint32_t)'.' - '0' && point == 0u) {
                    point = k;
                } else {
                    k = 0u;
                    break;
                }
            } while (k < len);
            if (k != 0u && (point == 0u || len - sign > 1u)) {
                const double v = point == 0u ? (double)m : (double)m / kPow10Exact[len - point];
                return sign ? -v : v;
            }
        }
    }
    size_t start = 0u, end = 0u;
    ch_str_trim_bounds(bytes, len, 1, 1, &start, &end);
    const size_t n = end - start;
    if (n == 0u) return 0.0;
    const uint8_t *p = bytes + start;

    if (n == 8u && memcmp(p, "Infinity", 8u) == 0) return INFINITY;
    if (n == 9u && p[0] == '+' && memcmp(p + 1u, "Infinity", 8u) == 0) return INFINITY;
    if (n == 9u && p[0] == '-' && memcmp(p + 1u, "Infinity", 8u) == 0) return -INFINITY;

    if (n >= 2u && p[0] == '0') {
        const uint8_t c1 = p[1];
        if (c1 == 'x' || c1 == 'X') {
            if (n == 2u) return NAN;
            uint64_t accU = 0u;
            int fits64 = 1;
            double accD = 0.0;
            for (size_t i = 2u; i < n; i++) {
                const int8_t d = kHexDec[p[i]];
                if (d < 0) return NAN;
                if (fits64) {
                    if (accU > (UINT64_MAX >> 4)) {
                        fits64 = 0;
                        accD = (double)accU * 16.0 + (double)d;
                    } else {
                        accU = (accU << 4) | (uint64_t)d;
                    }
                } else {
                    accD = accD * 16.0 + (double)d;
                }
            }
            return fits64 ? (double)accU : accD;
        }
        if (c1 == 'b' || c1 == 'B') {
            if (n == 2u) return NAN;
            double acc = 0.0;
            for (size_t i = 2u; i < n; i++) {
                const uint8_t c = p[i];
                if (c == '0') acc *= 2.0;
                else if (c == '1') acc = acc * 2.0 + 1.0;
                else return NAN;
            }
            return acc;
        }
        if (c1 == 'o' || c1 == 'O') {
            if (n == 2u) return NAN;
            double acc = 0.0;
            for (size_t i = 2u; i < n; i++) {
                const uint8_t c = p[i];
                if (c < '0' || c > '7') return NAN;
                acc = acc * 8.0 + (double)(c - '0');
            }
            return acc;
        }
    }

    /* Validate ECMA-262 StrDecimalLiteral grammar strictly (rejects inf/nan/+0x1/hex-float/junk). */
    size_t i = 0u;
    if (p[i] == '+' || p[i] == '-') i++;
    if (i >= n) return NAN;
    int sawDigit = 0;
    while (i < n && p[i] >= '0' && p[i] <= '9') { sawDigit = 1; i++; }
    if (i < n && p[i] == '.') {
        i++;
        while (i < n && p[i] >= '0' && p[i] <= '9') { sawDigit = 1; i++; }
    }
    if (!sawDigit) return NAN;
    if (i < n && (p[i] == 'e' || p[i] == 'E')) {
        i++;
        if (i < n && (p[i] == '+' || p[i] == '-')) i++;
        int sawExp = 0;
        while (i < n && p[i] >= '0' && p[i] <= '9') { sawExp = 1; i++; }
        if (!sawExp) return NAN;
    }
    if (i != n) return NAN;
    return ch_parse_validated_decimal(p, n);
}

double ch_str_parse_int(const uint8_t *bytes, size_t len, int32_t radix) {
    size_t start = 0u, end = 0u;
    ch_str_trim_bounds(bytes, len, 1, 0, &start, &end);
    if (start >= len) return NAN;

    const uint8_t *p = bytes + start;
    const size_t n = len - start;
    size_t idx = 0u;
    int neg = 0;
    if (p[idx] == '-') { neg = 1; idx++; }
    else if (p[idx] == '+') { idx++; }

    int stripPrefix = 1;
    if (radix != 0) {
        if (radix < 2 || radix > 36) return NAN;
        if (radix != 16) stripPrefix = 0;
    } else {
        radix = 10;
    }
    if (stripPrefix && idx + 1u < n && p[idx] == '0' && (p[idx + 1u] == 'x' || p[idx + 1u] == 'X')) {
        radix = 16;
        idx += 2u;
    }

    const uint64_t safeLimit = (UINT64_C(1) << 53) - 1u;
    uint64_t accU = 0u;
    int useDouble = 0;
    double accD = 0.0;
    int sawDigit = 0;
    const uint64_t rU = (uint64_t)radix;
    const double rD = (double)radix;

    while (idx < n) {
        const uint8_t c = p[idx];
        int32_t d;
        if (c >= '0' && c <= '9') d = (int32_t)(c - '0');
        else if (c >= 'a' && c <= 'z') d = (int32_t)(c - 'a') + 10;
        else if (c >= 'A' && c <= 'Z') d = (int32_t)(c - 'A') + 10;
        else break;
        if (d >= radix) break;
        sawDigit = 1;
        if (!useDouble) {
            if (accU > (safeLimit - (uint64_t)d) / rU) {
                useDouble = 1;
                accD = (double)accU * rD + (double)d;
            } else {
                accU = accU * rU + (uint64_t)d;
            }
        } else {
            accD = accD * rD + (double)d;
        }
        idx++;
    }
    if (!sawDigit) return NAN;
    const double res = useDouble ? accD : (double)accU;
    return neg ? -res : res;
}

double ch_str_parse_float(const uint8_t *bytes, size_t len) {
    size_t start = 0u, end = 0u;
    ch_str_trim_bounds(bytes, len, 1, 0, &start, &end);
    if (start >= len) return NAN;

    const uint8_t *p = bytes + start;
    const size_t n = len - start;
    if (n >= 8u && memcmp(p, "Infinity", 8u) == 0) return INFINITY;
    if (n >= 9u && p[0] == '+' && memcmp(p + 1u, "Infinity", 8u) == 0) return INFINITY;
    if (n >= 9u && p[0] == '-' && memcmp(p + 1u, "Infinity", 8u) == 0) return -INFINITY;

    size_t i = 0u;
    if (p[i] == '+' || p[i] == '-') i++;
    int sawDigit = 0;
    while (i < n && p[i] >= '0' && p[i] <= '9') { sawDigit = 1; i++; }
    if (i < n && p[i] == '.') {
        i++;
        while (i < n && p[i] >= '0' && p[i] <= '9') { sawDigit = 1; i++; }
    }
    if (!sawDigit) return NAN;
    const size_t beforeExp = i;
    if (i < n && (p[i] == 'e' || p[i] == 'E')) {
        i++;
        if (i < n && (p[i] == '+' || p[i] == '-')) i++;
        int sawExpDigit = 0;
        while (i < n && p[i] >= '0' && p[i] <= '9') { sawExpDigit = 1; i++; }
        if (!sawExpDigit) i = beforeExp;
    }
    return ch_parse_validated_decimal(p, i);
}

int ch_codec_call_fast(ChVmState *vm, uint32_t subOp, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || argc == 0u || !ch_is_string(args[0])) return 0;
    const uint32_t soff = ch_as_ptr(args[0]);
    if (soff == 0u) return 0;
    uint8_t *const cage = vm->cageBase;
    ChCellHeader sh;
    memcpy(&sh, cage + soff, sizeof(sh));
    const uint8_t *src = NULL;
    const size_t srcLen = (size_t)sh.extra;
    if (sh.kind == CH_CELL_STRING_INLINE) {
        src = cage + soff + sizeof(ChStringInlineCell);
    } else if (sh.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ec;
        memcpy(&ec, cage + soff, sizeof(ec));
        if (ec.ptr == NULL && srcLen != 0u) return 0;
        src = ec.ptr;
    } else {
        return 0;
    }

    uint8_t stackBuf[512];
    uint8_t *heapBuf = NULL;
    const uint8_t *outPtr = NULL;
    size_t outLen = 0u;
    ChCodecStatus st;
    switch (subOp) {
    case CH_CODEC_OP_ENCODE_URI:
        st = ch_codec_uri_encode(src, srcLen, 1, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_ENCODE_URI_COMPONENT:
        st = ch_codec_uri_encode(src, srcLen, 0, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_DECODE_URI:
        st = ch_codec_uri_decode(src, srcLen, 1, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_DECODE_URI_COMPONENT:
        st = ch_codec_uri_decode(src, srcLen, 0, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_BTOA:
        st = ch_codec_btoa(src, srcLen, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_ATOB:
        st = ch_codec_atob(src, srcLen, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_ESCAPE:
        st = ch_codec_escape(src, srcLen, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    case CH_CODEC_OP_UNESCAPE:
        st = ch_codec_unescape(src, srcLen, stackBuf, sizeof(stackBuf), &heapBuf, &outPtr, &outLen);
        break;
    default:
        return 0;
    }

    if (st != CH_CODEC_OK) {
        free(heapBuf);
        return 0;
    }
    if (outLen == 0u && vm->regExpEmptyStrOff != 0u) {
        free(heapBuf);
        *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
        return 1;
    }
    if (outLen > (size_t)UINT32_MAX - sizeof(ChStringInlineCell) - 8u) {
        free(heapBuf);
        return 0;
    }
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + outLen + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) {
        free(heapBuf);
        return 0;
    }
    uint8_t asciiFlag = CH_FLAG_ASCII;
    if (subOp == CH_CODEC_OP_DECODE_URI || subOp == CH_CODEC_OP_DECODE_URI_COMPONENT ||
        subOp == CH_CODEC_OP_ATOB || subOp == CH_CODEC_OP_UNESCAPE) {
        uint8_t acc = 0u;
        for (size_t i = 0u; i < outLen; i++) acc |= outPtr[i];
        if ((acc & 0x80u) != 0u) asciiFlag = 0u;
    }
    vm->nurseryPtr = off + sz;
    ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | asciiFlag), 0u, (uint32_t)outLen }, 0u, 0u };
    memcpy(cage + off, &sc, sizeof(sc));
    if (outLen > 0u) memcpy(cage + off + sizeof(ChStringInlineCell), outPtr, outLen);
    free(heapBuf);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}
