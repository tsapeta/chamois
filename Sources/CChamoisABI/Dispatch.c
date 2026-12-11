/*
 * Chamois Bytecode Interpreter (Dispatch.c)
 *
 * Handwritten single-source C dispatch kernel:
 *   - Clang arm64/x86_64: preserve_none + musttail threaded dispatch (zero-frame leaf
 *     fast paths keep vm, fp, fm, ip, regs, ics, consts, cage, outRet, table, w pinned
 *     in registers with cold slow paths split out via tail branches)
 *   - Portable fallback: computed-goto threaded dispatch
 *   - In-loop JS -> JS calls on a single contiguous register stack
 *   - Transparent mixed-mode dispatch into C11 AOT functions (FuncMeta.aotFn)
 *   - Razor-thin PIC hit paths (monomorphic inline, polymorphic leaf fallback)
 */

#include "include/DispatchABI.h"

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#endif

uint32_t ch_string_utf16_len(uint8_t *cage, uint32_t strOff) {
    ChCellHeader hdr;
    memcpy(&hdr, cage + strOff, sizeof(hdr));
    uint32_t byteLen = hdr.extra;
    if (byteLen == 0 || (hdr.flags & CH_FLAG_ASCII)) {
        return byteLen;
    }
    const uint8_t *bytes = NULL;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        uint32_t cached = 0;
        memcpy(&cached, cage + strOff + offsetof(ChStringInlineCell, pad), sizeof(cached));
        if (cached != 0) return cached;
        bytes = cage + strOff + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + strOff, sizeof(ext));
        bytes = ext.ptr;
    } else {
        return 0;
    }
    if (!bytes) return 0;

    uint32_t i = 0;
    uint32_t cont = 0;
    uint32_t four = 0;
#if defined(__aarch64__) || defined(_M_ARM64)
    const int8x16_t vCont = vdupq_n_s8(-64);
    const uint8x16_t vFour = vdupq_n_u8(0xF0u);
    while (i + 256u <= byteLen) {
        uint8x16_t cAcc = vdupq_n_u8(0);
        uint8x16_t fAcc = vdupq_n_u8(0);
        for (int k = 0; k < 16; k++, i += 16u) {
            uint8x16_t v = vld1q_u8(bytes + i);
            cAcc = vsubq_u8(cAcc, vcltq_s8(vreinterpretq_s8_u8(v), vCont));
            fAcc = vsubq_u8(fAcc, vcgeq_u8(v, vFour));
        }
        cont += (uint32_t)vaddlvq_u8(cAcc);
        four += (uint32_t)vaddlvq_u8(fAcc);
    }
    while (i + 16u <= byteLen) {
        uint8x16_t v = vld1q_u8(bytes + i);
        cont += (uint32_t)vaddlvq_u8(vshrq_n_u8(vcltq_s8(vreinterpretq_s8_u8(v), vCont), 7));
        four += (uint32_t)vaddlvq_u8(vshrq_n_u8(vcgeq_u8(v, vFour), 7));
        i += 16u;
    }
#endif
    while (i < byteLen) {
        uint8_t b = bytes[i++];
        if ((int8_t)b < -64) cont++;
        else if (b >= 0xF0u) four++;
    }
    uint32_t utf16Len = byteLen - cont + four;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        memcpy(cage + strOff + offsetof(ChStringInlineCell, pad), &utf16Len, sizeof(utf16Len));
    }
    return utf16Len;
}

#define OP_OF(w)   ((uint8_t)((w) & 0xffu))
#define A_OF(w)    ((uint8_t)(((w) >> 8) & 0xffu))
#define B_OF(w)    ((uint8_t)(((w) >> 16) & 0xffu))
#define C_OF(w)    ((uint8_t)(((w) >> 24) & 0xffu))
#define BX_OF(w)   ((uint16_t)((w) >> 16))
#define SBX_OF(w)  ((int16_t)((uint16_t)((w) >> 16)))

static inline void ch_sync_before_slow(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip) {
    vm->fp = fp;
    vm->curIp = ip;
}

#if CH_HAVE_TAIL_DISPATCH

/* =========================================================================
 * Tail-Call Threaded Dispatch (Clang preserve_none + musttail)
 * ========================================================================= */

typedef struct ChOpTable ChOpTable;

#define CH_OP_PARAMS \
    ChVmState *vm, ChCallFrame *fp, ChFuncMeta *fm, const uint32_t *ip, \
    uint64_t *regs, ChPic4 *ics, const double *consts, uint8_t *cage, \
    uint64_t *outRet, const ChOpTable *table, uint32_t w

#define CH_OP_ARGS \
    vm, fp, fm, ip, regs, ics, consts, cage, outRet, table, w

typedef CH_PRESERVE_NONE int32_t (*ChOpFn)(CH_OP_PARAMS);

struct ChOpTable {
    ChOpFn fns[CH_OP_COUNT];
};

#define CH_NEXT() do { \
    w = *ip++; \
    CH_MUSTTAIL return table->fns[OP_OF(w)](CH_OP_ARGS); \
} while (0)

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_unwind_throw(CH_OP_PARAMS);

#define CH_HANDLE_STATUS(st) do { \
    int32_t _st = (st); \
    if (__builtin_expect(_st != CH_DISPATCH_OK, 0)) { \
        if (_st == CH_DISPATCH_THROW) { \
            CH_MUSTTAIL return op_unwind_throw(CH_OP_ARGS); \
        } \
        return _st; \
    } \
} while (0)

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_unwind_throw(CH_OP_PARAMS) {
    while (1) {
        if (fp->tryDepth > 0) {
            if (__builtin_expect(vm->hasFuelLimit != 0, 0)) {
                vm->fuelSpent++;
                if (--vm->fuelBudgetLeft <= 0) {
                    vm->fp = fp;
                    vm->curIp = ip;
                    return CH_DISPATCH_BUDGET;
                }
            }
            ChTryHandler h = fp->tryStack[--fp->tryDepth];
            regs[h.excReg] = vm->exception;
            ip = fm->code + h.catchPc;
            CH_NEXT();
        }
        if (fp == vm->entryFp) {
            return CH_DISPATCH_THROW;
        }
        ip = fp->savedIp;
        regs = fp->savedRegs;
        ics = fp->savedIcs;
        fp--;
        vm->fp = fp;
        fm = &vm->funcs[fp->fnId];
        consts = fm->consts;
    }
}

/* --- Basic loads & moves (100% leaf) --- */

