/*
 * Chamois Computed-Goto Bytecode Interpreter (Dispatch.c)
 *
 * Handwritten single-source C dispatch kernel applying the key Hermes/ibex3 lessons:
 *   - Computed-goto threaded dispatch
 *   - In-loop JS -> JS calls on a single contiguous register stack (zero-copy register window)
 *   - Transparent mixed-mode dispatch into C11 AOT functions (FuncMeta.aotFn)
 *   - Razor-thin 4-entry PIC hit paths (all extra checks sit behind cache misses)
 *   - Direct in-place execution of 32-bit instruction words (zero load-time rewriting)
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
    HANDLE_STATUS(vm->ops.loadStr(vm, idx, &out));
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
    HANDLE_STATUS(vm->ops.add(vm, lb, rb, &out));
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
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_SUB, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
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
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_MUL, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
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
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_DIV, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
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
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_MOD, lb, rb, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l, r;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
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
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double l;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    regs[A_OF(w)] = ch_f64_to_u64(-l);
    DISPATCH();
}

L_not:
    regs[A_OF(w)] = ch_inline_truthy(vm, regs[B_OF(w)]) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    DISPATCH();

L_bit_and: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_AND, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) & ch_f64_to_i32(r)));
    DISPATCH();
}

L_bit_or: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_OR, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) | ch_f64_to_i32(r)));
    DISPATCH();
}

L_bit_xor: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_XOR, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) ^ ch_f64_to_i32(r)));
    DISPATCH();
}

L_shl: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_SHL, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    int32_t res = (int32_t)((uint32_t)ch_f64_to_i32(l) << shift);
    regs[A_OF(w)] = ch_f64_to_u64((double)res);
    DISPATCH();
}

L_shr: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_SHR, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_i32(l) >> shift));
    DISPATCH();
}

L_ushr: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        l = ch_u64_to_f64(lb);
        r = ch_u64_to_f64(rb);
    } else {
        ch_sync_before_slow(vm, fp, ip);
        if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_USHR, lb, rb, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
        HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    }
    uint32_t shift = ch_f64_to_u32(r) & 31u;
    regs[A_OF(w)] = ch_f64_to_u64((double)(ch_f64_to_u32(l) >> shift));
    DISPATCH();
}

L_lt: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) < ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLt(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_le: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) <= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLe(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_gt: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) > ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    int32_t st = vm->ops.binaryOp(vm, CH_OP_GT, lb, rb, &out);
    HANDLE_STATUS(st);
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_ge: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) >= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    int32_t st = vm->ops.binaryOp(vm, CH_OP_GE, lb, rb, &out);
    HANDLE_STATUS(st);
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_eq: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_neq: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    DISPATCH();
}

L_strict_eq: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_TRUE;
        DISPATCH();
    }
    if (ch_is_string(lb) && ch_is_string(rb)) {
        regs[A_OF(w)] = ch_str_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    if (__builtin_expect(ch_is_cell(lb) && ch_is_cell(rb), 0)) {
        regs[A_OF(w)] = ch_bigint_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_FALSE;
    DISPATCH();
}

L_strict_neq: {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_FALSE;
        DISPATCH();
    }
    if (ch_is_string(lb) && ch_is_string(rb)) {
        regs[A_OF(w)] = ch_str_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        DISPATCH();
    }
    if (__builtin_expect(ch_is_cell(lb) && ch_is_cell(rb), 0)) {
        regs[A_OF(w)] = ch_bigint_eq_fast(vm->cageBase, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_TRUE;
    DISPATCH();
}

L_jmp: {
    int16_t off = SBX_OF(w);
    if (off < 0 && vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            vm->entryFp = prevEntry;
            return CH_DISPATCH_BUDGET;
        }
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
            if (--vm->fuelBudgetLeft <= 0) {
                vm->entryFp = prevEntry;
                return CH_DISPATCH_BUDGET;
            }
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
            if (--vm->fuelBudgetLeft <= 0) {
                vm->entryFp = prevEntry;
                return CH_DISPATCH_BUDGET;
            }
        }
        ip += off;
    }
    DISPATCH();
}

L_new_object: {
    uint8_t a = A_OF(w);
    uint8_t cap = B_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_object_fast(vm, cap, &out), 1)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newObject(vm, cap, &out));
    regs[a] = out;
    DISPATCH();
}

L_new_array: {
    uint8_t a = A_OF(w);
    uint8_t len = B_OF(w);
    uint8_t elemKind = C_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_array_fast(vm, len, elemKind, &out), 1)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newArray(vm, len, elemKind, &out));
    regs[a] = out;
    DISPATCH();
}

L_get_prop: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[B_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId);
    if (__builtin_expect(hit == 1, 1)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, NULL, 0, &out));
    } else {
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
                        HANDLE_STATUS(vm->jsiHostObjGetFast(vm, ctx, globalAtom, &out));
                        cage = vm->cageBase;
                        if (out == CH_ETAG_UNDEFINED) {
                            uint64_t curObj = regs[B_OF(w)];
                            if (ch_is_object(curObj)) {
                                ChJsiHostObjectCell hoc;
                                memcpy(&hoc, cage + ch_as_ptr(curObj), sizeof(hoc));
                                if (hoc.proto != 0) {
                                    HANDLE_STATUS(vm->ops.getProtoProp(vm, curObj, hoc.proto, atomId, &out));
                                    cage = vm->cageBase;
                                }
                            }
                        }
                        regs[A_OF(w)] = out;
                        DISPATCH();
                    }
                }
            }
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.getProp(vm, obj, atomId, ic, &out));
    }
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_prop: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_set_prop_fast(vm, vm->picEpoch, obj, val, ic, &accFnId);
    if (__builtin_expect(hit == 1, 1)) {
        DISPATCH();
    }
    if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, &val, 1, &ignored));
    } else {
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
                        HANDLE_STATUS(vm->jsiHostObjSetFast(vm, ctx, globalAtom, val));
                        cage = vm->cageBase;
                        DISPATCH();
                    }
                }
            }
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.setProp(vm, obj, atomId | ((uint32_t)C_OF(w) << 31), val, ic));
    }
    cage = vm->cageBase;
    DISPATCH();
}

L_get_elem: {
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_get_elem_fast(vm, cage, obj, key, &out), 1)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.getElem(vm, obj, key, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_elem: {
    uint64_t obj = regs[A_OF(w)];
    uint64_t key = regs[B_OF(w)];
    uint64_t val = regs[C_OF(w)];
    if (__builtin_expect(ch_set_elem_fast(vm, obj, key, val), 1)) {
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.setElem(vm, obj, key, val));
    cage = vm->cageBase;
    DISPATCH();
}

L_get_length: {
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                DISPATCH();
            }
            if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, off));
                DISPATCH();
            }
        }
    } else if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.flags & CH_FLAG_ASCII, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                DISPATCH();
            }
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_string_utf16_len(cage, off));
            DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(vm->ops.getLength(vm, obj, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_array_push: {
    if (__builtin_expect(ch_array_push_fast(vm, regs[A_OF(w)], regs[B_OF(w)]), 1)) {
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.arrayPush(vm, regs[A_OF(w)], regs[B_OF(w)]));
    DISPATCH();
}

L_new_closure: {
    uint8_t a = A_OF(w);
    uint16_t fnId = BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_closure_fast(vm, fnId, &out), 1)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newClosure(vm, fnId, &out));
    regs[a] = out;
    DISPATCH();
}

L_set_cl_upval: {
    uint64_t cl = regs[A_OF(w)];
    uint8_t idx = B_OF(w);
    uint64_t val = regs[C_OF(w)];
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.boxDouble(vm, ch_u64_to_f64(val), &sv));
        cl = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cl);
    memcpy(vm->cageBase + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    DISPATCH();
}

L_get_upval: {
    uint32_t clOff = fp->closure;
    uint8_t idx = B_OF(w);
    uint32_t sv;
    memcpy(&sv, vm->cageBase + clOff + sizeof(ChClosureCell) + (size_t)idx * 4u, 4);
    regs[A_OF(w)] = ch_unpack_sv(vm->cageBase, sv);
    DISPATCH();
}

L_new_cell: {
    uint8_t a = A_OF(w);
    uint64_t initVal = regs[B_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_cell_fast(vm, initVal, &out), 1)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newCell(vm, initVal, &out));
    regs[a] = out;
    DISPATCH();
}

L_load_cell: {
    uint32_t off = ch_as_ptr(regs[B_OF(w)]);
    uint32_t sv;
    memcpy(&sv, vm->cageBase + off + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
    }
    regs[A_OF(w)] = ch_unpack_sv(vm->cageBase, sv);
    DISPATCH();
}

L_store_cell: {
    uint64_t cellVal = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    uint8_t checkTdz = C_OF(w);
    if (checkTdz) {
        uint32_t prevSv;
        memcpy(&prevSv, vm->cageBase + ch_as_ptr(cellVal) + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) {
            uint64_t out = CH_ETAG_UNDEFINED;
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
        }
    }
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.boxDouble(vm, ch_u64_to_f64(val), &sv));
        cellVal = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cellVal);
    memcpy(vm->cageBase + off + offsetof(ChUpvalCell, slot), &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    DISPATCH();
}

L_get_global: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t out = CH_ETAG_UNDEFINED;
    ChPic4 *ic = &ics[icIdx];
    if (__builtin_expect(ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, ic, &out), 1)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
    uint32_t accFnId = 0;
    if (ch_pic_get_prop_fast(vm, cage, vm->picEpoch, gObj, ic, &out, &accFnId) == 1) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.getGlobal(vm, atomId, ic, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_global: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t val = regs[A_OF(w)];
    ChPic4 *ic = &ics[icIdx];
    if (__builtin_expect(ch_pic_set_global_fast(vm, vm->picEpoch, val, ic), 1)) {
        DISPATCH();
    }
    uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
    uint32_t accFnId = 0;
    if (ch_pic_set_prop_fast(vm, vm->picEpoch, gObj, val, ic, &accFnId) == 1) {
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.setGlobal(vm, atomId, val, ic));
    cage = vm->cageBase;
    DISPATCH();
}

/*
 * In-loop JS -> JS call with zero-copy register-window overlap and
 * transparent dispatch into AOT-compiled functions (FuncMeta.aotFn).
 */
