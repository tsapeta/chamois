/*
 * Arbitrary-precision BigInt arithmetic, comparison, parsing, and formatting in C11.
 *
 * All cage cell reads/writes use memcpy (strict-aliasing & UBSan clean).
 * Results up to 512 bits (8 uint64_t limbs) stay inline on the stack with zero malloc.
 */
#ifndef CHAMOIS_BIGINT_H
#define CHAMOIS_BIGINT_H

#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CH_BIGINT_INLINE_LIMBS 8u
#define CH_BIGINT_MAX_LIMBS    16384u
#define CH_BIGINT_MAX_BITS     1000000u

typedef enum {
    CH_BI_OK = 0,
    CH_BI_ERR_TYPE = 1,
    CH_BI_ERR_DIV_ZERO = 2,
    CH_BI_ERR_RANGE = 3,
    CH_BI_ERR_SYNTAX = 4,
    CH_BI_ERR_OOM = 5
} ChBigIntStatus;

typedef struct {
    uint64_t *limbs;
    uint32_t count;
    uint32_t cap;
    uint8_t isNeg;
    uint8_t pad[7];
    uint64_t inlineLimbs[CH_BIGINT_INLINE_LIMBS];
} ChBigIntBuf;

static inline void ch_bigint_buf_init(ChBigIntBuf *b) {
    b->limbs = b->inlineLimbs;
    b->count = 0u;
    b->cap = CH_BIGINT_INLINE_LIMBS;
    b->isNeg = 0u;
}

void ch_bigint_buf_free(ChBigIntBuf *b);

/* Direct read/convert helpers on CH_CELL_BIGINT cells in the cage. */
int ch_bigint_is_cell(const uint8_t *cage, uint64_t val);
int ch_bigint_equals(const uint8_t *cage, uint64_t a, uint64_t b);
int ch_bigint_compare(const uint8_t *cage, uint64_t a, uint64_t b);
int ch_bigint_to_int64(const uint8_t *cage, uint64_t val, int64_t *out);
int ch_bigint_to_uint64(const uint8_t *cage, uint64_t val, uint64_t *out);
uint64_t ch_bigint_to_uint64_trunc(const uint8_t *cage, uint64_t val);
double ch_bigint_to_double(const uint8_t *cage, uint64_t val);
/* Compares a BigInt cell against a double. Returns 0 when d is NaN, else 1 with -1/0/1 in *outCmp. */
int ch_bigint_compare_double(const uint8_t *cage, uint64_t biVal, double d, int *outCmp);
int ch_bigint_equals_double(const uint8_t *cage, uint64_t biVal, double d);

/* Operations producing a normalized ChBigIntBuf (caller owns via ch_bigint_buf_free). */
ChBigIntStatus ch_bigint_unary_op_buf(const uint8_t *cage, uint32_t op, uint64_t val, ChBigIntBuf *out);
ChBigIntStatus ch_bigint_binary_op_buf(const uint8_t *cage, uint32_t op, uint64_t lhs, uint64_t rhs, ChBigIntBuf *out);
ChBigIntStatus ch_bigint_pow_buf(const uint8_t *cage, uint64_t base, uint64_t exp, ChBigIntBuf *out);
ChBigIntStatus ch_bigint_as_int_n_buf(const uint8_t *cage, uint64_t biVal, uint64_t bits, int isSigned, ChBigIntBuf *out);
ChBigIntStatus ch_bigint_from_double_buf(double d, ChBigIntBuf *out);
ChBigIntStatus ch_bigint_parse_bytes_buf(const uint8_t *bytes, size_t len, ChBigIntBuf *out);

/* Formats a BigInt cell into stackBuf (if it fits) or a malloc'd buffer in *outHeapBuf.
 * Returns pointer to formatted ASCII bytes (NOT NUL-terminated) with byte count in *outLen, or NULL on OOM. */
const char *ch_bigint_to_string(
    const uint8_t *cage,
    uint64_t biVal,
    int radix,
    char *stackBuf,
    size_t stackCap,
    char **outHeapBuf,
    size_t *outLen
);

/* Fast C interpreter path for BigInt unary, binary, and comparison opcodes.
 * Handles CH_OP_ADD/SUB/MUL/DIV/MOD/BIT_AND/BIT_OR/BIT_XOR/SHL/SHR/NEG/BIT_NOT/INC_REG/DEC_REG/LT/LE/GT/GE
 * directly in the nursery (with vm->allocFlags) when operands are CH_CELL_BIGINT and no GC/exception is needed.
 * Returns 1 with result in *outVal on success, or 0 to fall back to Swift. */
int ch_bigint_op_fast(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);

/* Fast C interpreter path for BigInt(str) / __ch_bigint(str) / BigInt.prototype.toString(radix). */
int ch_bigint_parse_fast(ChVmState *vm, const uint8_t *bytes, size_t len, uint64_t *outVal);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_BIGINT_H */