static CH_PRESERVE_NONE int32_t op_nop(CH_OP_PARAMS) {
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_const(CH_OP_PARAMS) {
    regs[A_OF(w)] = ch_f64_to_u64(consts[BX_OF(w)]);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_int(CH_OP_PARAMS) {
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)SBX_OF(w));
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_imm(CH_OP_PARAMS) {
    static const uint64_t immTable[5] = {
        CH_ETAG_UNDEFINED,
        CH_ETAG_NULL,
        CH_ETAG_FALSE,
        CH_ETAG_TRUE,
        CH_ETAG_EMPTY,
    };
    uint8_t k = B_OF(w);
    regs[A_OF(w)] = (k < 5u) ? immTable[k] : CH_ETAG_UNDEFINED;
    CH_NEXT();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_load_str_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_load_str(vm, BX_OF(w), &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_str(CH_OP_PARAMS) {
    uint16_t idx = BX_OF(w);
    if (__builtin_expect(fm->strPool != NULL && idx < fm->numStrings, 1)) {
        regs[A_OF(w)] = fm->strPool[idx];
        CH_NEXT();
    }
    CH_MUSTTAIL return op_load_str_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_move(CH_OP_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    CH_NEXT();
}

/* --- Arithmetic & unary ops --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_add_slow(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_concat_str_fast(vm, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_add(vm, lb, rb, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_add(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) + ch_u64_to_f64(rb));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_add_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_arith_slow(CH_OP_PARAMS) {
    uint8_t op = OP_OF(w);
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_HANDLE_STATUS(ch_slow_binary_op(vm, op, lb, rb, &out));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    double l, r;
    CH_HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    CH_HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    double res;
    if (op == CH_OP_SUB) res = l - r;
    else if (op == CH_OP_MUL) res = l * r;
    else if (op == CH_OP_DIV) res = l / r;
    else res = fmod(l, r);
    regs[A_OF(w)] = ch_f64_to_u64(res);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_sub(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) - ch_u64_to_f64(rb));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_arith_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_mul(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) * ch_u64_to_f64(rb));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_arith_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_div(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) / ch_u64_to_f64(rb));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_arith_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_mod(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(fmod(ch_u64_to_f64(lb), ch_u64_to_f64(rb)));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_arith_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_neg_slow(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    double l;
    CH_HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = ch_f64_to_u64(-l);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_neg(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(-ch_u64_to_f64(lb));
        CH_NEXT();
    }
    CH_MUSTTAIL return op_neg_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_not(CH_OP_PARAMS) {
    regs[A_OF(w)] = ch_inline_truthy_cage(cage, regs[B_OF(w)]) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    CH_NEXT();
}

/* --- Bitwise ops (100% leaf for in-range numbers) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_bitwise_slow(CH_OP_PARAMS) {
    uint8_t op = OP_OF(w);
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (ch_is_number(lb) && ch_is_number(rb)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            CH_HANDLE_STATUS(ch_slow_binary_op(vm, op, lb, rb, &out));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            regs[A_OF(w)] = out;
            CH_NEXT();
        }
        CH_HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        CH_HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
    }
    if (op == CH_OP_BIT_AND) {
        regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) & ch_f64_to_i32(r)));
    } else if (op == CH_OP_BIT_OR) {
        regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) | ch_f64_to_i32(r)));
    } else if (op == CH_OP_BIT_XOR) {
        regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) ^ ch_f64_to_i32(r)));
    } else if (op == CH_OP_SHL) {
        uint32_t sh = ch_f64_to_u32(r) & 31u;
        regs[A_OF(w)] = ch_f64_to_u64((double)(int32_t)((uint32_t)ch_f64_to_i32(l) << sh));
    } else if (op == CH_OP_SHR) {
        uint32_t sh = ch_f64_to_u32(r) & 31u;
        regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) >> sh));
    } else {
        uint32_t sh = ch_f64_to_u32(r) & 31u;
        regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_u32(l) >> sh));
    }
    CH_NEXT();
}

static inline int ch_in_i32_range(double d) {
    return d >= -2147483648.0 && d <= 2147483647.0;
}

static CH_PRESERVE_NONE int32_t op_bit_and(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((int32_t)l & (int32_t)r));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_bit_or(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((int32_t)l | (int32_t)r));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_bit_xor(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((int32_t)l ^ (int32_t)r));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_shl(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            uint32_t sh = (uint32_t)(int32_t)r & 31u;
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(int32_t)((uint32_t)(int32_t)l << sh));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_shr(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            uint32_t sh = (uint32_t)(int32_t)r & 31u;
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((int32_t)l >> sh));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_ushr(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if (__builtin_expect(ch_in_i32_range(l) && ch_in_i32_range(r), 1)) {
            uint32_t sh = (uint32_t)(int32_t)r & 31u;
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((uint32_t)(int32_t)l >> sh));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bitwise_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_bit_not_slow(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    if (ch_is_number(lb)) {
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(lb))));
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (ch_may_be_bigint(lb)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    double ln;
    CH_HANDLE_STATUS(ch_slow_to_number(vm, lb, &ln));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln)));
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_bit_not(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        double d = ch_u64_to_f64(lb);
        if (__builtin_expect(ch_in_i32_range(d), 1)) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~(int32_t)d));
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_bit_not_slow(CH_OP_ARGS);
}

/* --- Comparisons --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_cmp_slow(CH_OP_PARAMS) {
    uint8_t op = OP_OF(w);
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    ch_sync_before_slow(vm, fp, ip);
    if (op == CH_OP_LT) {
        int32_t cr = ch_slow_compare_lt(vm, lb, rb);
        if (__builtin_expect(cr < 0, 0)) { CH_HANDLE_STATUS(CH_DISPATCH_THROW); }
        cage = vm->cageBase; fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    } else if (op == CH_OP_LE) {
        int32_t cr = ch_slow_compare_le(vm, lb, rb);
        if (__builtin_expect(cr < 0, 0)) { CH_HANDLE_STATUS(CH_DISPATCH_THROW); }
        cage = vm->cageBase; fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    } else if (op == CH_OP_GT || op == CH_OP_GE) {
        uint64_t out = CH_ETAG_FALSE;
        CH_HANDLE_STATUS(ch_slow_binary_op(vm, op, lb, rb, &out));
        cage = vm->cageBase; fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = out;
    } else {
        int32_t cr = ch_slow_abstract_eq(vm, lb, rb);
        if (__builtin_expect(cr < 0, 0)) { CH_HANDLE_STATUS(CH_DISPATCH_THROW); }
        cage = vm->cageBase; fm = &vm->funcs[fp->fnId];
        if (op == CH_OP_EQ) regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        else regs[A_OF(w)] = cr ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    }
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_lt(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) < ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_le(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) <= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_gt(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) > ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_ge(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) >= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_eq(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_neq(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_cmp_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_strict_eq_slow(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    int eq = 0;
    if (ch_is_string(lb) && ch_is_string(rb)) {
        eq = ch_str_eq_fast(cage, lb, rb);
    } else if (ch_is_cell(lb) && ch_is_cell(rb)) {
        eq = ch_bigint_eq_fast(cage, lb, rb);
    }
    if (OP_OF(w) == CH_OP_STRICT_EQ) {
        regs[A_OF(w)] = eq ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    } else {
        regs[A_OF(w)] = eq ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    }
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_strict_eq(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_TRUE;
        CH_NEXT();
    }
    if (__builtin_expect((ch_is_string(lb) && ch_is_string(rb)) || (ch_is_cell(lb) && ch_is_cell(rb)), 0)) {
        CH_MUSTTAIL return op_strict_eq_slow(CH_OP_ARGS);
    }
    regs[A_OF(w)] = CH_ETAG_FALSE;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_strict_neq(CH_OP_PARAMS) {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_NEXT();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_FALSE;
        CH_NEXT();
    }
    if (__builtin_expect((ch_is_string(lb) && ch_is_string(rb)) || (ch_is_cell(lb) && ch_is_cell(rb)), 0)) {
        CH_MUSTTAIL return op_strict_eq_slow(CH_OP_ARGS);
    }
    regs[A_OF(w)] = CH_ETAG_TRUE;
    CH_NEXT();
}

/* --- Control flow (100% leaf) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_jmp_fuel_slow(CH_OP_PARAMS) {
    vm->fuelSpent++;
    if (--vm->fuelBudgetLeft <= 0) {
        return CH_DISPATCH_BUDGET;
    }
    ip += SBX_OF(w);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_jmp(CH_OP_PARAMS) {
    int16_t off = SBX_OF(w);
    if (__builtin_expect(off < 0 && vm->hasFuelLimit != 0, 0)) {
        CH_MUSTTAIL return op_jmp_fuel_slow(CH_OP_ARGS);
    }
    ip += off;
    CH_NEXT();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_jmp_truthy_slow(CH_OP_PARAMS) {
    int truthy = ch_inline_truthy_cage(cage, regs[A_OF(w)]);
    int take = (OP_OF(w) == CH_OP_JMP_TRUE) ? truthy : !truthy;
    if (take) {
        int16_t off = SBX_OF(w);
        if (__builtin_expect(off < 0 && vm->hasFuelLimit != 0, 0)) {
            CH_MUSTTAIL return op_jmp_fuel_slow(CH_OP_ARGS);
        }
        ip += off;
    }
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_jmp_false(CH_OP_PARAMS) {
    uint64_t diff = regs[A_OF(w)] ^ CH_ETAG_FALSE; /* 0 = false, 1 = true, >=2 = non-bool */
    if (__builtin_expect(diff <= 1u, 1)) {
        if (diff == 0u) {
            int16_t off = SBX_OF(w);
            if (__builtin_expect(off < 0 && vm->hasFuelLimit != 0, 0)) {
                CH_MUSTTAIL return op_jmp_fuel_slow(CH_OP_ARGS);
            }
            ip += off;
        }
        CH_NEXT();
    }
    CH_MUSTTAIL return op_jmp_truthy_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_jmp_true(CH_OP_PARAMS) {
    uint64_t diff = regs[A_OF(w)] ^ CH_ETAG_TRUE; /* 0 = true, 1 = false, >=2 = non-bool */
    if (__builtin_expect(diff <= 1u, 1)) {
        if (diff == 0u) {
            int16_t off = SBX_OF(w);
            if (__builtin_expect(off < 0 && vm->hasFuelLimit != 0, 0)) {
                CH_MUSTTAIL return op_jmp_fuel_slow(CH_OP_ARGS);
            }
            ip += off;
        }
        CH_NEXT();
    }
    CH_MUSTTAIL return op_jmp_truthy_slow(CH_OP_ARGS);
}

/* --- Allocations (100% leaf fast bump) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_new_object_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_new_object(vm, B_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_new_object(CH_OP_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_object_fast(vm, B_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_new_object_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_new_array_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_new_array(vm, B_OF(w), C_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_new_array(CH_OP_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_array_fast(vm, B_OF(w), C_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_new_array_slow(CH_OP_ARGS);
}

/* --- Property access (monomorphic leaf + polymorphic leaf + cold miss) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_get_prop_miss(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[B_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId);
    if (hit == 1) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        CH_HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, obj, NULL, 0, &out));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    /* Direct C-to-C++ JSI HostObject get fast path */
    if (ch_is_object(obj) && vm->jsiHostObjGetFast != NULL) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                    ch_sync_before_slow(vm, fp, ip);
                    CH_HANDLE_STATUS(vm->jsiHostObjGetFast(vm, ctx, globalAtom, &out));
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    if (out == CH_ETAG_UNDEFINED) {
                        uint64_t curObj = regs[B_OF(w)];
                        if (ch_is_object(curObj)) {
                            ChJsiHostObjectCell hoc;
                            memcpy(&hoc, cage + ch_as_ptr(curObj), sizeof(hoc));
                            if (hoc.proto != 0) {
                                CH_HANDLE_STATUS(ch_slow_get_proto_prop(vm, curObj, hoc.proto, atomId, &out));
                                cage = vm->cageBase;
                                fm = &vm->funcs[fp->fnId];
                            }
                        }
                    }
                    regs[A_OF(w)] = out;
                    CH_NEXT();
                }
            }
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_get_prop(vm, obj, atomId, ic, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t op_get_prop_poly(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                uint32_t shapeId = hdr.extra;
                uint32_t epoch = vm->picEpoch;
                const ChPic4 *ic = &ics[icIdx];
                for (int i = 0; i < 4; i++) {
                    uint32_t ke = ic->entries[i].kindEpoch;
                    uint32_t kind = ke & 0xffu;
                    if (kind == CH_PIC_EMPTY) break;
                    if (ic->entries[i].shapeId == shapeId && (ke >> 8) == epoch) {
                        uint32_t slot = ic->entries[i].slot;
                        if (kind == CH_PIC_OWN_INLINE) {
                            uint32_t sv;
                            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                            regs[A_OF(w)] = ch_unpack_sv(cage, sv);
                            CH_NEXT();
                        } else if (kind == CH_PIC_OWN_OVERFLOW) {
                            uint32_t ovfOff;
                            memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
                            if (ovfOff != 0) {
                                uint32_t sv;
                                memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
                                regs[A_OF(w)] = ch_unpack_sv(cage, sv);
                                CH_NEXT();
                            }
                        } else if (kind == CH_PIC_PROTO_INLINE) {
                            uint32_t protoOff = ic->entries[i].aux;
                            uint32_t objProto;
                            memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                            if (protoOff != 0 && objProto == protoOff) {
                                uint32_t sv;
                                memcpy(&sv, cage + protoOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                                regs[A_OF(w)] = ch_unpack_sv(cage, sv);
                                CH_NEXT();
                            }
                        }
                        break;
                    }
                }
            }
        }
    }
    ip--;
    CH_MUSTTAIL return op_get_prop_miss(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_get_prop(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            const ChPicEntry *e0 = &ics[icIdx].entries[0];
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && e0->shapeId == hdr.extra && e0->kindEpoch == ((vm->picEpoch << 8) | CH_PIC_OWN_INLINE), 1)) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                regs[A_OF(w)] = ch_unpack_sv(cage, sv);
                CH_NEXT();
            }
        }
    }
    ip--;
    CH_MUSTTAIL return op_get_prop_poly(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_set_prop_slow(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_set_prop_fast(vm, vm->picEpoch, obj, val, ic, &accFnId);
    if (hit == 1) {
        CH_NEXT();
    }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        CH_HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, obj, &val, 1, &ignored));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        CH_NEXT();
    }
    /* Direct C-to-C++ JSI HostObject set fast path */
    if (ch_is_object(obj) && vm->jsiHostObjSetFast != NULL) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                    ch_sync_before_slow(vm, fp, ip);
                    CH_HANDLE_STATUS(vm->jsiHostObjSetFast(vm, ctx, globalAtom, val));
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    CH_NEXT();
                }
            }
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_set_prop(vm, obj, atomId | ((uint32_t)C_OF(w) << 31), val, ic));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_set_prop(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT && !(hdr.flags & CH_FLAG_FROZEN), 1)) {
                const ChPicEntry *e0 = &ics[icIdx].entries[0];
                uint32_t e0ke = e0->kindEpoch;
                uint32_t epochShift = vm->picEpoch << 8;
                if (__builtin_expect(e0->shapeId == hdr.extra && e0ke == (epochShift | CH_PIC_OWN_INLINE), 1)) {
                    uint32_t sv;
                    if (__builtin_expect(ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
                            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, &sv, 4);
                            CH_NEXT();
                        }
                    }
                } else if (__builtin_expect(e0->shapeId == hdr.extra && e0ke == (epochShift | CH_PIC_ADD_INLINE) && e0->slot < hdr.aux && !(hdr.flags & CH_FLAG_NON_EXTENSIBLE), 1)) {
                    uint32_t sv;
                    if (__builtin_expect(ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
                            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, &sv, 4);
                            hdr.extra = e0->aux;
                            memcpy(cage + off, &hdr, sizeof(hdr));
                            CH_NEXT();
                        }
                    }
                }
            }
        }
    }
    ip--;
    CH_MUSTTAIL return op_set_prop_slow(CH_OP_ARGS);
}

