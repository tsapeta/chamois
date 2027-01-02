#ifndef CHAMOIS_TYPED_ARRAYS_H
#define CHAMOIS_TYPED_ARRAYS_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Element read/write/bounds helpers for numeric TypedArrays (shared with Swift). */
double ch_ta_read_elem_num(const uint8_t *base, uint16_t kind, size_t idx);
void ch_ta_write_elem_num(uint8_t *base, uint16_t kind, size_t idx, double val);
int ch_ta_is_oob(const uint8_t *cage, uint32_t taOff);

/* Fill elements [start, end) of a numeric TypedArray backing buffer with `val`. */
void ch_ta_fill_numeric(uint8_t *base, uint16_t kind, size_t start, size_t end, double val);

/* Fill elements [start, end) of a BigInt64 / BigUint64 TypedArray backing buffer with raw 64-bit bits. */
void ch_ta_fill_i64(uint8_t *base, uint16_t kind, size_t start, size_t end, uint64_t bits);

/* Reverse `len` elements in place. */
void ch_ta_reverse(uint8_t *base, uint16_t kind, size_t len);

/* Copy `len` elements from `src` to `dst` in reversed order (non-overlapping). */
void ch_ta_copy_reversed(uint8_t *dst, const uint8_t *src, uint16_t kind, size_t len);

/* Copy `len` elements from `src` (srcKind) to `dst` (dstKind), converting element types.
 * Both kinds must be either numeric or both BigInt. Handles overlapping buffers when `mayOverlap != 0`.
 * Returns 1 on success, 0 on OOM for temporary overlap copy. */
int ch_ta_convert_copy(
    uint8_t *dst,
    uint16_t dstKind,
    const uint8_t *src,
    uint16_t srcKind,
    size_t len,
    int mayOverlap
);

/* Sort `len` elements in place using ECMA-262 default TypedArray numeric order
 * (ascending; for Float32/Float64: -0 before +0 and NaN last). Works for all 11 kinds. */
void ch_ta_sort_default(uint8_t *base, uint16_t kind, size_t len);

/* Search a numeric TypedArray for `searchVal` (JSValue bits).
 * backwards == 0: scan [from ..< len) forward; backwards != 0: scan [from down to 0].
 * isIncludes != 0: SameValueZero (NaN matches NaN); isIncludes == 0: Strict Equality (===).
 * Returns index >= 0 on match, or -1 if not found. */
int64_t ch_ta_search_numeric(
    const uint8_t *base,
    uint16_t kind,
    size_t len,
    size_t from,
    int backwards,
    int isIncludes,
    uint64_t searchVal
);

/* Search a BigInt64 / BigUint64 TypedArray for a BigInt JSValue `searchVal`.
 * Returns index >= 0 on match, or -1 if not found. */
int64_t ch_ta_search_bigint(
    const uint8_t *cage,
    const uint8_t *base,
    uint16_t kind,
    size_t len,
    size_t from,
    int backwards,
    uint64_t searchVal
);

/* Format `len` TypedArray elements joined by `sep` (`sepLen` bytes) into `stackBuf` or malloc'd `*outHeapBuf`.
 * Returns 1 on success, 0 on OOM. */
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
);

/* Interpreter/AOT fast-path dispatcher for CH_NATIVE_FAST_TA_* and CH_NATIVE_FAST_AB_IS_VIEW.
 * Returns 1 if handled with `*out` populated, 0 to fall back to Swift. */
int ch_ta_call_fast(
    ChVmState *vm,
    uint32_t kind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
);

/* ---- DataView Element Access (all 11 kinds including Float16, BigInt64, BigUint64) ---- */

typedef enum {
    CH_DV_U8 = 0,
    CH_DV_I8 = 1,
    CH_DV_I16 = 2,
    CH_DV_U16 = 3,
    CH_DV_I32 = 4,
    CH_DV_U32 = 5,
    CH_DV_F16 = 6,
    CH_DV_F32 = 7,
    CH_DV_F64 = 8,
    CH_DV_BI64 = 9,
    CH_DV_BU64 = 10
} ChDataViewKind;

uint32_t ch_dv_kind_width(uint8_t kind);
double ch_dv_read_num(const uint8_t *p, uint8_t kind, int littleEndian);
uint64_t ch_dv_read_u64(const uint8_t *p, int littleEndian);
void ch_dv_write_num(uint8_t *p, uint8_t kind, double val, int littleEndian);
void ch_dv_write_u64(uint8_t *p, uint64_t bits, int littleEndian);

/* Interpreter/AOT fast-path dispatcher for all 22 CH_NATIVE_FAST_DV_{GET,SET}_* operations. */
int ch_dv_call_fast(
    ChVmState *vm,
    uint32_t fastKind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_TYPED_ARRAYS_H */
