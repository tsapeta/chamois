/*
 * Pure C11 codecs and string-to-number / whitespace helpers:
 *   - ES2025 Uint8Array Base64 & Hex encode/decode
 *   - HTML forgiving btoa / atob
 *   - ECMA-262 encodeURI / encodeURIComponent / decodeURI / decodeURIComponent
 *   - Annex B escape / unescape
 *   - ECMA-262 JS whitespace trim bounds, StringToNumber, parseInt, parseFloat
 */
#ifndef CHAMOIS_CODECS_H
#define CHAMOIS_CODECS_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    CH_CODEC_OK = 0,
    CH_CODEC_ERR_SYNTAX = 1,
    CH_CODEC_ERR_INVALID_CHAR = 2,
    CH_CODEC_ERR_URI = 3,
    CH_CODEC_ERR_OOM = 4,
    CH_CODEC_ERR_ODD_HEX = 5
} ChCodecStatus;

typedef enum {
    CH_B64_LOOSE = 0,
    CH_B64_STRICT = 1,
    CH_B64_STOP_BEFORE_PARTIAL = 2
} ChBase64Handling;

/* ---- ES2025 Uint8Array Base64 & Hex ---- */

/* Encodes src[0..len) into dst (must have capacity >= ((len + 2) / 3) * 4). Returns bytes written. */
size_t ch_codec_base64_encode(const uint8_t *src, size_t len, int isUrl, int omitPadding, uint8_t *dst);

/* Decodes WTF-8 input directly into outBytes[0..maxOutBytes).
 * Sets *outReadUnits (UTF-16 code units consumed) and *outWrittenBytes. */
ChCodecStatus ch_codec_base64_decode(
    const uint8_t *wtf8,
    size_t wtf8Len,
    int isUrl,
    int handling,
    uint8_t *outBytes,
    size_t maxOutBytes,
    size_t *outReadUnits,
    size_t *outWrittenBytes
);

/* Encodes src[0..len) to lowercase ASCII hex into dst (must have capacity >= len * 2). */
size_t ch_codec_hex_encode(const uint8_t *src, size_t len, uint8_t *dst);

/* Decodes WTF-8 hex string (with known utf16Len) into outBytes[0..maxOutBytes).
 * Returns CH_CODEC_ERR_ODD_HEX if utf16Len is odd. */
ChCodecStatus ch_codec_hex_decode(
    const uint8_t *wtf8,
    size_t wtf8Len,
    size_t utf16Len,
    uint8_t *outBytes,
    size_t maxOutBytes,
    size_t *outReadUnits,
    size_t *outWrittenBytes
);

/* ---- HTML btoa / atob, ECMA-262 URI, Annex B escape / unescape ---- */
/* All functions below write to stackBuf if the result fits, or malloc *outHeapBuf (caller frees *outHeapBuf if non-NULL). */

ChCodecStatus ch_codec_btoa(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

ChCodecStatus ch_codec_atob(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

ChCodecStatus ch_codec_uri_encode(
    const uint8_t *wtf8, size_t wtf8Len, int keepReserved,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

ChCodecStatus ch_codec_uri_decode(
    const uint8_t *wtf8, size_t wtf8Len, int preserveReserved,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

ChCodecStatus ch_codec_escape(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

ChCodecStatus ch_codec_unescape(
    const uint8_t *wtf8, size_t wtf8Len,
    uint8_t *stackBuf, size_t stackCap,
    uint8_t **outHeapBuf, const uint8_t **outPtr, size_t *outLen
);

/* ---- ECMA-262 Whitespace Trim, StringToNumber, parseInt, parseFloat ---- */

/* Finds trimmed byte range [outStart, outEnd) using full ECMA-262 WhiteSpace + LineTerminator on WTF-8. */
void ch_str_trim_bounds(
    const uint8_t *bytes, size_t len, int trimStart, int trimEnd,
    size_t *outStart, size_t *outEnd
);

/* Full ECMA-262 StringToNumber on WTF-8 bytes (handles Unicode whitespace, 0x/0b/0o, Infinity, decimals). */
double ch_str_to_number(const uint8_t *bytes, size_t len);

/* Full ECMA-262 parseInt on WTF-8 bytes with int32 radix (0 means auto 10/16). */
double ch_str_parse_int(const uint8_t *bytes, size_t len, int32_t radix);

/* Full ECMA-262 parseFloat on WTF-8 bytes. */
double ch_str_parse_float(const uint8_t *bytes, size_t len);

/* Interpreter/AOT fast-path sub-ops for CH_NATIVE_FAST_CODEC. */
typedef enum {
    CH_CODEC_OP_ENCODE_URI = 0,
    CH_CODEC_OP_ENCODE_URI_COMPONENT = 1,
    CH_CODEC_OP_DECODE_URI = 2,
    CH_CODEC_OP_DECODE_URI_COMPONENT = 3,
    CH_CODEC_OP_BTOA = 4,
    CH_CODEC_OP_ATOB = 5,
    CH_CODEC_OP_ESCAPE = 6,
    CH_CODEC_OP_UNESCAPE = 7
} ChCodecFastOp;

int ch_codec_call_fast(ChVmState *vm, uint32_t subOp, const uint64_t *args, uint32_t argc, uint64_t *out);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_CODECS_H */