/* --- Indexed element access (100% leaf for Arrays and Uint8Array) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_get_elem_slow(CH_OP_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_get_elem_fast(vm, cage, obj, key, &out)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_get_elem(vm, obj, key, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_get_elem(CH_OP_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    if (__builtin_expect(ch_is_object(obj) && ch_is_number(key), 1)) {
        uint32_t off = ch_as_ptr(obj);
        double kd = ch_u64_to_f64(key);
        if (__builtin_expect(off != 0 && kd >= 0.0 && kd < 2147483647.0, 1)) {
            uint32_t idx = (uint32_t)kd;
            if (__builtin_expect((double)idx == kd, 1)) {
                ChCellHeader hdr;
                memcpy(&hdr, cage + off, sizeof(hdr));
                if (hdr.kind == CH_CELL_ARRAY) {
                    if (__builtin_expect((hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 && idx < hdr.extra, 1)) {
                        uint32_t stOff;
                        memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
                        if (__builtin_expect(stOff != 0, 1)) {
                            if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
                                uint32_t dlen;
                                memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
                                if (__builtin_expect(idx < dlen, 1)) {
                                    double d;
                                    memcpy(&d, cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
                                    regs[A_OF(w)] = ch_f64_to_u64(d);
                                    CH_NEXT();
                                }
                            } else {
                                uint32_t slen;
                                memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
                                if (__builtin_expect(idx < slen, 1)) {
                                    uint32_t sv;
                                    memcpy(&sv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                                    if (__builtin_expect(sv != CH_SV_EMPTY, 1)) {
                                        regs[A_OF(w)] = ch_unpack_sv(cage, sv);
                                        CH_NEXT();
                                    }
                                }
                            }
                        }
                    }
                } else if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.aux == CH_TA_UINT8 || hdr.aux == CH_TA_UINT8_CLAMPED)) {
                    ChTypedArrayCell ta;
                    memcpy(&ta, cage + off, sizeof(ta));
                    if (__builtin_expect(ta.buffer != 0, 1)) {
                        ChArrayBufferCell ab;
                        memcpy(&ab, cage + ta.buffer, sizeof(ab));
                        if (__builtin_expect((ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) == 0 && ab.data != NULL, 1)) {
                            if (__builtin_expect(idx < hdr.extra, 1)) {
                                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ab.data[ta.byteOffset + idx]);
                                CH_NEXT();
                            }
                            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
                            CH_NEXT();
                        }
                    }
                }
            }
        }
    }
    CH_MUSTTAIL return op_get_elem_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_set_elem_slow(CH_OP_PARAMS) {
    uint64_t obj = regs[A_OF(w)];
    uint64_t key = regs[B_OF(w)];
    uint64_t val = regs[C_OF(w)];
    if (ch_set_elem_fast(vm, obj, key, val)) {
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_set_elem(vm, obj, key, val));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_set_elem(CH_OP_PARAMS) {
    uint64_t obj = regs[A_OF(w)];
    uint64_t key = regs[B_OF(w)];
    uint64_t val = regs[C_OF(w)];
    if (__builtin_expect(ch_is_object(obj) && ch_is_number(key), 1)) {
        uint32_t off = ch_as_ptr(obj);
        double kd = ch_u64_to_f64(key);
        if (__builtin_expect(off != 0 && kd >= 0.0 && kd < 2147483647.0, 1)) {
            uint32_t idx = (uint32_t)kd;
            if (__builtin_expect((double)idx == kd, 1)) {
                ChCellHeader hdr;
                memcpy(&hdr, cage + off, sizeof(hdr));
                if (hdr.kind == CH_CELL_ARRAY && (hdr.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0 && idx < hdr.extra) {
                    uint32_t stOff;
                    memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
                    if (__builtin_expect(stOff != 0, 1)) {
                        if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
                            if (__builtin_expect(ch_is_number(val), 1)) {
                                uint32_t dlen;
                                memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
                                if (__builtin_expect(idx < dlen, 1)) {
                                    double d = ch_u64_to_f64(val);
                                    memcpy(cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &d, 8);
                                    CH_NEXT();
                                }
                            }
                        } else {
                            ChCellHeader stHdr;
                            memcpy(&stHdr, cage + stOff, sizeof(stHdr));
                            uint32_t slen;
                            memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
                            if (__builtin_expect(idx < slen, 1)) {
                                uint32_t curSv;
                                memcpy(&curSv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                                uint32_t sv;
                                if (__builtin_expect(curSv != CH_SV_EMPTY && ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                                    if (__builtin_expect((stHdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
                                        memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, &sv, 4);
                                        CH_NEXT();
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    CH_MUSTTAIL return op_set_elem_slow(CH_OP_ARGS);
}

/* --- Length & Array push --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_get_length_slow(CH_OP_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_string_utf16_len(cage, off));
            CH_NEXT();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_get_length(vm, obj, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_get_length(CH_OP_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                CH_NEXT();
            }
            if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, off));
                CH_NEXT();
            }
        }
    } else if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.flags & CH_FLAG_ASCII, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                CH_NEXT();
            }
        }
    }
    CH_MUSTTAIL return op_get_length_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_array_push_slow(CH_OP_PARAMS) {
    if (ch_array_push_fast(vm, regs[A_OF(w)], regs[B_OF(w)])) {
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_array_push(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_array_push(CH_OP_PARAMS) {
    uint64_t arrVal = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(arrVal), 1)) {
        uint32_t off = ch_as_ptr(arrVal);
        if (__builtin_expect(off != 0, 1)) {
            ChArrayCell ac;
            memcpy(&ac, cage + off, sizeof(ac));
            if (__builtin_expect(ac.header.kind == CH_CELL_ARRAY && ac.storage != 0, 1)) {
                uint32_t len = ac.header.extra;
                if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                    if (__builtin_expect(ch_is_number(val), 1)) {
                        ChDoubleArrayCell da;
                        memcpy(&da, cage + ac.storage, sizeof(da));
                        if (__builtin_expect(len < da.header.extra, 1)) {
                            double d = ch_u64_to_f64(val);
                            memcpy(cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)len * 8u, &d, 8);
                            da.len = len + 1u;
                            ac.header.extra = len + 1u;
                            memcpy(cage + ac.storage, &da, sizeof(da));
                            memcpy(cage + off, &ac, sizeof(ac));
                            CH_NEXT();
                        }
                    }
                } else {
                    ChSmallValueArrayCell sa;
                    memcpy(&sa, cage + ac.storage, sizeof(sa));
                    uint32_t sv;
                    if (__builtin_expect(len < sa.header.extra && ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                        if (__builtin_expect((sa.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
                            memcpy(cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u, &sv, 4);
                            sa.len = len + 1u;
                            ac.header.extra = len + 1u;
                            memcpy(cage + ac.storage, &sa, sizeof(sa));
                            memcpy(cage + off, &ac, sizeof(ac));
                            CH_NEXT();
                        }
                    }
                }
            }
        }
    }
    CH_MUSTTAIL return op_array_push_slow(CH_OP_ARGS);
}

/* --- Closures & upvalue cells --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_new_closure_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_new_closure(vm, BX_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_new_closure(CH_OP_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_closure_fast(vm, BX_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_new_closure_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_set_cl_upval_slow(CH_OP_PARAMS) {
    uint64_t cl = regs[A_OF(w)];
    uint8_t idx = B_OF(w);
    uint64_t val = regs[C_OF(w)];
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_HANDLE_STATUS(ch_slow_box_double(vm, ch_u64_to_f64(val), &sv));
        cage = vm->cageBase;
        cl = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cl);
    memcpy(cage + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_set_cl_upval(CH_OP_PARAMS) {
    uint64_t cl = regs[A_OF(w)];
    uint8_t idx = B_OF(w);
    uint64_t val = regs[C_OF(w)];
    uint32_t sv;
    if (__builtin_expect(ch_try_pack_sv_fast(vm, val, &sv), 1)) {
        uint32_t off = ch_as_ptr(cl);
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
            memcpy(cage + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_set_cl_upval_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_get_upval(CH_OP_PARAMS) {
    uint32_t clOff = fp->closure;
    uint8_t idx = B_OF(w);
    uint32_t sv;
    memcpy(&sv, cage + clOff + sizeof(ChClosureCell) + (size_t)idx * 4u, 4);
    regs[A_OF(w)] = ch_unpack_sv(cage, sv);
    CH_NEXT();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_new_cell_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_new_cell(vm, regs[B_OF(w)], &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_new_cell(CH_OP_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_cell_fast(vm, regs[B_OF(w)], &out), 1)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    CH_MUSTTAIL return op_new_cell_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_tdz_throw_slow(CH_OP_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
    cage = vm->cageBase;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_cell(CH_OP_PARAMS) {
    uint32_t off = ch_as_ptr(regs[B_OF(w)]);
    uint32_t sv;
    memcpy(&sv, cage + off + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) {
        CH_MUSTTAIL return op_tdz_throw_slow(CH_OP_ARGS);
    }
    regs[A_OF(w)] = ch_unpack_sv(cage, sv);
    CH_NEXT();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_store_cell_slow(CH_OP_PARAMS) {
    uint64_t cellVal = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    if (C_OF(w)) {
        uint32_t prevSv;
        memcpy(&prevSv, cage + ch_as_ptr(cellVal) + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) {
            CH_MUSTTAIL return op_tdz_throw_slow(CH_OP_ARGS);
        }
    }
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_HANDLE_STATUS(ch_slow_box_double(vm, ch_u64_to_f64(val), &sv));
        cage = vm->cageBase;
        cellVal = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cellVal);
    memcpy(cage + off + offsetof(ChUpvalCell, slot), &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_store_cell(CH_OP_PARAMS) {
    uint64_t cellVal = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    uint32_t off = ch_as_ptr(cellVal);
    if (C_OF(w)) {
        uint32_t prevSv;
        memcpy(&prevSv, cage + off + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) {
            CH_MUSTTAIL return op_tdz_throw_slow(CH_OP_ARGS);
        }
    }
    uint32_t sv;
    if (__builtin_expect(ch_try_pack_sv_fast(vm, val, &sv), 1)) {
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) != CH_FLAG_OLD_GEN || !ch_sv_is_ptr(sv), 1)) {
            memcpy(cage + off + offsetof(ChUpvalCell, slot), &sv, 4);
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_store_cell_slow(CH_OP_ARGS);
}

/* --- Globals (100% leaf fast path) --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_get_global_slow(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t out = CH_ETAG_UNDEFINED;
    ChPic4 *ic = &ics[icIdx];
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
    uint32_t accFnId = 0;
    if (ch_pic_get_prop_fast(vm, cage, vm->picEpoch, gObj, ic, &out, &accFnId) == 1) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_get_global(vm, atomId, ic, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_get_global(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[icIdx], &out), 1)) {
        regs[A_OF(w)] = out;
        CH_NEXT();
    }
    ip--;
    CH_MUSTTAIL return op_get_global_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_set_global_slow(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t val = regs[A_OF(w)];
    ChPic4 *ic = &ics[icIdx];
    if (ch_pic_set_global_fast(vm, vm->picEpoch, val, ic)) {
        CH_NEXT();
    }
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
    uint32_t accFnId = 0;
    if (ch_pic_set_prop_fast(vm, vm->picEpoch, gObj, val, ic, &accFnId) == 1) {
        CH_NEXT();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_set_global(vm, atomId, val, ic));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_set_global(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint64_t val = regs[A_OF(w)];
    const ChPicEntry *e0 = &ics[icIdx].entries[0];
    uint32_t ke = e0->kindEpoch;
    if (__builtin_expect((ke >> 8) == vm->picEpoch, 1)) {
        uint32_t kind = ke & 0xffu;
        if (kind == CH_PIC_OWN_INLINE) {
            uint32_t off = vm->globalObj;
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            uint32_t sv;
            if (__builtin_expect(e0->shapeId == hdr.extra && ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                if (__builtin_expect((hdr.flags & CH_FLAG_REMEMBERED) != 0 || !ch_sv_is_ptr(sv), 1)) {
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, &sv, 4);
                    CH_NEXT();
                }
            }
        } else if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
            uint32_t off = vm->globalLexEnv;
            if (__builtin_expect(off != 0, 1)) {
                ChCellHeader hdr;
                memcpy(&hdr, cage + off, sizeof(hdr));
                uint32_t oldSv;
                memcpy(&oldSv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                uint32_t sv;
                if (__builtin_expect(e0->shapeId == hdr.extra && oldSv != CH_SV_EMPTY && ch_try_pack_sv_fast(vm, val, &sv), 1)) {
                    if (__builtin_expect((hdr.flags & CH_FLAG_REMEMBERED) != 0 || !ch_sv_is_ptr(sv), 1)) {
                        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, &sv, 4);
                        CH_NEXT();
                    }
                }
            }
        }
    }
    ip--;
    CH_MUSTTAIL return op_set_global_slow(CH_OP_ARGS);
}

/* --- Calls & returns (100% leaf for JS -> JS calls and method calls) --- */

