/*
 * Pure C11 ECMA-262 Number formatting (toFixed, toExponential, toPrecision),
 * IEEE-754 binary16 (Float16) conversion, Math unary dispatcher, and exact
 * 2176-bit Kulisch Math.sumPrecise accumulator (Numbers.h / Numbers.c).
 */
#ifndef CHAMOIS_NUMBERS_H
#define CHAMOIS_NUMBERS_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---- IEEE-754 binary16 (Float16) ---- */

/* Exact IEEE-754 round-to-nearest-ties-to-even from binary64 to binary16 (canonical NaN 0x7E00). */
uint16_t ch_f64_to_f16_bits(double x);

/* Exact conversion from IEEE-754 binary16 bits to binary64 (canonical NaN). */
double ch_f16_bits_to_f64(uint16_t bits);

/* ---- Number.prototype Formatting ---- */

/* Formats n.toFixed(digits) for digits in 0..100 into out (cap >= 256). Returns byte length. */
uint32_t ch_number_to_fixed(double n, int32_t digits, char *out, size_t cap);

/* Formats n.toExponential(digits) (hasDigits == 0 uses shortest digits; else digits in 0..100).
 * cap >= 160. Returns byte length. */
uint32_t ch_number_to_exponential(double n, int32_t digits, int32_t hasDigits, char *out, size_t cap);

/* Formats n.toPrecision(prec) for prec in 1..100 into out (cap >= 160). Returns byte length. */
uint32_t ch_number_to_precision(double n, int32_t prec, char *out, size_t cap);

/* Interpreter/AOT fast paths for Number.prototype.{toFixed,toExponential,toPrecision}. */
int ch_number_to_fixed_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_number_to_exponential_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
int ch_number_to_precision_fast(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);

/* ---- Math Unary Operations ---- */

typedef enum {
    CH_MATH_OP_ABS = 0,
    CH_MATH_OP_ACOS = 1,
    CH_MATH_OP_ACOSH = 2,
    CH_MATH_OP_ASIN = 3,
    CH_MATH_OP_ASINH = 4,
    CH_MATH_OP_ATAN = 5,
    CH_MATH_OP_ATANH = 6,
    CH_MATH_OP_CBRT = 7,
    CH_MATH_OP_CEIL = 8,
    CH_MATH_OP_CLZ32 = 9,
    CH_MATH_OP_COS = 10,
    CH_MATH_OP_COSH = 11,
    CH_MATH_OP_EXP = 12,
    CH_MATH_OP_EXPM1 = 13,
    CH_MATH_OP_FLOOR = 14,
    CH_MATH_OP_FROUND = 15,
    CH_MATH_OP_F16ROUND = 16,
    CH_MATH_OP_LOG = 17,
    CH_MATH_OP_LOG1P = 18,
    CH_MATH_OP_LOG10 = 19,
    CH_MATH_OP_LOG2 = 20,
    CH_MATH_OP_ROUND = 21,
    CH_MATH_OP_SIGN = 22,
    CH_MATH_OP_SIN = 23,
    CH_MATH_OP_SINH = 24,
    CH_MATH_OP_SQRT = 25,
    CH_MATH_OP_TAN = 26,
    CH_MATH_OP_TANH = 27,
    CH_MATH_OP_TRUNC = 28,
    CH_MATH_OP_HYPOT = 29
} ChMathUnaryOp;

double ch_math_unary(int32_t op, double x);
double ch_math_hypot_arr(const double *vals, size_t count);
int ch_math_call_fast(uint32_t op, const uint64_t *args, uint32_t argc, uint64_t *out);

/* ---- Math.sumPrecise Exact 2176-bit Kulisch Superaccumulator ---- */

typedef struct {
    int32_t state; /* 0 = -0.0, 1 = finite, 2 = +inf, 3 = -inf, 4 = NaN */
    uint32_t pad;
    uint64_t pos[34];
    uint64_t neg[34];
} ChSumPreciseState;

void ch_sum_precise_init(ChSumPreciseState *s);
void ch_sum_precise_add(ChSumPreciseState *s, double n);
double ch_sum_precise_finish(const ChSumPreciseState *s);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_NUMBERS_H */