L_call: {
    callDst = A_OF(w);
    callReg = B_OF(w);
    callArgStart = (uint8_t)(callReg + 1u);
    callArgc = C_OF(w);
    callCallee = regs[callReg];
    callThis = CH_ETAG_UNDEFINED;
    goto L_do_call;
}

L_call_this: {
    callDst = A_OF(w);
    callReg = B_OF(w);
    callArgStart = (uint8_t)(callReg + 2u);
    callArgc = C_OF(w);
    callCallee = regs[callReg];
    callThis = regs[callReg + 1];
    goto L_do_call;
}

L_do_call: {
    uint8_t dst = callDst;
    uint8_t argStart = callArgStart;
    uint8_t argc = callArgc;
    uint64_t callee = callCallee;
    uint64_t thisVal = callThis;

    if (vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            vm->entryFp = prevEntry;
            return CH_DISPATCH_BUDGET;
        }
    }

    if (__builtin_expect(ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr;
        memcpy(&hdr, vm->cageBase + clOff, sizeof(hdr));
        if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0, 0)) {
            goto L_call_slow;
        }
        uint32_t calleeFnId = hdr.extra;
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        if (__builtin_expect(cfm->pad1 != (uint16_t)vm->padFast, 0)) {
            goto L_call_slow;
        }

        ChCallFrame *nxt = fp + 1;
        /* Contiguous disjoint register window on the single VM register stack */
        uint64_t *newRegs = regs + fm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + cfm->numRegs > vm->regEnd, 0)) {
            vm->exception = CH_ETAG_UNDEFINED;
            goto L_unwind_throw;
        }
        uint32_t copyCount = argc < cfm->numRegs ? argc : cfm->numRegs;
        for (uint32_t i = 0; i < copyCount; i++) {
            newRegs[i] = regs[argStart + i];
        }
        for (uint32_t i = copyCount; i < cfm->numRegs; i++) {
            newRegs[i] = CH_ETAG_UNDEFINED;
        }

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

        /* Transparent mixed-mode dispatch: call native AOT function if compiled! */
        if (cfm->aotFn != NULL) {
            if (vm->aotDepth >= CH_AOT_MAX_DEPTH) {
                vm->exception = CH_ETAG_UNDEFINED;
                goto L_unwind_throw;
            }
            vm->fp = nxt;
            vm->curIp = ip;
            vm->aotDepth++;
            uint64_t aotRet = CH_ETAG_UNDEFINED;
            int32_t st = cfm->aotFn(vm, nxt, &aotRet);
            vm->aotDepth--;
            vm->fp = fp;
            HANDLE_STATUS(st);
            regs[dst] = aotRet;
            DISPATCH();
        }

        fp = nxt;
        vm->fp = fp;
        fm = cfm;
        ip = cfm->code;
        regs = newRegs;
        ics = cfm->ics;
        consts = cfm->consts;
        DISPATCH();
    }

    /* Direct C-to-C++ JSI HostFunction fast path (avoids C -> Swift -> C++ bounce) */
    if (ch_is_object(callee) && vm->jsiHostCallFast != NULL) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 &&
                hdr.extra < vm->jsiHostFnCount) {
                void *ctx = vm->jsiHostFnCtxs[hdr.extra];
                if (ctx != NULL) {
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t out = CH_ETAG_UNDEFINED;
                    HANDLE_STATUS(vm->jsiHostCallFast(vm, ctx, thisVal, &regs[argStart], argc, &out));
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    regs[dst] = out;
                    DISPATCH();
                }
            }
        }
    }

    /* Inline 1-arg Array.prototype.push fast path */
    if (argc == 1u) {
        uint64_t pushRet = CH_ETAG_UNDEFINED;
        if (ch_try_array_push_1_fast(vm, cage, callee, thisVal, regs[argStart], &pushRet)) {
            regs[dst] = pushRet;
            DISPATCH();
        }
    }

    /* Native Swift host function / HostCap call */