static CH_NOINLINE CH_COLD int32_t ch_do_call_general_impl(
    ChVmState *vm, ChCallFrame **pFp, ChFuncMeta **pFm, const uint32_t **pIp,
    uint64_t **pRegs, ChPic4 **pIcs, const double **pConsts, uint8_t **pCage,
    uint8_t dst, uint8_t argStart, uint8_t argc, uint64_t callee, uint64_t thisVal
) {
    ChCallFrame *fp = *pFp;
    ChFuncMeta *fm = *pFm;
    const uint32_t *ip = *pIp;
    uint64_t *regs = *pRegs;
    ChPic4 *ics = *pIcs;
    uint8_t *cage = *pCage;

    if (vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            return CH_DISPATCH_BUDGET;
        }
    }

    if (__builtin_expect(ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr;
        memcpy(&hdr, cage + clOff, sizeof(hdr));
        if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) == 0, 1)) {
            uint32_t calleeFnId = hdr.extra;
            ChFuncMeta *cfm = &vm->funcs[calleeFnId];
            if (__builtin_expect(cfm->pad1 == (uint16_t)vm->padFast, 1)) {
                ChCallFrame *nxt = fp + 1;
                uint64_t *newRegs = regs + fm->numRegs;
                if (__builtin_expect(nxt >= vm->frameEnd || newRegs + cfm->numRegs > vm->regEnd, 0)) {
                    vm->exception = CH_ETAG_UNDEFINED;
                    return CH_DISPATCH_THROW;
                }
                uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
                for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = regs[argStart + i];
                for (uint32_t i = copyCount; i < cfm->numRegs; i++) newRegs[i] = CH_ETAG_UNDEFINED;

                nxt->savedIp = ip;
                nxt->savedRegs = regs;
                nxt->savedIcs = ics;
                nxt->regs = newRegs;
                nxt->argPtr = &regs[argStart];
                nxt->fnId = calleeFnId;
                nxt->closure = clOff;
                nxt->thisVal = thisVal;
                nxt->newTarget = CH_ETAG_UNDEFINED;
                nxt->argc = argc;
                nxt->dstReg = dst;
                nxt->tryDepth = 0;

                if (cfm->aotFn != NULL) {
                    if (vm->aotDepth >= CH_AOT_MAX_DEPTH) {
                        vm->exception = CH_ETAG_UNDEFINED;
                        return CH_DISPATCH_THROW;
                    }
                    vm->fp = nxt;
                    vm->curIp = ip;
                    vm->aotDepth++;
                    uint64_t aotRet = CH_ETAG_UNDEFINED;
                    int32_t st = cfm->aotFn(vm, nxt, &aotRet);
                    vm->aotDepth--;
                    vm->fp = fp;
                    *pCage = vm->cageBase;
                    *pFm = &vm->funcs[fp->fnId];
                    if (st != CH_DISPATCH_OK) return st;
                    regs[dst] = aotRet;
                    return CH_DISPATCH_OK;
                }

                vm->fp = nxt;
                *pFp = nxt;
                *pFm = cfm;
                *pIp = cfm->code;
                *pRegs = newRegs;
                *pIcs = cfm->ics;
                *pConsts = cfm->consts;
                return CH_DISPATCH_OK;
            }
        }
    }

    /* Direct C-to-C++ JSI HostFunction fast path */
    if (ch_is_object(callee) && vm->jsiHostCallFast != NULL) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 &&
                hdr.extra < vm->jsiHostFnCount) {
                void *ctx = vm->jsiHostFnCtxs[hdr.extra];
                if (ctx != NULL) {
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t out = CH_ETAG_UNDEFINED;
                    int32_t st = vm->jsiHostCallFast(vm, ctx, thisVal, &regs[argStart], argc, &out);
                    *pCage = vm->cageBase;
                    *pFm = &vm->funcs[fp->fnId];
                    if (st != CH_DISPATCH_OK) return st;
                    regs[dst] = out;
                    return CH_DISPATCH_OK;
                }
            }
        }
    }

    /* Inline 1-arg Array.prototype.push fast path */
    if (argc == 1u) {
        uint64_t pushRet = CH_ETAG_UNDEFINED;
        if (ch_try_array_push_1_fast(vm, cage, callee, thisVal, regs[argStart], &pushRet)) {
            regs[dst] = pushRet;
            return CH_DISPATCH_OK;
        }
    }

    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    int32_t st = ch_slow_call_native(vm, callee, thisVal, &regs[argStart], argc, &out);
    *pCage = vm->cageBase;
    *pFm = &vm->funcs[fp->fnId];
    if (st != CH_DISPATCH_OK) return st;
    regs[dst] = out;
    return CH_DISPATCH_OK;
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_call_slow(CH_OP_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 1u);
    uint8_t argc = C_OF(w);
    int32_t st = ch_do_call_general_impl(vm, &fp, &fm, &ip, &regs, &ics, &consts, &cage, dst, argStart, argc, regs[callReg], CH_ETAG_UNDEFINED);
    CH_HANDLE_STATUS(st);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_call(CH_OP_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 1u);
    uint8_t argc = C_OF(w);
    uint64_t callee = regs[callReg];
    if (__builtin_expect(vm->hasFuelLimit == 0 && ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr;
        memcpy(&hdr, cage + clOff, sizeof(hdr));
        uint32_t calleeFnId = hdr.extra;
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        if (__builtin_expect(
                (hdr.flags & CH_FLAG_CLASS_CTOR) == 0 &&
                cfm->pad1 == (uint16_t)vm->padFast &&
                cfm->aotFn == NULL &&
                nxt < vm->frameEnd &&
                newRegs + cfm->numRegs <= vm->regEnd, 1)) {
            uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
            for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = regs[argStart + i];
            for (uint32_t i = copyCount; i < cfm->numRegs; i++) newRegs[i] = CH_ETAG_UNDEFINED;
            nxt->savedIp = ip;
            nxt->savedRegs = regs;
            nxt->savedIcs = ics;
            nxt->regs = newRegs;
            nxt->argPtr = &regs[argStart];
            nxt->fnId = calleeFnId;
            nxt->closure = clOff;
            nxt->thisVal = CH_ETAG_UNDEFINED;
            nxt->newTarget = CH_ETAG_UNDEFINED;
            nxt->argc = argc;
            nxt->dstReg = dst;
            nxt->tryDepth = 0;
            fp = nxt;
            vm->fp = fp;
            fm = cfm;
            ip = cfm->code;
            regs = newRegs;
            ics = cfm->ics;
            consts = cfm->consts;
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_call_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_call_this_slow(CH_OP_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 2u);
    uint8_t argc = C_OF(w);
    int32_t st = ch_do_call_general_impl(vm, &fp, &fm, &ip, &regs, &ics, &consts, &cage, dst, argStart, argc, regs[callReg], regs[callReg + 1]);
    CH_HANDLE_STATUS(st);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_call_this(CH_OP_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 2u);
    uint8_t argc = C_OF(w);
    uint64_t callee = regs[callReg];
    uint64_t thisVal = regs[callReg + 1];
    if (__builtin_expect(vm->hasFuelLimit == 0 && ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr;
        memcpy(&hdr, cage + clOff, sizeof(hdr));
        uint32_t calleeFnId = hdr.extra;
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        if (__builtin_expect(
                (hdr.flags & CH_FLAG_CLASS_CTOR) == 0 &&
                cfm->pad1 == (uint16_t)vm->padFast &&
                cfm->aotFn == NULL &&
                nxt < vm->frameEnd &&
                newRegs + cfm->numRegs <= vm->regEnd, 1)) {
            uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
            for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = regs[argStart + i];
            for (uint32_t i = copyCount; i < cfm->numRegs; i++) newRegs[i] = CH_ETAG_UNDEFINED;
            nxt->savedIp = ip;
            nxt->savedRegs = regs;
            nxt->savedIcs = ics;
            nxt->regs = newRegs;
            nxt->argPtr = &regs[argStart];
            nxt->fnId = calleeFnId;
            nxt->closure = clOff;
            nxt->thisVal = thisVal;
            nxt->newTarget = CH_ETAG_UNDEFINED;
            nxt->argc = argc;
            nxt->dstReg = dst;
            nxt->tryDepth = 0;
            fp = nxt;
            vm->fp = fp;
            fm = cfm;
            ip = cfm->code;
            regs = newRegs;
            ics = cfm->ics;
            consts = cfm->consts;
            CH_NEXT();
        }
    }
    CH_MUSTTAIL return op_call_this_slow(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_call_method_slow(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 1u);
    uint8_t argc = C_OF(w);
    uint64_t callThis = regs[callReg];
    uint64_t callCallee = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, cage, vm->picEpoch, callThis, ic, &callCallee, &accFnId);
    if (__builtin_expect(hit != 1, 0)) {
        ch_sync_before_slow(vm, fp, ip);
        if (hit == 2) {
            CH_HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, callThis, NULL, 0, &callCallee));
        } else {
            CH_HANDLE_STATUS(ch_slow_get_prop(vm, callThis, atomId, ic, &callCallee));
        }
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        callThis = regs[callReg];
    }
    int32_t st = ch_do_call_general_impl(vm, &fp, &fm, &ip, &regs, &ics, &consts, &cage, dst, argStart, argc, callCallee, callThis);
    CH_HANDLE_STATUS(st);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_call_method(CH_OP_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t icIdx = ext >> 16;
    uint8_t dst = A_OF(w);
    uint8_t callReg = B_OF(w);
    uint8_t argStart = (uint8_t)(callReg + 1u);
    uint8_t argc = C_OF(w);
    uint64_t callThis = regs[callReg];
    if (__builtin_expect(vm->hasFuelLimit == 0 && ch_is_object(callThis), 1)) {
        uint32_t off = ch_as_ptr(callThis);
        if (__builtin_expect(off != 0, 1)) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
                const ChPicEntry *e0 = &ics[icIdx].entries[0];
                uint32_t e0ke = e0->kindEpoch;
                uint32_t epochShift = vm->picEpoch << 8;
                uint64_t callee = CH_ETAG_UNDEFINED;
                if (e0->shapeId == hdr.extra && e0ke == (epochShift | CH_PIC_PROTO_INLINE)) {
                    uint32_t protoOff = e0->aux;
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(protoOff != 0 && objProto == protoOff, 1)) {
                        uint32_t sv;
                        memcpy(&sv, cage + protoOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                        callee = ch_unpack_sv(cage, sv);
                    }
                } else if (e0->shapeId == hdr.extra && e0ke == (epochShift | CH_PIC_OWN_INLINE)) {
                    uint32_t sv;
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                    callee = ch_unpack_sv(cage, sv);
                }
                if (__builtin_expect(ch_is_closure(callee), 1)) {
                    uint32_t clOff = ch_as_ptr(callee);
                    ChCellHeader chdr;
                    memcpy(&chdr, cage + clOff, sizeof(chdr));
                    uint32_t calleeFnId = chdr.extra;
                    ChFuncMeta *cfm = &vm->funcs[calleeFnId];
                    ChCallFrame *nxt = fp + 1;
                    uint64_t *newRegs = regs + fm->numRegs;
                    if (__builtin_expect(
                            (chdr.flags & CH_FLAG_CLASS_CTOR) == 0 &&
                            cfm->pad1 == (uint16_t)vm->padFast &&
                            cfm->aotFn == NULL &&
                            nxt < vm->frameEnd &&
                            newRegs + cfm->numRegs <= vm->regEnd, 1)) {
                        uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
                        for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = regs[argStart + i];
                        for (uint32_t i = copyCount; i < cfm->numRegs; i++) newRegs[i] = CH_ETAG_UNDEFINED;
                        nxt->savedIp = ip;
                        nxt->savedRegs = regs;
                        nxt->savedIcs = ics;
                        nxt->regs = newRegs;
                        nxt->argPtr = &regs[argStart];
                        nxt->fnId = calleeFnId;
                        nxt->closure = clOff;
                        nxt->thisVal = callThis;
                        nxt->newTarget = CH_ETAG_UNDEFINED;
                        nxt->argc = argc;
                        nxt->dstReg = dst;
                        nxt->tryDepth = 0;
                        fp = nxt;
                        vm->fp = fp;
                        fm = cfm;
                        ip = cfm->code;
                        regs = newRegs;
                        ics = cfm->ics;
                        consts = cfm->consts;
                        CH_NEXT();
                    }
                }
            }
        }
    }
    ip--;
    CH_MUSTTAIL return op_call_method_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_ret(CH_OP_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    if (__builtin_expect(fp == vm->entryFp, 0)) {
        *outRet = retVal;
        return CH_DISPATCH_OK;
    }
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    regs = fp->savedRegs;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    fm = &vm->funcs[fp->fnId];
    consts = fm->consts;
    regs[dst] = retVal;
    CH_NEXT();
}

/* --- Inc/Dec, typeof, try/catch, throw, load_this --- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_inc_dec_slow(CH_OP_PARAMS) {
    uint8_t a = A_OF(w);
    uint8_t op = OP_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        CH_HANDLE_STATUS(ch_slow_binary_op(vm, op, v, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        regs[a] = out;
        CH_NEXT();
    }
    double n;
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_to_number(vm, v, &n));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[a] = ch_f64_to_u64(op == CH_OP_INC_REG ? (n + 1.0) : (n - 1.0));
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_inc_reg(CH_OP_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
        CH_NEXT();
    }
    CH_MUSTTAIL return op_inc_dec_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_dec_reg(CH_OP_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) - 1.0);
        CH_NEXT();
    }
    CH_MUSTTAIL return op_inc_dec_slow(CH_OP_ARGS);
}

static CH_PRESERVE_NONE int32_t op_typeof(CH_OP_PARAMS) {
    regs[A_OF(w)] = ch_typeof_fast(vm, cage, regs[B_OF(w)]);
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_enter_try(CH_OP_PARAMS) {
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        ChTryHandler *h = &fp->tryStack[fp->tryDepth++];
        h->excReg = A_OF(w);
        h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(w));
    }
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_leave_try(CH_OP_PARAMS) {
    if (fp->tryDepth > 0) {
        fp->tryDepth--;
    }
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_throw(CH_OP_PARAMS) {
    vm->exception = regs[A_OF(w)];
    CH_MUSTTAIL return op_unwind_throw(CH_OP_ARGS);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t op_load_this_slow(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t boxed = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_box_this(vm, fp->thisVal, &boxed));
    cage = vm->cageBase;
    fp->thisVal = boxed;
    regs[A_OF(w)] = boxed;
    CH_NEXT();
}

static CH_PRESERVE_NONE int32_t op_load_this(CH_OP_PARAMS) {
    uint32_t kind = B_OF(w);
    uint64_t tv;
    if (__builtin_expect(kind == 3, 0)) {
        tv = fp->newTarget;
    } else if (__builtin_expect(kind == 2, 0)) {
        tv = CH_PTAG_CLOSURE | (uint64_t)fp->closure;
    } else {
        tv = fp->thisVal;
        if (kind == 0) {
            if (__builtin_expect(tv == CH_ETAG_UNDEFINED || tv == CH_ETAG_NULL, 0)) {
                tv = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
            } else if (__builtin_expect(!ch_is_object(tv) && !ch_is_closure(tv), 0)) {
                CH_MUSTTAIL return op_load_this_slow(CH_OP_ARGS);
            }
        }
    }
    regs[A_OF(w)] = tv;
    CH_NEXT();
}

/* --- Cold runtime-assisted ops --- */

static CH_COLD CH_PRESERVE_NONE int32_t op_construct(CH_OP_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t calleeReg = B_OF(w);
    uint8_t argc = C_OF(w);
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_construct(vm, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = out;
    CH_NEXT();
}

static CH_COLD CH_PRESERVE_NONE int32_t op_instanceof(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    int32_t ioRes = ch_slow_instance_of(vm, regs[B_OF(w)], regs[C_OF(w)]);
    if (__builtin_expect(ioRes < 0, 0)) {
        CH_HANDLE_STATUS(CH_DISPATCH_THROW);
    }
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = ioRes ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    CH_NEXT();
}

static CH_COLD CH_PRESERVE_NONE int32_t op_set_proto(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    CH_HANDLE_STATUS(ch_slow_set_proto(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    CH_NEXT();
}

static CH_COLD CH_PRESERVE_NONE int32_t op_super_init(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_super_init(vm, regs[B_OF(w)], regs[C_OF(w)], &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static CH_COLD CH_PRESERVE_NONE int32_t op_load_arguments(CH_OP_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_HANDLE_STATUS(ch_slow_new_arguments(vm, fp, (uint32_t)BX_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_NEXT();
}

static const ChOpTable ch_op_table = { .fns = {
    [CH_OP_NOP] = op_nop,
    [CH_OP_LOAD_CONST] = op_load_const,
    [CH_OP_LOAD_INT] = op_load_int,
    [CH_OP_LOAD_IMM] = op_load_imm,
    [CH_OP_LOAD_STR] = op_load_str,
    [CH_OP_MOVE] = op_move,

    [CH_OP_ADD] = op_add,
    [CH_OP_SUB] = op_sub,
    [CH_OP_MUL] = op_mul,
    [CH_OP_DIV] = op_div,
    [CH_OP_MOD] = op_mod,
    [CH_OP_NEG] = op_neg,
    [CH_OP_NOT] = op_not,

    [CH_OP_BIT_AND] = op_bit_and,
    [CH_OP_BIT_OR] = op_bit_or,
    [CH_OP_BIT_XOR] = op_bit_xor,
    [CH_OP_SHL] = op_shl,
    [CH_OP_SHR] = op_shr,
    [CH_OP_USHR] = op_ushr,

    [CH_OP_LT] = op_lt,
    [CH_OP_LE] = op_le,
    [CH_OP_GT] = op_gt,
    [CH_OP_GE] = op_ge,
    [CH_OP_EQ] = op_eq,
    [CH_OP_NEQ] = op_neq,
    [CH_OP_STRICT_EQ] = op_strict_eq,
    [CH_OP_STRICT_NEQ] = op_strict_neq,

    [CH_OP_JMP] = op_jmp,
    [CH_OP_JMP_FALSE] = op_jmp_false,
    [CH_OP_JMP_TRUE] = op_jmp_true,

    [CH_OP_NEW_OBJECT] = op_new_object,
    [CH_OP_NEW_ARRAY] = op_new_array,
    [CH_OP_GET_PROP] = op_get_prop,
    [CH_OP_SET_PROP] = op_set_prop,
    [CH_OP_GET_ELEM] = op_get_elem,
    [CH_OP_SET_ELEM] = op_set_elem,
    [CH_OP_GET_LENGTH] = op_get_length,
    [CH_OP_ARRAY_PUSH] = op_array_push,

    [CH_OP_NEW_CLOSURE] = op_new_closure,
    [CH_OP_SET_CL_UPVAL] = op_set_cl_upval,
    [CH_OP_GET_UPVAL] = op_get_upval,
    [CH_OP_NEW_CELL] = op_new_cell,
    [CH_OP_LOAD_CELL] = op_load_cell,
    [CH_OP_STORE_CELL] = op_store_cell,

    [CH_OP_GET_GLOBAL] = op_get_global,
    [CH_OP_SET_GLOBAL] = op_set_global,

    [CH_OP_CALL] = op_call,
    [CH_OP_CALL_METHOD] = op_call_method,
    [CH_OP_CONSTRUCT] = op_construct,
    [CH_OP_TYPEOF] = op_typeof,

    [CH_OP_RET] = op_ret,
    [CH_OP_THROW] = op_throw,
    [CH_OP_ENTER_TRY] = op_enter_try,
    [CH_OP_LEAVE_TRY] = op_leave_try,

    [CH_OP_INC_REG] = op_inc_reg,
    [CH_OP_LOAD_THIS] = op_load_this,
    [CH_OP_INSTANCEOF] = op_instanceof,
    [CH_OP_SET_PROTO] = op_set_proto,
    [CH_OP_SUPER_INIT] = op_super_init,
    [CH_OP_LOAD_ARGUMENTS] = op_load_arguments,
    [CH_OP_BIT_NOT] = op_bit_not,
    [CH_OP_DEC_REG] = op_dec_reg,
    [CH_OP_CALL_THIS] = op_call_this,
} };

int32_t chamois_dispatch_run(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    ChCallFrame *prevEntry = vm->entryFp;
    vm->entryFp = entryFp;

    ChCallFrame *fp = entryFp;
    ChFuncMeta *fm = &vm->funcs[fp->fnId];
    const uint32_t *ip = fm->code;
    uint64_t *regs = fp->regs;
    ChPic4 *ics = fm->ics;
    const double *consts = fm->consts;
    uint8_t *cage = vm->cageBase;

    uint32_t w = *ip++;
    int32_t st = ch_op_table.fns[OP_OF(w)](vm, fp, fm, ip, regs, ics, consts, cage, outRet, &ch_op_table, w);
    vm->entryFp = prevEntry;
    return st;
}

#else /* !CH_HAVE_TAIL_DISPATCH: Portable Computed-Goto Fallback */

int32_t chamois_dispatch_run(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    ChCallFrame *prevEntry = vm->entryFp;
    vm->entryFp = entryFp;

    ChCallFrame *fp = entryFp;
    ChFuncMeta *fm = &vm->funcs[fp->fnId];
    const uint32_t *ip = fm->code;
    uint64_t *regs = fp->regs;
    ChPic4 *ics = fm->ics;
    const double *consts = fm->consts;
    uint8_t *cage = vm->cageBase;

    static const void *dispatchTable[CH_OP_COUNT] = {
        [CH_OP_NOP] = &&L_nop,
        [CH_OP_LOAD_CONST] = &&L_load_const,
        [CH_OP_LOAD_INT] = &&L_load_int,
        [CH_OP_LOAD_IMM] = &&L_load_imm,
        [CH_OP_LOAD_STR] = &&L_load_str,
        [CH_OP_MOVE] = &&L_move,

        [CH_OP_ADD] = &&L_add,
        [CH_OP_SUB] = &&L_sub,
        [CH_OP_MUL] = &&L_mul,
        [CH_OP_DIV] = &&L_div,
        [CH_OP_MOD] = &&L_mod,
        [CH_OP_NEG] = &&L_neg,
        [CH_OP_NOT] = &&L_not,

        [CH_OP_BIT_AND] = &&L_bit_and,
        [CH_OP_BIT_OR] = &&L_bit_or,
        [CH_OP_BIT_XOR] = &&L_bit_xor,
        [CH_OP_SHL] = &&L_shl,
        [CH_OP_SHR] = &&L_shr,
        [CH_OP_USHR] = &&L_ushr,

        [CH_OP_LT] = &&L_lt,
        [CH_OP_LE] = &&L_le,
        [CH_OP_GT] = &&L_gt,
        [CH_OP_GE] = &&L_ge,
        [CH_OP_EQ] = &&L_eq,
        [CH_OP_NEQ] = &&L_neq,
        [CH_OP_STRICT_EQ] = &&L_strict_eq,
        [CH_OP_STRICT_NEQ] = &&L_strict_neq,

        [CH_OP_JMP] = &&L_jmp,
        [CH_OP_JMP_FALSE] = &&L_jmp_false,
        [CH_OP_JMP_TRUE] = &&L_jmp_true,

        [CH_OP_NEW_OBJECT] = &&L_new_object,
        [CH_OP_NEW_ARRAY] = &&L_new_array,
        [CH_OP_GET_PROP] = &&L_get_prop,
        [CH_OP_SET_PROP] = &&L_set_prop,
        [CH_OP_GET_ELEM] = &&L_get_elem,
        [CH_OP_SET_ELEM] = &&L_set_elem,
        [CH_OP_GET_LENGTH] = &&L_get_length,
        [CH_OP_ARRAY_PUSH] = &&L_array_push,

        [CH_OP_NEW_CLOSURE] = &&L_new_closure,
        [CH_OP_SET_CL_UPVAL] = &&L_set_cl_upval,
        [CH_OP_GET_UPVAL] = &&L_get_upval,
        [CH_OP_NEW_CELL] = &&L_new_cell,
        [CH_OP_LOAD_CELL] = &&L_load_cell,
        [CH_OP_STORE_CELL] = &&L_store_cell,

        [CH_OP_GET_GLOBAL] = &&L_get_global,
        [CH_OP_SET_GLOBAL] = &&L_set_global,

        [CH_OP_CALL] = &&L_call,
        [CH_OP_CALL_METHOD] = &&L_call_method,
        [CH_OP_CONSTRUCT] = &&L_construct,
        [CH_OP_TYPEOF] = &&L_typeof,

        [CH_OP_RET] = &&L_ret,
        [CH_OP_THROW] = &&L_throw,
        [CH_OP_ENTER_TRY] = &&L_enter_try,
        [CH_OP_LEAVE_TRY] = &&L_leave_try,

        [CH_OP_INC_REG] = &&L_inc_reg,
        [CH_OP_LOAD_THIS] = &&L_load_this,
        [CH_OP_INSTANCEOF] = &&L_instanceof,
        [CH_OP_SET_PROTO] = &&L_set_proto,
        [CH_OP_SUPER_INIT] = &&L_super_init,
        [CH_OP_LOAD_ARGUMENTS] = &&L_load_arguments,
        [CH_OP_BIT_NOT] = &&L_bit_not,
        [CH_OP_DEC_REG] = &&L_dec_reg,
        [CH_OP_CALL_THIS] = &&L_call_this,
    };

    uint32_t w;
    uint8_t callDst = 0, callReg = 0, callArgStart = 0, callArgc = 0;
    uint64_t callCallee = CH_ETAG_UNDEFINED, callThis = CH_ETAG_UNDEFINED;
#define DISPATCH() do { w = *ip++; goto *dispatchTable[OP_OF(w)]; } while (0)

#define HANDLE_STATUS(st) do { \
    int32_t _st = (st); \
    if (__builtin_expect(_st != CH_DISPATCH_OK, 0)) { \
        if (_st == CH_DISPATCH_THROW) goto L_unwind_throw; \
        vm->entryFp = prevEntry; \
        return _st; \
    } \
} while (0)

    DISPATCH();

L_nop:
    DISPATCH();

L_load_const:
    regs[A_OF(w)] = ch_f64_to_u64(consts[BX_OF(w)]);
    DISPATCH();

L_load_int:
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)SBX_OF(w));
    DISPATCH();

L_load_imm: {
    uint8_t a = A_OF(w);
    uint8_t k = B_OF(w);
    uint64_t v = CH_ETAG_UNDEFINED;
    if (k == 1) v = CH_ETAG_NULL;
    else if (k == 2) v = CH_ETAG_FALSE;
    else if (k == 3) v = CH_ETAG_TRUE;
    else if (k == 4) v = CH_ETAG_EMPTY;
    regs[a] = v;
    DISPATCH();
}

L_load_str: {
    uint8_t a = A_OF(w);
    uint16_t idx = BX_OF(w);
    if (__builtin_expect(fm->strPool != NULL && idx < fm->numStrings, 1)) {
        regs[a] = fm->strPool[idx];
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_load_str(vm, idx, &out));
    regs[a] = out;
    DISPATCH();
}

L_move:
    regs[A_OF(w)] = regs[B_OF(w)];
    DISPATCH();

L_add: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) + ch_u64_to_f64(rb));
        DISPATCH();
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_concat_str_fast(vm, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_add(vm, lb, rb, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_sub: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) - ch_u64_to_f64(rb));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_SUB, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    regs[A_OF(w)] = ch_f64_to_u64(l - r);
    DISPATCH();
}

L_mul: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) * ch_u64_to_f64(rb));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_MUL, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    regs[A_OF(w)] = ch_f64_to_u64(l * r);
    DISPATCH();
}

