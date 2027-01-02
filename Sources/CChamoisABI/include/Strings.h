#ifndef CHAMOIS_STRINGS_H
#define CHAMOIS_STRINGS_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    CH_STR_MATCH_INDEX_OF = 0,
    CH_STR_MATCH_LAST_INDEX_OF = 1,
    CH_STR_MATCH_INCLUDES = 2,
    CH_STR_MATCH_STARTS_WITH = 3,
    CH_STR_MATCH_ENDS_WITH = 4
} ChStrMatchMode;

/* Returns 1 if `wtf8[0..byteLen)` contains no lone surrogates (ECMA-262 isWellFormed), 0 otherwise. */
int ch_str_is_well_formed(const uint8_t *wtf8, size_t byteLen);

/* Copies `wtf8[0..byteLen)` into `dst`, replacing any 3-byte lone surrogate with UTF-8 U+FFFD (EF BF BD).
 * Output length is always identical to `byteLen`. */
void ch_str_to_well_formed(const uint8_t *wtf8, size_t byteLen, uint8_t *dst);

/* Returns the code point at UTF-16 index `utf16Idx`, or -1 if out of bounds. */
int32_t ch_str_code_point_at_wtf8(const uint8_t *wtf8, size_t byteLen, uint32_t utf16Idx);

/* Encodes validated code points `cps[0..count)` (each <= 0x10FFFF) into canonical WTF-8
 * (merging adjacent high+low surrogate arguments into 4-byte UTF-8).
 * Returns 1 on success, 0 on OOM. */
int ch_str_from_code_points_wtf8(
    const uint32_t *cps,
    size_t count,
    uint8_t *stackBuf,
    size_t stackCap,
    uint8_t **outHeapBuf,
    const uint8_t **outPtr,
    size_t *outLen,
    int *outIsAscii
);

/* Slices `wtf8[0..byteLen)` on UTF-16 code unit range [utf16Start, utf16End) (0 <= start < end).
 * When slice boundaries do not split a 4-byte astral sequence, `*outPtr` points directly into `wtf8`
 * with zero copying. Otherwise writes boundary-adjusted WTF-8 into `stackBuf` or `*outHeapBuf`.
 * Returns 1 on success, 0 on OOM. */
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
);

/* UTF-16-indexed search/match over WTF-8 strings (indexOf, lastIndexOf, includes, startsWith, endsWith).
 * Uses direct WTF-8 byte search when `needle` has no lone surrogates, with exact UTF-16 fallback otherwise.
 * For INDEX_OF / LAST_INDEX_OF: returns UTF-16 index >= 0 or -1.
 * For INCLUDES / STARTS_WITH / ENDS_WITH: returns 1 or 0. */
int64_t ch_str_match_wtf8(
    const uint8_t *hay,
    size_t hayByteLen,
    uint32_t hayUtf16Len,
    const uint8_t *needle,
    size_t needleByteLen,
    uint32_t needleUtf16Len,
    uint32_t posUtf16,
    int mode
);

/* Pads `src` (with UTF-16 length `srcUtf16Len`) with `fill` (UTF-16 length `fillUtf16Len`, > 0) to
 * `targetUtf16Len` (> srcUtf16Len) on start (`isStart != 0`) or end (`isStart == 0`) in canonical WTF-8.
 * Returns 1 on success, 0 on OOM. */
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
);

/* Interpreter / AOT fast paths for non-ASCII & ES2024 string builtins (Strings.c). */
int ch_str_call_is_well_formed_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out);
int ch_str_call_to_well_formed_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out);
int ch_str_call_code_point_at_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_from_code_point_fast(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_slice_non_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_match_non_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_repeat_non_ascii(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_pad_non_ascii(ChVmState *vm, int isStart, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_str_call_replace_all_non_ascii(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_STRINGS_H */