L_call_slow:
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(vm->ops.callNative(vm, callee, thisVal, &regs[argStart], argc, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = out;
    DISPATCH();
}

L_call_method: {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    callDst = A_OF(w);
    callReg = B_OF(w); /* holds receiver `this`; args in calleeReg+1..calleeReg+argc */
    callArgStart = (uint8_t)(callReg + 1u);
    callArgc = C_OF(w);
    callThis = regs[callReg];
    callCallee = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    ChPic4 *ic = &ics[icIdx];
    int hit = ch_pic_get_prop_fast(vm, vm->cageBase, vm->picEpoch, callThis, ic, &callCallee, &accFnId);
    if (__builtin_expect(hit != 1, 0)) {
        ch_sync_before_slow(vm, fp, ip);
        if (hit == 2) {
            HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, callThis, NULL, 0, &callCallee));
        } else {
            HANDLE_STATUS(vm->ops.getProp(vm, callThis, atomId, ic, &callCallee));
        }
        callThis = regs[callReg]; /* reload in case GC moved receiver */
    }
    goto L_do_call;
}

L_construct: {
    uint8_t dst = A_OF(w);
    uint8_t calleeReg = B_OF(w);
    uint8_t argc = C_OF(w);
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(vm->ops.construct(vm, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    regs[dst] = out;
    DISPATCH();
}

L_typeof: {
    regs[A_OF(w)] = ch_typeof_fast(vm, vm->cageBase, regs[B_OF(w)]);
    DISPATCH();
}

L_ret: {
    uint64_t retVal = regs[A_OF(w)];
    if (fp == entryFp) {
        *outRet = retVal;
        vm->entryFp = prevEntry;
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
    DISPATCH();
}

L_enter_try: {
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        ChTryHandler *h = &fp->tryStack[fp->tryDepth++];
        h->excReg = A_OF(w);
        h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(w));
    }
    DISPATCH();
}

L_leave_try: {
    if (fp->tryDepth > 0) {
        fp->tryDepth--;
    }
    DISPATCH();
}

L_throw: {
    vm->exception = regs[A_OF(w)];
    goto L_unwind_throw;
}

L_unwind_throw: {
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
            DISPATCH();
        }
        if (fp == entryFp) {
            vm->entryFp = prevEntry;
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

L_inc_reg: {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
        DISPATCH();
    }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_INC_REG, v, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        regs[a] = out;
        DISPATCH();
    }
    double n;
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.toNumber(vm, v, &n));
    regs[a] = ch_f64_to_u64(n + 1.0);
    DISPATCH();
}