L_div: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(ch_u64_to_f64(lb) / ch_u64_to_f64(rb));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_DIV, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    regs[A_OF(w)] = ch_f64_to_u64(l / r);
    DISPATCH();
}

L_mod: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(fmod(ch_u64_to_f64(lb), ch_u64_to_f64(rb)));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_MOD, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    regs[A_OF(w)] = ch_f64_to_u64(fmod(l, r));
    DISPATCH();
}

L_neg: {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(-ch_u64_to_f64(lb));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l;
    HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
    regs[A_OF(w)] = ch_f64_to_u64(-l);
    DISPATCH();
}

L_not:
    regs[A_OF(w)] = ch_inline_truthy(vm, regs[B_OF(w)]) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    DISPATCH();

L_bit_and: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_BIT_AND, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) & ch_f64_to_i32(r)));
    DISPATCH();
}

L_bit_or: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_BIT_OR, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) | ch_f64_to_i32(r)));
    DISPATCH();
}

L_bit_xor: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_BIT_XOR, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) ^ ch_f64_to_i32(r)));
    DISPATCH();
}

L_shl: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_SHL, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    regs[A_OF(w)] = ch_f64_to_u64((double)(int32_t)((uint32_t)ch_f64_to_i32(l) << shift));
    DISPATCH();
}

L_shr: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_SHR, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) >> shift));
    DISPATCH();
}

L_ushr: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb); r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_USHR, lb, rb, &out));
            cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
        }
        HANDLE_STATUS(ch_slow_to_number(vm, lb, &l));
        HANDLE_STATUS(ch_slow_to_number(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_u32(l) >> shift));
    DISPATCH();
}

L_lt: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) < ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = ch_slow_compare_lt(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_le: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) <= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = ch_slow_compare_le(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_gt: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) > ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_GT, lb, rb, &out));
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_ge: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) >= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_GE, lb, rb, &out));
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_eq: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = ch_slow_abstract_eq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_neq: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = ch_slow_abstract_eq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    DISPATCH();
}

L_strict_eq: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    if (lb == rb) { regs[A_OF(w)] = CH_ETAG_TRUE; DISPATCH(); }
    if (ch_is_string(lb) && ch_is_string(rb)) { regs[A_OF(w)] = ch_str_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE; DISPATCH(); }
    if (__builtin_expect(ch_is_cell(lb) && ch_is_cell(rb), 0)) { regs[A_OF(w)] = ch_bigint_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE; DISPATCH(); }
    regs[A_OF(w)] = CH_ETAG_FALSE;
    DISPATCH();
}

L_strict_neq: {
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    if (lb == rb) { regs[A_OF(w)] = CH_ETAG_FALSE; DISPATCH(); }
    if (ch_is_string(lb) && ch_is_string(rb)) { regs[A_OF(w)] = ch_str_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE; DISPATCH(); }
    if (__builtin_expect(ch_is_cell(lb) && ch_is_cell(rb), 0)) { regs[A_OF(w)] = ch_bigint_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE; DISPATCH(); }
    regs[A_OF(w)] = CH_ETAG_TRUE;
    DISPATCH();
}