L_load_this: {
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
                ch_sync_before_slow(vm, fp, ip);
                uint64_t boxed = CH_ETAG_UNDEFINED;
                HANDLE_STATUS(vm->ops.boxThis(vm, tv, &boxed));
                cage = vm->cageBase;
                fp->thisVal = boxed;
                tv = boxed;
            }
        }
    }
    regs[A_OF(w)] = tv;
    DISPATCH();
}

L_instanceof: {
    ch_sync_before_slow(vm, fp, ip);
    int32_t ioRes = vm->ops.instanceOf(vm, regs[B_OF(w)], regs[C_OF(w)]);
    if (__builtin_expect(ioRes < 0, 0)) {
        HANDLE_STATUS(CH_DISPATCH_THROW);
    }
    regs[A_OF(w)] = ioRes ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    cage = vm->cageBase;
    DISPATCH();
}

L_set_proto: {
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.setProto(vm, regs[A_OF(w)], regs[B_OF(w)]));
    DISPATCH();
}

L_super_init: {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(vm->ops.superInit(vm, regs[B_OF(w)], regs[C_OF(w)], &out));
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_load_arguments: {
    uint8_t dst = A_OF(w);
    uint16_t restStart = BX_OF(w);
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(vm->ops.newArguments(vm, fp, (uint32_t)restStart, &out));
    regs[dst] = out;
    DISPATCH();
}

L_bit_not: {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(lb))));
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (ch_may_be_bigint(lb)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    double ln;
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &ln));
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln)));
    DISPATCH();
}

L_dec_reg: {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) - 1.0);
        DISPATCH();
    }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_DEC_REG, v, CH_ETAG_UNDEFINED, &out));
        cage = vm->cageBase;
        regs[a] = out;
        DISPATCH();
    }
    double n;
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.toNumber(vm, v, &n));
    regs[a] = ch_f64_to_u64(n - 1.0);
    DISPATCH();
}

#undef DISPATCH
#undef HANDLE_STATUS
}