L_jmp: {
    int16_t off = SBX_OF(w);
    if (off < 0 && vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) { vm->entryFp = prevEntry; return CH_DISPATCH_BUDGET; }
    }
    ip += off;
    DISPATCH();
}

L_jmp_false: {
    int16_t off = SBX_OF(w);
    uint64_t v = regs[A_OF(w)];
    if (v == CH_ETAG_FALSE || (v != CH_ETAG_TRUE && !ch_inline_truthy(vm, v))) {
        if (__builtin_expect(off < 0 && vm->hasFuelLimit, 0)) {
            vm->fuelSpent++;
            if (--vm->fuelBudgetLeft <= 0) { vm->entryFp = prevEntry; return CH_DISPATCH_BUDGET; }
        }
        ip += off;
    }
    DISPATCH();
}

L_jmp_true: {
    int16_t off = SBX_OF(w);
    uint64_t v = regs[A_OF(w)];
    if (v == CH_ETAG_TRUE || (v != CH_ETAG_FALSE && ch_inline_truthy(vm, v))) {
        if (__builtin_expect(off < 0 && vm->hasFuelLimit, 0)) {
            vm->fuelSpent++;
            if (--vm->fuelBudgetLeft <= 0) { vm->entryFp = prevEntry; return CH_DISPATCH_BUDGET; }
        }
        ip += off;
    }
    DISPATCH();
}

L_new_object: {
    uint8_t a = A_OF(w), cap = B_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_object_fast(vm, cap, &out), 1)) { regs[a] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_new_object(vm, cap, &out));
    regs[a] = out;
    DISPATCH();
}

L_new_array: {
    uint8_t a = A_OF(w), len = B_OF(w), elemKind = C_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_array_fast(vm, len, elemKind, &out), 1)) { regs[a] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_new_array(vm, len, elemKind, &out));
    regs[a] = out;
    DISPATCH();
}

L_get_prop: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu, icIdx = ext >> 16;
    uint64_t obj = regs[B_OF(w)], out = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId);
    if (__builtin_expect(hit == 1, 1)) { regs[A_OF(w)] = out; DISPATCH(); }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, obj, NULL, 0, &out));
    } else {
        if (ch_is_object(obj) && vm->jsiHostObjGetFast != NULL) {
            uint32_t off = ch_as_ptr(obj);
            if (off != 0) {
                ChCellHeader hdr; memcpy(&hdr, cage + off, sizeof(hdr));
                if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                    void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                    if (ctx != NULL) {
                        uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                        ch_sync_before_slow(vm, fp, ip);
                        HANDLE_STATUS(vm->jsiHostObjGetFast(vm, ctx, globalAtom, &out));
                        cage = vm->cageBase;
                        if (out == CH_ETAG_UNDEFINED) {
                            uint64_t curObj = regs[B_OF(w)];
                            if (ch_is_object(curObj)) {
                                ChJsiHostObjectCell hoc; memcpy(&hoc, cage + ch_as_ptr(curObj), sizeof(hoc));
                                if (hoc.proto != 0) {
                                    HANDLE_STATUS(ch_slow_get_proto_prop(vm, curObj, hoc.proto, atomId, &out));
                                    cage = vm->cageBase;
                                }
                            }
                        }
                        regs[A_OF(w)] = out; DISPATCH();
                    }
                }
            }
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_get_prop(vm, obj, atomId, ic, &out));
    }
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_prop: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu, icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)], val = regs[B_OF(w)];
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_set_prop_fast(vm, vm->picEpoch, obj, val, ic, &accFnId);
    if (__builtin_expect(hit == 1, 1)) { DISPATCH(); }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, obj, &val, 1, &ignored));
    } else {
        if (ch_is_object(obj) && vm->jsiHostObjSetFast != NULL) {
            uint32_t off = ch_as_ptr(obj);
            if (off != 0) {
                ChCellHeader hdr; memcpy(&hdr, cage + off, sizeof(hdr));
                if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                    void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                    if (ctx != NULL) {
                        uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                        ch_sync_before_slow(vm, fp, ip);
                        HANDLE_STATUS(vm->jsiHostObjSetFast(vm, ctx, globalAtom, val));
                        cage = vm->cageBase; DISPATCH();
                    }
                }
            }
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_set_prop(vm, obj, atomId | ((uint32_t)C_OF(w) << 31), val, ic));
    }
    cage = vm->cageBase;
    DISPATCH();
}

L_get_elem: {
    uint64_t obj = regs[B_OF(w)], key = regs[C_OF(w)], out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_get_elem_fast(vm, cage, obj, key, &out), 1)) { regs[A_OF(w)] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_get_elem(vm, obj, key, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_elem: {
    uint64_t obj = regs[A_OF(w)], key = regs[B_OF(w)], val = regs[C_OF(w)];
    if (__builtin_expect(ch_set_elem_fast(vm, obj, key, val), 1)) { DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_set_elem(vm, obj, key, val));
    cage = vm->cageBase;
    DISPATCH();
}

L_get_length: {
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr; memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) { regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra); DISPATCH(); }
            if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) { regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, off)); DISPATCH(); }
        }
    } else if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr; memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.flags & CH_FLAG_ASCII, 1)) { regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra); DISPATCH(); }
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_string_utf16_len(cage, off)); DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_get_length(vm, obj, &out));
    cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
}

L_array_push: {
    if (__builtin_expect(ch_array_push_fast(vm, regs[A_OF(w)], regs[B_OF(w)]), 1)) { DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_array_push(vm, regs[A_OF(w)], regs[B_OF(w)]));
    DISPATCH();
}

L_new_closure: {
    uint8_t a = A_OF(w); uint16_t fnId = BX_OF(w); uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_closure_fast(vm, fnId, &out), 1)) { regs[a] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_new_closure(vm, fnId, &out));
    regs[a] = out; DISPATCH();
}

L_set_cl_upval: {
    uint64_t cl = regs[A_OF(w)]; uint8_t idx = B_OF(w); uint64_t val = regs[C_OF(w)]; uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_box_double(vm, ch_u64_to_f64(val), &sv));
        cl = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cl);
    memcpy(vm->cageBase + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    DISPATCH();
}

L_get_upval: {
    uint32_t clOff = fp->closure; uint8_t idx = B_OF(w); uint32_t sv;
    memcpy(&sv, vm->cageBase + clOff + sizeof(ChClosureCell) + (size_t)idx * 4u, 4);
    regs[A_OF(w)] = ch_unpack_sv(vm->cageBase, sv);
    DISPATCH();
}

L_new_cell: {
    uint8_t a = A_OF(w); uint64_t initVal = regs[B_OF(w)], out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_cell_fast(vm, initVal, &out), 1)) { regs[a] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_new_cell(vm, initVal, &out));
    regs[a] = out; DISPATCH();
}

L_load_cell: {
    uint32_t off = ch_as_ptr(regs[B_OF(w)]), sv;
    memcpy(&sv, vm->cageBase + off + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) {
        uint64_t out = CH_ETAG_UNDEFINED; ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
    }
    regs[A_OF(w)] = ch_unpack_sv(vm->cageBase, sv);
    DISPATCH();
}

L_store_cell: {
    uint64_t cellVal = regs[A_OF(w)], val = regs[B_OF(w)];
    if (C_OF(w)) {
        uint32_t prevSv; memcpy(&prevSv, vm->cageBase + ch_as_ptr(cellVal) + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) {
            uint64_t out = CH_ETAG_UNDEFINED; ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
        }
    }
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_box_double(vm, ch_u64_to_f64(val), &sv));
        cellVal = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cellVal);
    memcpy(vm->cageBase + off + offsetof(ChUpvalCell, slot), &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    DISPATCH();
}

L_get_global: {
    uint32_t ext = *ip++; uint32_t atomId = ext & 0xffffu, icIdx = ext >> 16;
    uint64_t out = CH_ETAG_UNDEFINED; ChPic4 *ic = &ics[icIdx];
    if (__builtin_expect(ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, ic, &out), 1)) { regs[A_OF(w)] = out; DISPATCH(); }
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; uint32_t accFnId = 0;
    if (ch_pic_get_prop_fast(vm, cage, vm->picEpoch, gObj, ic, &out, &accFnId) == 1) { regs[A_OF(w)] = out; DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_get_global(vm, atomId, ic, &out));
    cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
}

L_set_global: {
    uint32_t ext = *ip++; uint32_t atomId = ext & 0xffffu, icIdx = ext >> 16;
    uint64_t val = regs[A_OF(w)]; ChPic4 *ic = &ics[icIdx];
    if (__builtin_expect(ch_pic_set_global_fast(vm, vm->picEpoch, val, ic), 1)) { DISPATCH(); }
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; uint32_t accFnId = 0;
    if (ch_pic_set_prop_fast(vm, vm->picEpoch, gObj, val, ic, &accFnId) == 1) { DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_set_global(vm, atomId, val, ic));
    cage = vm->cageBase; DISPATCH();
}

L_call: {
    callDst = A_OF(w); callReg = B_OF(w); callArgStart = (uint8_t)(callReg + 1u);
    callArgc = C_OF(w); callCallee = regs[callReg]; callThis = CH_ETAG_UNDEFINED;
    goto L_do_call;
}

L_call_this: {
    callDst = A_OF(w); callReg = B_OF(w); callArgStart = (uint8_t)(callReg + 2u);
    callArgc = C_OF(w); callCallee = regs[callReg]; callThis = regs[callReg + 1];
    goto L_do_call;
}

L_do_call: {
    uint8_t dst = callDst, argStart = callArgStart, argc = callArgc;
    uint64_t callee = callCallee, thisVal = callThis;
    if (vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) { vm->entryFp = prevEntry; return CH_DISPATCH_BUDGET; }
    }
    if (__builtin_expect(ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr; memcpy(&hdr, vm->cageBase + clOff, sizeof(hdr));
        if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0, 0)) goto L_call_slow;
        uint32_t calleeFnId = hdr.extra;
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        if (__builtin_expect(cfm->pad1 != (uint16_t)vm->padFast, 0)) goto L_call_slow;
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + cfm->numRegs > vm->regEnd, 0)) {
            vm->exception = CH_ETAG_UNDEFINED; goto L_unwind_throw;
        }
        uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
        for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = regs[argStart + i];
        for (uint32_t i = copyCount; i < cfm->numRegs; i++) newRegs[i] = CH_ETAG_UNDEFINED;
        nxt->savedIp = ip; nxt->savedRegs = regs; nxt->savedIcs = ics; nxt->regs = newRegs;
        nxt->argPtr = &regs[argStart]; nxt->fnId = calleeFnId; nxt->closure = clOff;
        nxt->thisVal = thisVal; nxt->newTarget = CH_ETAG_UNDEFINED;
        nxt->argc = argc; nxt->dstReg = dst; nxt->tryDepth = 0;
        if (cfm->aotFn != NULL) {
            if (vm->aotDepth >= CH_AOT_MAX_DEPTH) { vm->exception = CH_ETAG_UNDEFINED; goto L_unwind_throw; }
            vm->fp = nxt; vm->curIp = ip; vm->aotDepth++;
            uint64_t aotRet = CH_ETAG_UNDEFINED;
            int32_t st = cfm->aotFn(vm, nxt, &aotRet);
            vm->aotDepth--; vm->fp = fp;
            HANDLE_STATUS(st);
            regs[dst] = aotRet; DISPATCH();
        }
        fp = nxt; vm->fp = fp; fm = cfm; ip = cfm->code; regs = newRegs; ics = cfm->ics; consts = cfm->consts;
        DISPATCH();
    }
    if (ch_is_object(callee) && vm->jsiHostCallFast != NULL) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr; memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 && hdr.extra < vm->jsiHostFnCount) {
                void *ctx = vm->jsiHostFnCtxs[hdr.extra];
                if (ctx != NULL) {
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t out = CH_ETAG_UNDEFINED;
                    HANDLE_STATUS(vm->jsiHostCallFast(vm, ctx, thisVal, &regs[argStart], argc, &out));
                    cage = vm->cageBase; fm = &vm->funcs[fp->fnId]; regs[dst] = out; DISPATCH();
                }
            }
        }
    }
    if (argc == 1u) {
        uint64_t pushRet = CH_ETAG_UNDEFINED;
        if (ch_try_array_push_1_fast(vm, cage, callee, thisVal, regs[argStart], &pushRet)) { regs[dst] = pushRet; DISPATCH(); }
    }
L_call_slow:
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_call_native(vm, callee, thisVal, &regs[argStart], argc, &out));
    cage = vm->cageBase; fm = &vm->funcs[fp->fnId]; regs[dst] = out; DISPATCH();
}

L_call_method: {
    uint32_t ext = *ip++; uint32_t atomId = ext & 0xffffu, icIdx = ext >> 16;
    callDst = A_OF(w); callReg = B_OF(w); callArgStart = (uint8_t)(callReg + 1u);
    callArgc = C_OF(w); callThis = regs[callReg]; callCallee = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0; ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, vm->cageBase, vm->picEpoch, callThis, ic, &callCallee, &accFnId);
    if (__builtin_expect(hit != 1, 0)) {
        ch_sync_before_slow(vm, fp, ip);
        if (hit == 2) { HANDLE_STATUS(ch_slow_call_native_id(vm, accFnId, callThis, NULL, 0, &callCallee)); }
        else { HANDLE_STATUS(ch_slow_get_prop(vm, callThis, atomId, ic, &callCallee)); }
        callThis = regs[callReg];
    }
    goto L_do_call;
}

L_construct: {
    uint8_t dst = A_OF(w), calleeReg = B_OF(w), argc = C_OF(w);
    ch_sync_before_slow(vm, fp, ip); uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_construct(vm, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    regs[dst] = out; DISPATCH();
}

L_typeof:
    regs[A_OF(w)] = ch_typeof_fast(vm, vm->cageBase, regs[B_OF(w)]);
    DISPATCH();

L_ret: {
    uint64_t retVal = regs[A_OF(w)];
    if (fp == entryFp) { *outRet = retVal; vm->entryFp = prevEntry; return CH_DISPATCH_OK; }
    uint8_t dst = fp->dstReg; ip = fp->savedIp; regs = fp->savedRegs; ics = fp->savedIcs;
    fp--; vm->fp = fp; fm = &vm->funcs[fp->fnId]; consts = fm->consts; regs[dst] = retVal;
    DISPATCH();
}

L_enter_try:
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        ChTryHandler *h = &fp->tryStack[fp->tryDepth++];
        h->excReg = A_OF(w); h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(w));
    }
    DISPATCH();

L_leave_try:
    if (fp->tryDepth > 0) fp->tryDepth--;
    DISPATCH();

L_throw:
    vm->exception = regs[A_OF(w)];
    goto L_unwind_throw;

L_unwind_throw:
    while (1) {
        if (fp->tryDepth > 0) {
            if (__builtin_expect(vm->hasFuelLimit != 0, 0)) {
                vm->fuelSpent++;
                if (--vm->fuelBudgetLeft <= 0) { vm->fp = fp; vm->curIp = ip; vm->entryFp = prevEntry; return CH_DISPATCH_BUDGET; }
            }
            ChTryHandler h = fp->tryStack[--fp->tryDepth];
            regs[h.excReg] = vm->exception; ip = fm->code + h.catchPc; DISPATCH();
        }
        if (fp == entryFp) { vm->entryFp = prevEntry; return CH_DISPATCH_THROW; }
        ip = fp->savedIp; regs = fp->savedRegs; ics = fp->savedIcs;
        fp--; vm->fp = fp; fm = &vm->funcs[fp->fnId]; consts = fm->consts;
    }

L_inc_reg: {
    uint8_t a = A_OF(w); uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) { regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0); DISPATCH(); }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED; ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_INC_REG, v, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase; regs[a] = out; DISPATCH();
    }
    double n; ch_sync_before_slow(vm, fp, ip); HANDLE_STATUS(ch_slow_to_number(vm, v, &n));
    regs[a] = ch_f64_to_u64(n + 1.0); DISPATCH();
}

L_load_this: {
    uint32_t kind = B_OF(w); uint64_t tv;
    if (__builtin_expect(kind == 3, 0)) tv = fp->newTarget;
    else if (__builtin_expect(kind == 2, 0)) tv = CH_PTAG_CLOSURE | (uint64_t)fp->closure;
    else {
        tv = fp->thisVal;
        if (kind == 0) {
            if (__builtin_expect(tv == CH_ETAG_UNDEFINED || tv == CH_ETAG_NULL, 0)) tv = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
            else if (__builtin_expect(!ch_is_object(tv) && !ch_is_closure(tv), 0)) {
                ch_sync_before_slow(vm, fp, ip); uint64_t boxed = CH_ETAG_UNDEFINED;
                HANDLE_STATUS(ch_slow_box_this(vm, tv, &boxed));
                cage = vm->cageBase; fp->thisVal = boxed; tv = boxed;
            }
        }
    }
    regs[A_OF(w)] = tv; DISPATCH();
}

L_instanceof: {
    ch_sync_before_slow(vm, fp, ip);
    int32_t ioRes = ch_slow_instance_of(vm, regs[B_OF(w)], regs[C_OF(w)]);
    if (__builtin_expect(ioRes < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = ioRes ? CH_ETAG_TRUE : CH_ETAG_FALSE; cage = vm->cageBase; DISPATCH();
}

L_set_proto:
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(ch_slow_set_proto(vm, regs[A_OF(w)], regs[B_OF(w)]));
    DISPATCH();

L_super_init: {
    ch_sync_before_slow(vm, fp, ip); uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_super_init(vm, regs[B_OF(w)], regs[C_OF(w)], &out));
    regs[A_OF(w)] = out; DISPATCH();
}

L_load_arguments: {
    uint8_t dst = A_OF(w); uint16_t restStart = BX_OF(w);
    ch_sync_before_slow(vm, fp, ip); uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(ch_slow_new_arguments(vm, fp, (uint32_t)restStart, &out));
    regs[dst] = out; DISPATCH();
}

L_bit_not: {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) { regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(lb)))); DISPATCH(); }
    ch_sync_before_slow(vm, fp, ip);
    if (ch_may_be_bigint(lb)) {
        uint64_t out = CH_ETAG_UNDEFINED; HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase; regs[A_OF(w)] = out; DISPATCH();
    }
    double ln; HANDLE_STATUS(ch_slow_to_number(vm, lb, &ln));
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln))); DISPATCH();
}

L_dec_reg: {
    uint8_t a = A_OF(w); uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) { regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) - 1.0); DISPATCH(); }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED; ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_binary_op(vm, CH_OP_DEC_REG, v, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase; regs[a] = out; DISPATCH();
    }
    double n; ch_sync_before_slow(vm, fp, ip); HANDLE_STATUS(ch_slow_to_number(vm, v, &n));
    regs[a] = ch_f64_to_u64(n - 1.0); DISPATCH();
}

#undef DISPATCH
#undef HANDLE_STATUS
}

#endif /* CH_HAVE_TAIL_DISPATCH */
