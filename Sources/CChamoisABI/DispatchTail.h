/*
 * Chamois Tail-Call Bytecode Dispatch (DispatchTail.h)
 *
 * Included privately by Dispatch.c when CH_HAVE_TAIL_DISPATCH is enabled (Clang
 * arm64 / x86_64 with __attribute__((preserve_none)) and __attribute__((musttail))).
 *
 * Every hot opcode handler is an independent preserve_none function with 9 pinned
 * register arguments (vm, fp, fm, ip, regs, ics, cage, tbl, w) and zero non-tail
 * calls on its fast path, yielding a 0-byte stack frame and zero register spills.
 * All cold slow paths live in separate noinline cold preserve_none tail callees.
 */

typedef int32_t (*ChTcHandler)(
    ChVmState *vm,
    ChCallFrame *fp,
    ChFuncMeta *fm,
    const uint32_t *ip,
    uint64_t *regs,
    ChPic4 *ics,
    uint8_t *cage,
    const void *tbl,
    uint32_t w
) CH_PRESERVE_NONE;

#define CH_TC_PARAMS \
    ChVmState *vm, ChCallFrame *fp, ChFuncMeta *fm, const uint32_t *ip, \
    uint64_t *regs, ChPic4 *ics, uint8_t *cage, const void *tbl, uint32_t w

#define CH_TC_ARGS vm, fp, fm, ip, regs, ics, cage, tbl, w

#if defined(__aarch64__) || defined(_M_ARM64)
#  define CH_TC_ALIGN __attribute__((aligned(32)))
#else
#  define CH_TC_ALIGN __attribute__((aligned(16)))
#endif

#define CH_TC_DISPATCH() do { \
    w = *ip++; \
    const ChTcHandler *_t = (const ChTcHandler *)tbl; \
    CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS); \
} while (0)

#define CH_TC_TAIL(fn) do { \
    CH_MUSTTAIL return (fn)(CH_TC_ARGS); \
} while (0)

#define CH_TC_HANDLE_STATUS(st) do { \
    int32_t _st = (st); \
    if (__builtin_expect(_st != CH_DISPATCH_OK, 0)) { \
        if (_st == CH_DISPATCH_THROW) CH_TC_TAIL(ch_tc_unwind_throw); \
        return _st; \
    } \
} while (0)

#define CH_TC_RELOAD_SLOW() do { \
    cage = vm->cageBase; \
    fm = &vm->funcs[fp->fnId]; \
    ics = fm->ics; \
} while (0)

/* Inline fast truthiness check for non-boolean values that avoids calling ch_inline_truthy.
 * Returns: 0 = falsy, 1 = truthy, -1 = string/BigInt (caller tail-calls slow path). */
static inline __attribute__((always_inline)) int ch_tc_fast_truthy(uint64_t v) {
    if (v < CH_FIRST_TAG_BITS) {
        double d = ch_u64_to_f64(v);
        return (d != 0.0 && d == d) ? 1 : 0;
    }
    if (v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL || v == CH_ETAG_FALSE) return 0;
    if (v == CH_ETAG_TRUE || ch_is_object(v) || ch_is_closure(v)) return 1;
    return -1;
}

/* Pure-register arg copy + NEON/unrolled undefined fill for hot JS -> JS calls. */
static inline __attribute__((always_inline)) void ch_tc_init_call_regs(
    uint64_t *newRegs,
    const uint64_t *argSrc,
    uint32_t copyCount,
    uint32_t calleeRegs
) {
    uint64_t *dstp = newRegs;
    const uint64_t *srcp = argSrc;
    if (__builtin_expect(copyCount != 0u, 1)) {
        if (__builtin_expect(copyCount <= 4u, 1)) {
            dstp[0] = srcp[0];
            if (copyCount >= 2u) dstp[1] = srcp[1];
            if (copyCount >= 3u) dstp[2] = srcp[2];
            if (copyCount == 4u) dstp[3] = srcp[3];
            dstp += copyCount;
        } else {
            uint64_t *const copyEnd = newRegs + copyCount;
            while (dstp < copyEnd) {
                __asm__("" : "+r"(dstp));
                *dstp++ = *srcp++;
            }
        }
    }
    uint32_t fillCount = calleeRegs - copyCount;
    if (__builtin_expect(fillCount != 0u, 1)) {
        uint64_t undefBits = CH_ETAG_UNDEFINED;
        __asm__("" : "+r"(undefBits));
        while (fillCount >= 4u) {
            __asm__("" : "+r"(dstp));
            dstp[0] = undefBits;
            dstp[1] = undefBits;
            dstp[2] = undefBits;
            dstp[3] = undefBits;
            dstp += 4;
            fillCount -= 4u;
        }
        if (fillCount >= 2u) {
            dstp[0] = undefBits;
            dstp[1] = undefBits;
            dstp += 2;
            fillCount -= 2u;
        }
        if (fillCount != 0u) {
            *dstp = undefBits;
        }
    }
}

/* Forward declarations of canonical handlers and shared cold helpers */
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_unwind_throw(CH_TC_PARAMS);
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_stack_overflow(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_backedge_slow(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_ret_construct(CH_TC_PARAMS);

static CH_PRESERVE_NONE int32_t ch_tc_nop(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_const(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_int(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_imm(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_str(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_move(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_add(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_sub(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_mul(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_div(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_mod(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_neg(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_not(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_bit_and(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_bit_or(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_bit_xor(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_shl(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_shr(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_ushr(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_lt(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_le(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_gt(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_ge(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_eq(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_neq(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_strict_eq(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_strict_neq(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_jmp(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_jmp_false(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_jmp_true(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_object(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_array(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_get_prop(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_set_prop(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_get_elem(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_set_elem(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_get_length(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_array_push(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_closure(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_set_cl_upval(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_get_upval(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_cell(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_cell(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_store_cell(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_get_global(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_set_global(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_call(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_call_method(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_construct(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_typeof(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_ret(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_microtask_next(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_throw(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_enter_try(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_leave_try(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_inc_reg(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_this(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_instanceof(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_set_proto(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_super_init(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_load_arguments(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_bit_not(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_dec_reg(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_call_this(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_switch_int(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_switch_str(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_obj_buf(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_new_arr_buf(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_tail_call(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_x_iter_step(CH_TC_PARAMS);

/* ---- Shared cold exception unwind & backward-jump OSR/fuel/debug ---- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_unwind_throw(CH_TC_PARAMS) {
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u &&
            vm->exceptionPauseMode != CH_DEBUG_EXC_NONE &&
            vm->exceptionPauseReported == 0u, 0)) {
        /* A frame that stays in raw code keeps its ip (see ch_ip_in_code). */
        const int dbgInCode = fm->code != NULL && ch_ip_in_code(fm, ip);
        const ptrdiff_t dbgPc = dbgInCode ? (ip - fm->code) : 0;
        ch_handle_exception_debug_event(vm, fp, ip);
        CH_TC_RELOAD_SLOW();
        if (dbgInCode && fm->code != NULL) ip = fm->code + dbgPc;
    }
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
            vm->exceptionPauseReported = 0u;
            /* The catch block runs in the code that the function has now, so it needs the ICs of
             * that code. `ics` is NULL here when the frame started in the cold tier. */
            ip = fm->code + h.catchPc;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        if (fp == vm->entryFp) {
            if (__builtin_expect(vm->dispatchOutRet == NULL, 0)) {
                if (vm->microtaskCurSwallow != 0u) {
                    vm->exception = CH_ETAG_UNDEFINED;
                    CH_TC_TAIL(ch_tc_microtask_next);
                }
                vm->microtaskDrainCount++;
            }
            return CH_DISPATCH_THROW;
        }
        ip = fp->savedIp;
        regs = fp->savedRegs;
        ics = fp->savedIcs;
        fp--;
        vm->fp = fp;
        fm = &vm->funcs[fp->fnId];
    }
}

/* Entered with `ip` already adjusted by `SBX_OF(w)` (the backward branch target). */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_backedge_slow(CH_TC_PARAMS) {
    if (vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            return CH_DISPATCH_BUDGET;
        }
    }
    if (__builtin_expect(vm->debugFlags != 0u, 0)) {
        const ptrdiff_t dbgPc = ip - fm->code;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(ch_handle_debug_event(vm, fp, ip, CH_DEBUG_EVENT_LOOP));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ics = fm->ics;
        ip = fm->code + dbgPc;
    }
    if (__builtin_expect((fm->pad0 & CH_FUNC_FLAG_COLD) != 0, 0)) {
        const ptrdiff_t targetPc = ip - fm->code;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 1u));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ics = fm->ics;
        ip = fm->code + targetPc;
    }
    CH_TC_DISPATCH();
}

/* ---- Loads & moves ---- */

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_stack_overflow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.stackOverflow(vm));
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_nop_debug(CH_TC_PARAMS) {
    const ptrdiff_t dbgPc = ip - fm->code;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(ch_handle_debug_marker(vm, fp, ip, A_OF(w)));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    ics = fm->ics;
    ip = fm->code + dbgPc;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_nop(CH_TC_PARAMS) {
    if (__builtin_expect(A_OF(w) != 0u && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_nop_debug);
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_const(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_f64_to_u64_nonan(fm->consts[BX_OF(w)]);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_int(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)SBX_OF(w));
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_imm(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_interp_imm_value(B_OF(w));
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_load_str_slow(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint16_t idx = BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_interp_load_mapped_str(vm, fm, idx, &out)) {
        regs[a] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.loadStr(vm, idx, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[a] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_str(CH_TC_PARAMS) {
    uint16_t idx = BX_OF(w);
    if (__builtin_expect(fm->strPool != NULL && idx < fm->numStrings, 1)) {
        uint64_t sv = fm->strPool[idx];
        if (__builtin_expect(sv != 0u, 1)) {
            regs[A_OF(w)] = sv;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_load_str_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_move(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    CH_TC_DISPATCH();
}

/* ---- Arithmetic & unary ---- */

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_add_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_concat_str_fast(vm, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    double l, r;
    if (ch_try_prim_to_number(lb, &l) && ch_try_prim_to_number(rb, &r)) {
        regs[A_OF(w)] = ch_f64_to_u64(l + r);
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.add(vm, lb, rb, &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_add(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) + ch_u64_to_f64(rb));
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_add_slow);
}

#define CH_TC_BIN_ARITH(NAME, OP_CODE, OPER) \
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_##NAME##_slow(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    double l, r; \
    if (__builtin_expect(ch_try_prim_to_number(lb, &l) && ch_try_prim_to_number(rb, &r), 1)) { \
        regs[A_OF(w)] = ch_f64_to_u64(l OPER r); \
        CH_TC_DISPATCH(); \
    } \
    ch_sync_before_slow(vm, fp, ip); \
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) { \
        uint64_t out = CH_ETAG_UNDEFINED; \
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, (OP_CODE), lb, rb, &out)); \
        CH_TC_RELOAD_SLOW(); \
        regs[A_OF(w)] = out; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l)); \
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r)); \
    CH_TC_RELOAD_SLOW(); \
    regs[A_OF(w)] = ch_f64_to_u64(l OPER r); \
    CH_TC_DISPATCH(); \
} \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_##NAME(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) OPER ch_u64_to_f64(rb)); \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_TAIL(ch_tc_##NAME##_slow); \
}

CH_TC_BIN_ARITH(sub, CH_OP_SUB, -)
CH_TC_BIN_ARITH(mul, CH_OP_MUL, *)
CH_TC_BIN_ARITH(div, CH_OP_DIV, /)
#undef CH_TC_BIN_ARITH

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_mod_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if (__builtin_expect(ch_try_prim_to_number(lb, &l) && ch_try_prim_to_number(rb, &r), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(fmod(l, r));
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_MOD, lb, rb, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = ch_f64_to_u64(fmod(l, r));
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_mod(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        const double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
        if ((lb >> 63) == 0 && l < 2147483648.0 && r >= 1.0 && r < 2147483648.0) {
            const int32_t li = (int32_t)l, ri = (int32_t)r;
            if ((double)li == l && (double)ri == r) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(li % ri));
                CH_TC_DISPATCH();
            }
        }
    }
    CH_TC_TAIL(ch_tc_mod_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_neg_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    double l;
    if (__builtin_expect(ch_try_prim_to_number(lb, &l), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(-l);
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (__builtin_expect(ch_may_be_bigint(lb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = ch_f64_to_u64(-l);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_neg(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(-ch_u64_to_f64(lb));
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_neg_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_not_slow(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_inline_truthy(vm, regs[B_OF(w)]) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_not(CH_TC_PARAMS) {
    int t = ch_tc_fast_truthy(regs[B_OF(w)]);
    if (__builtin_expect(t >= 0, 1)) {
        regs[A_OF(w)] = t ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_not_slow);
}

/* ---- Bitwise & shift ops ---- */

#define CH_TC_BITOP(NAME, OP_CODE, FAST_EXPR, SLOW_EXPR) \
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_##NAME##_slow(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    double l, r; \
    if (__builtin_expect(ch_try_prim_to_number(lb, &l) && ch_try_prim_to_number(rb, &r), 1)) { \
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(SLOW_EXPR)); \
        CH_TC_DISPATCH(); \
    } \
    ch_sync_before_slow(vm, fp, ip); \
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) { \
        uint64_t out = CH_ETAG_UNDEFINED; \
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, (OP_CODE), lb, rb, &out)); \
        CH_TC_RELOAD_SLOW(); \
        regs[A_OF(w)] = out; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l)); \
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r)); \
    CH_TC_RELOAD_SLOW(); \
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(SLOW_EXPR)); \
    CH_TC_DISPATCH(); \
} \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_##NAME(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb)); \
        const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb)); \
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(FAST_EXPR)); \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_TAIL(ch_tc_##NAME##_slow); \
}

CH_TC_BITOP(bit_and, CH_OP_BIT_AND, li & ri, ch_f64_to_i32(l) & ch_f64_to_i32(r))
CH_TC_BITOP(bit_or,  CH_OP_BIT_OR,  li | ri, ch_f64_to_i32(l) | ch_f64_to_i32(r))
CH_TC_BITOP(bit_xor, CH_OP_BIT_XOR, li ^ ri, ch_f64_to_i32(l) ^ ch_f64_to_i32(r))
CH_TC_BITOP(shl,     CH_OP_SHL,     (int32_t)((uint32_t)li << ((uint32_t)ri & 31u)), (int32_t)((uint32_t)ch_f64_to_i32(l) << (ch_f64_to_u32(r) & 31u)))
CH_TC_BITOP(shr,     CH_OP_SHR,     li >> ((uint32_t)ri & 31u), ch_f64_to_i32(l) >> (ch_f64_to_u32(r) & 31u))
CH_TC_BITOP(ushr,    CH_OP_USHR,    (uint32_t)li >> ((uint32_t)ri & 31u), ch_f64_to_u32(l) >> (ch_f64_to_u32(r) & 31u))
#undef CH_TC_BITOP

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bit_not_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    double ln;
    if (__builtin_expect(ch_try_prim_to_number(lb, &ln), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln)));
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    if (ch_may_be_bigint(lb)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, lb, &ln));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln)));
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bit_not(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_interp_to_i32(ch_u64_to_f64(lb))));
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_bit_not_slow);
}

/* ---- Relational & equality comparisons ---- */

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_lt_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLt(vm, regs[B_OF(w)], regs[C_OF(w)]);
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect(cr < 0, 0)) CH_TC_TAIL(ch_tc_unwind_throw);
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_lt(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) < ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_lt_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_le_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLe(vm, regs[B_OF(w)], regs[C_OF(w)]);
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect(cr < 0, 0)) CH_TC_TAIL(ch_tc_unwind_throw);
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_le(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) <= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_le_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_gt_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_GT, regs[B_OF(w)], regs[C_OF(w)], &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_gt(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) > ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_gt_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_ge_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_FALSE;
    CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_GE, regs[B_OF(w)], regs[C_OF(w)], &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_ge(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) >= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_ge_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_eq_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    const int eq = ch_interp_loose_eq(cage, lb, rb);
    if (eq >= 0) {
        regs[A_OF(w)] = eq ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect(cr < 0, 0)) CH_TC_TAIL(ch_tc_unwind_throw);
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_eq(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_eq_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_neq_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    const int eq = ch_interp_loose_eq(cage, lb, rb);
    if (eq >= 0) {
        regs[A_OF(w)] = eq ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect(cr < 0, 0)) CH_TC_TAIL(ch_tc_unwind_throw);
    regs[A_OF(w)] = cr ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_neq(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_neq_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_strict_eq_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (ch_is_string(lb) && ch_is_string(rb)) {
        regs[A_OF(w)] = ch_str_eq_fast(cage, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb)) {
        regs[A_OF(w)] = ch_bigint_eq_fast(cage, lb, rb) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_strict_eq(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (ch_is_number(lb) && ch_is_number(rb)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_TRUE;
        CH_TC_DISPATCH();
    }
    if (__builtin_expect((ch_is_string(lb) && ch_is_string(rb)) || (ch_is_cell(lb) && ch_is_cell(rb)), 0)) {
        CH_TC_TAIL(ch_tc_strict_eq_slow);
    }
    regs[A_OF(w)] = CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_strict_neq_slow(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (ch_is_string(lb) && ch_is_string(rb)) {
        regs[A_OF(w)] = ch_str_eq_fast(cage, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb)) {
        regs[A_OF(w)] = ch_bigint_eq_fast(cage, lb, rb) ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        CH_TC_DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_TRUE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_strict_neq(CH_TC_PARAMS) {
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    if (ch_is_number(lb) && ch_is_number(rb)) {
        regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (lb == rb) {
        regs[A_OF(w)] = CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (__builtin_expect((ch_is_string(lb) && ch_is_string(rb)) || (ch_is_cell(lb) && ch_is_cell(rb)), 0)) {
        CH_TC_TAIL(ch_tc_strict_neq_slow);
    }
    regs[A_OF(w)] = CH_ETAG_TRUE;
    CH_TC_DISPATCH();
}

/* ---- Control flow ---- */

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_jmp(CH_TC_PARAMS) {
    int16_t off = SBX_OF(w);
    ip += off;
    if (__builtin_expect(off < 0 && ((vm->hasFuelLimit | vm->debugFlags | (fm->pad0 & CH_FUNC_FLAG_COLD)) != 0u), 0)) {
        CH_TC_TAIL(ch_tc_backedge_slow);
    }
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_jmp_false_slow(CH_TC_PARAMS) {
    if (!ch_inline_truthy(vm, regs[A_OF(w)])) {
        int16_t off = SBX_OF(w);
        ip += off;
        if (off < 0) CH_TC_TAIL(ch_tc_backedge_slow);
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_jmp_false(CH_TC_PARAMS) {
    uint64_t v = regs[A_OF(w)];
    uint64_t boolBits = v ^ CH_ETAG_FALSE;
    int truthy;
    if (__builtin_expect(boolBits <= 1u, 1)) {
        truthy = (int)boolBits;
    } else {
        truthy = ch_tc_fast_truthy(v);
        if (__builtin_expect(truthy < 0, 0)) CH_TC_TAIL(ch_tc_jmp_false_slow);
    }
    if (!truthy) {
        int16_t off = SBX_OF(w);
        ip += off;
        if (__builtin_expect(off < 0 && ((vm->hasFuelLimit | vm->debugFlags | (fm->pad0 & CH_FUNC_FLAG_COLD)) != 0u), 0)) {
            CH_TC_TAIL(ch_tc_backedge_slow);
        }
    }
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_jmp_true_slow(CH_TC_PARAMS) {
    if (ch_inline_truthy(vm, regs[A_OF(w)])) {
        int16_t off = SBX_OF(w);
        ip += off;
        if (off < 0) CH_TC_TAIL(ch_tc_backedge_slow);
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_jmp_true(CH_TC_PARAMS) {
    uint64_t v = regs[A_OF(w)];
    uint64_t boolBits = v ^ CH_ETAG_FALSE;
    int truthy;
    if (__builtin_expect(boolBits <= 1u, 1)) {
        truthy = (int)boolBits;
    } else {
        truthy = ch_tc_fast_truthy(v);
        if (__builtin_expect(truthy < 0, 0)) CH_TC_TAIL(ch_tc_jmp_true_slow);
    }
    if (truthy) {
        int16_t off = SBX_OF(w);
        ip += off;
        if (__builtin_expect(off < 0 && ((vm->hasFuelLimit | vm->debugFlags | (fm->pad0 & CH_FUNC_FLAG_COLD)) != 0u), 0)) {
            CH_TC_TAIL(ch_tc_backedge_slow);
        }
    }
    CH_TC_DISPATCH();
}

/* ---- Object / Array / Property / Element ops ---- */

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_object_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newObject(vm, B_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_object(CH_TC_PARAMS) {
    if (__builtin_expect(vm->gcStress != 0, 0)) CH_TC_TAIL(ch_tc_new_object_slow);
    const uint32_t inlineCap = B_OF(w);
    const uint32_t cap = inlineCap == 0u ? 4u : (inlineCap < 2u ? 2u : inlineCap);
    const uint32_t sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)cap * 4u) + 7u) & ~7u);
    const uint32_t off = vm->nurseryPtr;
    const uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) CH_TC_TAIL(ch_tc_new_object_slow);
    vm->nurseryPtr = next;
    uint8_t *dst = cage + off;
    ChObjectCell cell = { { CH_CELL_OBJECT, 0, (uint16_t)cap, 0 }, 0, vm->objectProto };
    memcpy(dst, &cell, sizeof(cell));
    uint8_t *slots = dst + sizeof(ChObjectCell);
    const uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
    if (__builtin_expect(cap == 4u, 1)) {
        memcpy(slots, &undef2, 8);
        memcpy(slots + 8u, &undef2, 8);
    } else if (cap == 2u) {
        memcpy(slots, &undef2, 8);
    } else {
        uint32_t i = 0;
        for (; i + 2u <= cap; i += 2u) {
            __asm__("" : "+r"(slots));
            memcpy(slots + (size_t)i * 4u, &undef2, 8);
        }
        if (i < cap) {
            uint32_t undefSv = CH_SV_UNDEFINED;
            memcpy(slots + (size_t)i * 4u, &undefSv, 4);
        }
    }
    regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)off;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_array_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newArray(vm, B_OF(w), C_OF(w), &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_array(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_array_fast(vm, B_OF(w), C_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_array_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_obj_buf_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newObjBuf(vm, BX_OF(w), &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_obj_buf(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_obj_buf_fast(vm, fm, BX_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_obj_buf_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_arr_buf_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newArrBuf(vm, BX_OF(w), &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_arr_buf(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_arr_buf_fast(vm, fm, BX_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_arr_buf_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_prop_slow(CH_TC_PARAMS) {
    uint32_t ext = *ip++;
    uint64_t obj = regs[B_OF(w)];
    uint32_t atomId = ext & 0xffffu;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(vm->jsiHostObjGetFast != NULL && ch_is_object(obj), 0)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                    if (globalAtom != 0u) {
                        ch_sync_before_slow(vm, fp, ip);
                        CH_TC_HANDLE_STATUS(vm->jsiHostObjGetFast(vm, ctx, globalAtom, &out));
                        CH_TC_RELOAD_SLOW();
                        if (out == CH_ETAG_UNDEFINED) {
                            uint64_t curObj = regs[B_OF(w)];
                            if (ch_is_object(curObj)) {
                                ChJsiHostObjectCell hoc;
                                memcpy(&hoc, cage + ch_as_ptr(curObj), sizeof(hoc));
                                if (hoc.proto != 0) {
                                    CH_TC_HANDLE_STATUS(vm->ops.getProtoProp(vm, curObj, hoc.proto, atomId, &out));
                                    CH_TC_RELOAD_SLOW();
                                }
                            }
                        }
                        regs[A_OF(w)] = out;
                        CH_TC_DISPATCH();
                    }
                }
            }
        }
    }
    ChPic4 *ic = (ics != NULL) ? &ics[ext >> 16] : NULL;
    uint32_t accFnId = 0;
    int hit = (ic != NULL) ? ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId) : 0;
    if (__builtin_expect(hit == 1, 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    if (hit == 3) {
        ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, out, obj, NULL, A_OF(w));
        if (nxt != NULL) {
            fp = nxt;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.callNative(vm, out, obj, NULL, 0, &out));
    } else if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, NULL, 0, &out));
    } else {
        if (ic != NULL && ch_interp_get_prim_method(vm, cage, vm->picEpoch, obj, ic, &out)) {
            if (OP_OF(ip[-2]) == CH_OP_GET_PROP) {
                ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_PRIM);
            }
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        const uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
        const int wasFull = (ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
                             (ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                             (ic->entries[3].kindEpoch >> 8) == vm->picEpoch);
        const int mhit = ch_mega_get_fast(vm, cage, obj, globalAtom, &out, ic);
        if (mhit == 1) {
            if (wasFull && ch_is_object(obj) && globalAtom != 0u) {
                if (ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                    ic->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                    ic->entries[0].slot = globalAtom;
                    ic->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                }
                const uint32_t prevOp = OP_OF(ip[-2]);
                if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2) {
                    ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_MEGA);
                }
            }
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        if (mhit == 3) {
            ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, out, obj, NULL, A_OF(w));
            if (nxt != NULL) {
                fp = nxt;
                vm->fp = fp;
                fm = &vm->funcs[fp->fnId];
                ip = fm->code;
                regs = fp->regs;
                ics = fm->ics;
                CH_TC_DISPATCH();
            }
            ch_sync_before_slow(vm, fp, ip);
            CH_TC_HANDLE_STATUS(vm->ops.callNative(vm, out, obj, NULL, 0, &out));
            CH_TC_RELOAD_SLOW();
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        if (ch_interp_absent_cache_hit(vm, cage, obj, globalAtom)) {
            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.getProp(vm, obj, atomId, ic, &out));
        CH_TC_RELOAD_SLOW();
        if (wasFull && ics != NULL && vm->megaGetCache != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && ch_is_object(regs[B_OF(w)])) {
            ChPic4 *ic2 = &ics[ext >> 16];
            const uint32_t prevOp = OP_OF(ip[-2]);
            const uint32_t gAtom2 = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
            if (gAtom2 != 0u) {
                if (ic2->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                    ic2->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                    ic2->entries[0].slot = gAtom2;
                    ic2->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                }
                if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2) {
                    ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_MEGA);
                }
            }
        }
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_mega(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_mega_get_own_fast(vm, cage, fm, regs[B_OF(w)], ip[0] & 0xffffu, &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_prop_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_prim(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_interp_get_prim_method(vm, cage, vm->picEpoch, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_get_prop_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_prop(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_get_prop_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_set_prop_slow(CH_TC_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    if (__builtin_expect(vm->jsiHostObjSetFast != NULL && ch_is_object(obj), 0)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
                    if (globalAtom != 0u) {
                        ch_sync_before_slow(vm, fp, ip);
                        CH_TC_HANDLE_STATUS(vm->jsiHostObjSetFast(vm, ctx, globalAtom, val));
                        CH_TC_RELOAD_SLOW();
                        CH_TC_DISPATCH();
                    }
                }
            }
        }
    }
    uint32_t accFnId = 0;
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    int hit = (ic != NULL) ? ch_pic_set_prop_fast(vm, vm->picEpoch, obj, val, ic, &accFnId) : 0;
    if (__builtin_expect(hit == 1, 1)) {
        CH_TC_DISPATCH();
    }
    if (hit == 3) {
        const uint64_t setterTarget = ch_unpack_sv(cage, accFnId);
        ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, setterTarget, obj, &val, 0);
        if (nxt != NULL) {
            fp = nxt;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        CH_TC_HANDLE_STATUS(vm->ops.callNative(vm, setterTarget, obj, &val, 1, &ignored));
    } else if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        CH_TC_HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, &val, 1, &ignored));
    } else {
        const uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
        if (ch_mega_set_fast(vm, obj, globalAtom, val, C_OF(w) != 0, ic)) {
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.setProp(vm, obj, atomId | ((uint32_t)C_OF(w) << 31), val, ic));
    }
    CH_TC_RELOAD_SLOW();
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_set_prop(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL && ch_interp_set_prop_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], &ics[ip[0] >> 16]), 1)) {
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_prop_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_elem_slow(CH_TC_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    uint64_t hitVal;
    if (__builtin_expect(ch_get_elem_fast(vm, cage, obj, key, &hitVal), 1)) {
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && ch_is_string(key) && ch_is_object(obj) &&
            OP_OF(ip[-1]) == CH_OP_GET_ELEM) {
            const uint32_t _off = ch_as_ptr(obj);
            if (_off != 0u && cage[_off] == CH_CELL_OBJECT) {
                ch_interp_quicken(fm, ip - 1, CH_XOP_GET_ELEM_BYVAL);
            }
        } else if (ch_is_number(key) && OP_OF(ip[-1]) == CH_XOP_GET_ELEM_BYVAL) {
            ch_interp_quicken(fm, ip - 1, CH_OP_GET_ELEM);
        }
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    if (ch_interp_args_read(vm, obj, 0, key, &hitVal) || ch_ascii_string_index(vm, obj, key, &hitVal)) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    if (ch_is_string(key) && ch_is_object(obj)) {
        const uint32_t oOff = ch_as_ptr(obj);
        const uint32_t kOff = ch_as_ptr(key);
        if (oOff != 0u && kOff != 0u && cage[oOff] == CH_CELL_OBJECT) {
            ChStringInlineCell ksc;
            memcpy(&ksc, cage + kOff, sizeof(ksc));
            if (ksc.header.kind == CH_CELL_STRING_INLINE &&
                (ksc.header.flags & CH_FLAG_ASCII) != 0u &&
                ksc.header.extra > 0u && ksc.pad != 0u) {
                const uint32_t cachedAtom = ksc.pad;
                const int mhit = ch_mega_get_fast(vm, cage, obj, cachedAtom, &hitVal, NULL);
                if (mhit == 1) {
                    if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && OP_OF(ip[-1]) == CH_OP_GET_ELEM) {
                        ch_interp_quicken(fm, ip - 1, CH_XOP_GET_ELEM_BYVAL);
                    }
                    regs[A_OF(w)] = hitVal;
                    CH_TC_DISPATCH();
                }
                if (mhit == 3) {
                    ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, hitVal, obj, NULL, A_OF(w));
                    if (nxt != NULL) {
                        fp = nxt;
                        vm->fp = fp;
                        fm = &vm->funcs[fp->fnId];
                        ip = fm->code;
                        regs = fp->regs;
                        ics = fm->ics;
                        CH_TC_DISPATCH();
                    }
                }
                if (ch_interp_absent_cache_hit(vm, cage, obj, cachedAtom)) {
                    if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && OP_OF(ip[-1]) == CH_OP_GET_ELEM) {
                        ch_interp_quicken(fm, ip - 1, CH_XOP_GET_ELEM_BYVAL);
                    }
                    regs[A_OF(w)] = CH_ETAG_UNDEFINED;
                    CH_TC_DISPATCH();
                }
            }
        }
    } else if (ch_is_cell(key)) {
        const uint32_t kOff = ch_as_ptr(key);
        if (kOff != 0) {
            ChCellHeader kh;
            memcpy(&kh, cage + kOff, sizeof(kh));
            if (kh.kind == CH_CELL_SYMBOL) {
                uint32_t symAtom;
                memcpy(&symAtom, cage + kOff + offsetof(ChSymbolCell, atomId), 4);
                const int mhit = ch_mega_get_fast(vm, cage, obj, symAtom, &hitVal, NULL);
                if (mhit == 1) {
                    regs[A_OF(w)] = hitVal;
                    CH_TC_DISPATCH();
                }
                if (mhit == 3) {
                    ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, hitVal, obj, NULL, A_OF(w));
                    if (nxt != NULL) {
                        fp = nxt;
                        vm->fp = fp;
                        fm = &vm->funcs[fp->fnId];
                        ip = fm->code;
                        regs = fp->regs;
                        ics = fm->ics;
                        CH_TC_DISPATCH();
                    }
                }
                if (ch_interp_absent_cache_hit(vm, cage, obj, symAtom)) {
                    regs[A_OF(w)] = CH_ETAG_UNDEFINED;
                    CH_TC_DISPATCH();
                }
            }
        }
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.getElem(vm, obj, key, &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_elem(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_get_elem_sv_array_fast(cage, regs[B_OF(w)], regs[C_OF(w)], &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_byval(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_byval_get_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)], &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_set_elem_slow(CH_TC_PARAMS) {
    uint64_t obj = regs[A_OF(w)];
    uint64_t key = regs[B_OF(w)];
    uint64_t val = regs[C_OF(w)];
    if (__builtin_expect(ch_set_elem_fast(vm, obj, key, val), 1)) {
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && ch_is_string(key) && ch_is_object(obj) &&
            OP_OF(ip[-1]) == CH_OP_SET_ELEM) {
            const uint32_t _off = ch_as_ptr(obj);
            if (_off != 0u && cage[_off] == CH_CELL_OBJECT) {
                ch_interp_quicken(fm, ip - 1, CH_XOP_SET_ELEM_BYVAL);
            }
        } else if (ch_is_number(key) && OP_OF(ip[-1]) == CH_XOP_SET_ELEM_BYVAL) {
            ch_interp_quicken(fm, ip - 1, CH_OP_SET_ELEM);
        }
        CH_TC_DISPATCH();
    }
    if (ch_interp_set_elem_append(vm, obj, key, val)) {
        CH_TC_DISPATCH();
    }
    if (ch_is_string(key)) {
        const uint32_t kOff = ch_as_ptr(key);
        if (kOff != 0u) {
            ChStringInlineCell ksc;
            memcpy(&ksc, cage + kOff, sizeof(ksc));
            if (ksc.header.kind == CH_CELL_STRING_INLINE &&
                (ksc.header.flags & CH_FLAG_ASCII) != 0u &&
                ksc.header.extra > 0u && ksc.pad != 0u &&
                ch_mega_set_fast(vm, obj, ksc.pad, val, 0, NULL)) {
                if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && ch_is_object(obj) &&
                    OP_OF(ip[-1]) == CH_OP_SET_ELEM) {
                    const uint32_t _off = ch_as_ptr(obj);
                    if (_off != 0u && cage[_off] == CH_CELL_OBJECT) {
                        ch_interp_quicken(fm, ip - 1, CH_XOP_SET_ELEM_BYVAL);
                    }
                }
                CH_TC_DISPATCH();
            }
        }
    } else if (ch_is_cell(key)) {
        const uint32_t kOff = ch_as_ptr(key);
        if (kOff != 0) {
            ChCellHeader kh;
            memcpy(&kh, cage + kOff, sizeof(kh));
            if (kh.kind == CH_CELL_SYMBOL) {
                uint32_t symAtom;
                memcpy(&symAtom, cage + kOff + offsetof(ChSymbolCell, atomId), 4);
                if (ch_mega_set_fast(vm, obj, symAtom, val, 0, NULL)) {
                    CH_TC_DISPATCH();
                }
            }
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.setElem(vm, obj, key, val));
    CH_TC_RELOAD_SLOW();
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_set_elem(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_set_elem_array_fast(cage, vm->barrierLimit, regs[A_OF(w)], regs[B_OF(w)], regs[C_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_set_elem_byval(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_byval_set_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], regs[C_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_elem_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_length_slow(CH_TC_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    if (ch_is_object(obj)) {
        uint64_t argsLen;
        if (ch_interp_args_read(vm, obj, 1, 0, &argsLen)) {
            regs[A_OF(w)] = argsLen;
            CH_TC_DISPATCH();
        }
    } else if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_string_utf16_len(cage, off));
            CH_TC_DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.getLength(vm, obj, &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_length(CH_TC_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    if (__builtin_expect(ch_is_object(obj), 1)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                CH_TC_DISPATCH();
            }
            if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
                uint32_t bufOff;
                memcpy(&bufOff, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
                if (__builtin_expect(bufOff != 0, 1)) {
                    uint8_t abFlags;
                    memcpy(&abFlags, cage + bufOff + offsetof(ChCellHeader, flags), 1);
                    if (__builtin_expect((abFlags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) == 0, 1)) {
                        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                        CH_TC_DISPATCH();
                    }
                }
            }
        }
    } else if (ch_is_string(obj)) {
        uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (__builtin_expect((hdr.flags & CH_FLAG_ASCII) != 0, 1)) {
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)hdr.extra);
                CH_TC_DISPATCH();
            }
        }
    }
    CH_TC_TAIL(ch_tc_get_length_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_array_push_slow(CH_TC_PARAMS) {
    if (__builtin_expect(ch_array_push_fast(vm, regs[A_OF(w)], regs[B_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.arrayPush(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_array_push(CH_TC_PARAMS) {
    const uint32_t r = ch_interp_array_run(cage, vm->barrierLimit, regs, ip, w, fm);
    ip += r >> 1;
    if (__builtin_expect((r & 1u) != 0, 1)) {
        CH_TC_DISPATCH();
    }
    w = ip[-1];
    switch (OP_OF(w) - CH_XOP_KI_ARRAY_PUSH) {
        case 0u: CH_TC_TAIL(ch_tc_load_int);
        case 1u: CH_TC_TAIL(ch_tc_load_const);
        case 2u: CH_TC_TAIL(ch_tc_move);
        case 3u: CH_TC_TAIL(ch_tc_load_imm);
        case 4u: CH_TC_TAIL(ch_tc_load_str);
        default: break;
    }
    CH_TC_TAIL(ch_tc_array_push_slow);
}

/* ---- Closures, upvalues, cells, globals ---- */

static inline __attribute__((always_inline)) int ch_tc_new_closure_inline(ChVmState *vm, uint8_t *cage, uint32_t fnId, uint64_t *outVal) {
    if (__builtin_expect(vm->gcStress != 0 || (fnId & CH_UNMAT_FN_BIT) != 0u || fnId >= vm->numFuncs, 0)) return 0;
    const ChFuncMeta *cfm = &vm->funcs[fnId];
    if (__builtin_expect(cfm->pad1 == 0u, 0)) return 0;
    const uint16_t nuv = cfm->numUpvalues;
    const uint32_t sz = (uint32_t)(((sizeof(ChClosureCell) + (size_t)nuv * 4u) + 7u) & ~7u);
    const uint32_t off = vm->nurseryPtr;
    const uint32_t next = off + sz;
    if (__builtin_expect(next > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = next;
    uint8_t *dst = cage + off;
    ChClosureCell cl = { { CH_CELL_CLOSURE, cfm->closureFlags, nuv, fnId }, 0, 0 };
    memcpy(dst, &cl, sizeof(cl));
    uint32_t undefSv = CH_SV_UNDEFINED;
    for (uint32_t i = 0; i < nuv; i++) {
        __asm__("" : "+r"(dst));
        memcpy(dst + sizeof(ChClosureCell) + (size_t)i * 4u, &undefSv, 4);
    }
    *outVal = CH_PTAG_CLOSURE | (uint64_t)off;
    return 1;
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_closure_slow(CH_TC_PARAMS) {
    const uint32_t fnId = fm->closureBase + BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_new_closure_fast(vm, fnId, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.newClosure(vm, fnId, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_closure(CH_TC_PARAMS) {
    const uint32_t fnId = fm->closureBase + BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_tc_new_closure_inline(vm, cage, fnId, &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_closure_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_set_cl_upval_slow(CH_TC_PARAMS) {
    uint64_t cl = regs[A_OF(w)];
    uint8_t idx = B_OF(w);
    uint64_t val = regs[C_OF(w)];
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.boxDouble(vm, ch_u64_to_f64(val), &sv));
        cage = vm->cageBase;
        cl = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cl);
    memcpy(cage + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_set_cl_upval(CH_TC_PARAMS) {
    uint32_t off = ch_as_ptr(regs[A_OF(w)]);
    uint32_t sv;
    if (__builtin_expect(ch_try_pack_sv_fast(vm, regs[C_OF(w)], &sv), 1)) {
        uint8_t flags = cage[off + 1];
        if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            CH_TC_TAIL(ch_tc_set_cl_upval_slow);
        }
        memcpy(cage + off + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, &sv, 4);
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_cl_upval_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_upval(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    regs[A_OF(w)] = ch_unpack_sv_hot(cage, sv);
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_cell_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newCell(vm, regs[B_OF(w)], &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_cell(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_cell_fast(vm, regs[B_OF(w)], &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_cell_slow);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_load_cell_tdz(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &out));
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_cell(CH_TC_PARAMS) {
    uint32_t off = ch_as_ptr(regs[B_OF(w)]);
    uint32_t sv;
    memcpy(&sv, cage + off + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_load_cell_tdz);
    regs[A_OF(w)] = ch_unpack_sv_hot(cage, sv);
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_store_cell_slow(CH_TC_PARAMS) {
    uint64_t cellVal = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    if (C_OF(w)) {
        uint32_t prevSv;
        memcpy(&prevSv, cage + ch_as_ptr(cellVal) + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_load_cell_tdz);
    }
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.boxDouble(vm, ch_u64_to_f64(val), &sv));
        cage = vm->cageBase;
        cellVal = regs[A_OF(w)];
    }
    uint32_t off = ch_as_ptr(cellVal);
    memcpy(cage + off + offsetof(ChUpvalCell, slot), &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_store_cell(CH_TC_PARAMS) {
    uint32_t off = ch_as_ptr(regs[A_OF(w)]);
    if (C_OF(w)) {
        uint32_t prevSv;
        memcpy(&prevSv, cage + off + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_load_cell_tdz);
    }
    uint32_t sv;
    if (__builtin_expect(ch_try_pack_sv_fast(vm, regs[B_OF(w)], &sv), 1)) {
        uint8_t flags = cage[off + 1];
        if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
            CH_TC_TAIL(ch_tc_store_cell_slow);
        }
        memcpy(cage + off + offsetof(ChUpvalCell, slot), &sv, 4);
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_store_cell_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_global_slow(CH_TC_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ic != NULL) {
        uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
        uint32_t accFnId = 0;
        if (ch_pic_get_prop_fast(vm, cage, vm->picEpoch, gObj, ic, &out, &accFnId) == 1) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
    }
    {
        const uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
        if (ch_global_cache_get_fast(vm, cage, globalAtom, &out, ic)) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.getGlobal(vm, atomId, ic, &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_global(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_get_global_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_set_global_slow(CH_TC_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t val = regs[A_OF(w)];
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    if (ic != NULL) {
        if (__builtin_expect(ch_pic_set_global_fast(vm, vm->picEpoch, val, ic), 1)) {
            CH_TC_DISPATCH();
        }
        uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
        uint32_t accFnId = 0;
        if (ch_pic_set_prop_fast(vm, vm->picEpoch, gObj, val, ic, &accFnId) == 1) {
            CH_TC_DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.setGlobal(vm, atomId, val, ic));
    CH_TC_RELOAD_SLOW();
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_set_global(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        const ChPicEntry *e0 = &ics[ip[0] >> 16].entries[0];
        const uint32_t ke = e0->kindEpoch;
        if (__builtin_expect((ke >> 8) == vm->picEpoch, 1)) {
            const uint32_t kind = ke & 0xffu;
            if (__builtin_expect(kind == CH_PIC_OWN_INLINE || kind == CH_PIC_GLOBAL_LEX_INLINE, 1)) {
                const uint32_t gOff = (kind == CH_PIC_GLOBAL_LEX_INLINE) ? vm->globalLexEnv : vm->globalObj;
                if (__builtin_expect(gOff != 0u, 1)) {
                    ChCellHeader hdr;
                    memcpy(&hdr, cage + gOff, sizeof(hdr));
                    if (__builtin_expect(e0->shapeId == hdr.extra && !(hdr.flags & CH_FLAG_FROZEN), 1)) {
                        const uint32_t slotByteOff = gOff + (uint32_t)sizeof(ChObjectCell) + e0->slot * 4u;
                        uint32_t oldSv = 0u;
                        if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
                            memcpy(&oldSv, cage + slotByteOff, 4);
                            if (__builtin_expect(oldSv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_set_global_slow);
                        }
                        const uint64_t val = regs[A_OF(w)];
                        uint32_t sv;
                        if (__builtin_expect(ch_interp_pack_sv_noalloc(val, &sv), 1)) {
                            if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                                CH_TC_TAIL(ch_tc_set_global_slow);
                            }
                            memcpy(cage + slotByteOff, &sv, 4);
                            ip++;
                            CH_TC_DISPATCH();
                        }
                        if (val < CH_FIRST_TAG_BITS) {
                            if (kind != CH_PIC_GLOBAL_LEX_INLINE) {
                                memcpy(&oldSv, cage + slotByteOff, 4);
                            }
                            if (__builtin_expect((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 1)) {
                                const uint32_t boxOff = oldSv & ~7u;
                                ChCellHeader bh;
                                memcpy(&bh, cage + boxOff, sizeof(bh));
                                if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0u, 1)) {
                                    double d = ch_u64_to_f64(val);
                                    memcpy(cage + boxOff + 8u, &d, 8u);
                                    ip++;
                                    CH_TC_DISPATCH();
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    CH_TC_TAIL(ch_tc_set_global_slow);
}

/* ---- Calls, construct, return ---- */

/* Common cold call helper for CALL, CALL_THIS, and CALL_METHOD (after callee & thisVal are resolved).
 * Returns CH_DISPATCH_OK (result stored in regs[dst]), CH_INTERP_FRAME_PUSHED (new frame active in vm->fp),
 * CH_DISPATCH_THROW (vm->fp set to active frame to unwind), or an error/budget status. */
static CH_NOINLINE int32_t ch_tc_do_call_cold_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    ChFuncMeta *fm,
    const uint32_t *ip,
    uint64_t *regs,
    ChPic4 *ics,
    uint8_t dst,
    uint8_t argStart,
    uint8_t argc,
    uint64_t callee,
    uint64_t thisVal
) {
    uint8_t *cage = vm->cageBase;
    if (vm->hasFuelLimit) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            return CH_DISPATCH_BUDGET;
        }
    }
    if (ch_is_closure(callee)) {
        uint32_t clOff = ch_as_ptr(callee);
        if (clOff == 0) goto L_native_slow;
        ChCellHeader hdr;
        memcpy(&hdr, cage + clOff, sizeof(hdr));
        if ((hdr.flags & CH_FLAG_CLASS_CTOR) != 0) goto L_native_slow;
        uint32_t calleeFnId = hdr.extra;
        int justPrepared = 0;
        if ((calleeFnId & CH_UNMAT_FN_BIT) != 0u) {
            const uint32_t mappedIdx = calleeFnId & ~CH_UNMAT_FN_BIT;
            uint32_t slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
                ? vm->mappedFuncSlots[mappedIdx] : 0u;
            if (slot == 0u) {
                ch_sync_before_slow(vm, fp, ip);
                int32_t st = vm->ops.prepareFunc(vm, calleeFnId, 0u);
                if (st != CH_DISPATCH_OK) return st;
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
                    ? vm->mappedFuncSlots[mappedIdx] : 0u;
                if (slot == 0u) goto L_native_slow;
                justPrepared = 1;
            }
            calleeFnId = slot - 1u;
            memcpy(cage + clOff + offsetof(ChCellHeader, extra), &calleeFnId, 4);
        }
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        if (cfm->pad1 != (uint16_t)vm->padFast) {
            const uint16_t p1 = cfm->pad1;
            if ((p1 & CH_FUNC_PAD1_REALM_MASK) == (uint16_t)vm->padFast &&
                (cfm->pad0 & CH_FUNC_FLAG_COLD) != 0) {
                if (!justPrepared) {
                    if ((p1 & CH_FUNC_PAD1_COUNT_MASK) != 0u) {
                        cfm->pad1 = (uint16_t)(p1 - CH_FUNC_PAD1_COUNT_STEP);
                    } else {
                        ch_sync_before_slow(vm, fp, ip);
                        int32_t st = vm->ops.prepareFunc(vm, calleeFnId, 1u);
                        if (st != CH_DISPATCH_OK) return st;
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        cfm = &vm->funcs[calleeFnId];
                    }
                }
            } else {
                goto L_native_slow;
            }
        }
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        const uint32_t calleeRegs = cfm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd, 0)) {
            vm->fp = fp;
            return vm->ops.stackOverflow(vm);
        }
        const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
        const uint64_t *argSrc = &regs[argStart];
        for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = argSrc[i];
        ch_fill_undefined_regs(newRegs + copyCount, calleeRegs - copyCount);

        nxt->savedIp = ip;
        nxt->savedRegs = regs;
        nxt->savedIcs = ics;
        nxt->savedFm = fm;
        nxt->regs = newRegs;
        nxt->argPtr = argSrc;
        nxt->thisVal = thisVal;
        nxt->newTarget = CH_ETAG_UNDEFINED;
        ch_frame_store_ids(nxt, calleeFnId, clOff);
        ch_frame_store_argc_dst(nxt, argc, dst);

        if (cfm->aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
            vm->fp = nxt;
            vm->curIp = ip;
            if (__builtin_expect((vm->debugFlags & (CH_DEBUG_FLAG_PROFILE | CH_DEBUG_FLAG_DEBUGGER)) != 0u, 0)) {
                int32_t dbgSt = ch_handle_debug_event(vm, nxt, cfm->code, CH_DEBUG_EVENT_CALL);
                if (dbgSt != CH_DISPATCH_OK) return dbgSt;
                cfm = &vm->funcs[calleeFnId];
            }
            vm->aotDepth++;
            uint64_t aotRet = CH_ETAG_UNDEFINED;
            int32_t st = cfm->aotFn(vm, nxt, &aotRet);
            vm->aotDepth--;
            vm->fp = fp;
            if (st != CH_DISPATCH_OK) return st;
            regs[dst] = aotRet;
            return CH_DISPATCH_OK;
        }

        vm->fp = nxt;
        if (__builtin_expect(vm->debugFlags != 0u, 0)) {
            ch_sync_before_slow(vm, nxt, cfm->code);
            int32_t dbgSt = ch_handle_debug_event(vm, nxt, cfm->code, CH_DEBUG_EVENT_CALL);
            if (dbgSt != CH_DISPATCH_OK) return dbgSt;
            cfm = &vm->funcs[calleeFnId];
            if (__builtin_expect(cfm->aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH, 0)) {
                vm->aotDepth++;
                uint64_t aotRet = CH_ETAG_UNDEFINED;
                int32_t st = cfm->aotFn(vm, nxt, &aotRet);
                vm->aotDepth--;
                vm->fp = fp;
                if (st != CH_DISPATCH_OK) return st;
                regs[dst] = aotRet;
                return CH_DISPATCH_OK;
            }
        }
        return CH_INTERP_FRAME_PUSHED;
    }

    if (ch_is_object(callee) && vm->jsiHostCallFast != NULL) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 &&
                hdr.aux != CH_JSI_FN_AUX_CLASS &&
                hdr.extra < vm->jsiHostFnCount) {
                void *ctx = vm->jsiHostFnCtxs[hdr.extra];
                if (ctx != NULL) {
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t out = CH_ETAG_UNDEFINED;
                    int32_t st = vm->jsiHostCallFast(vm, ctx, thisVal, &regs[argStart], argc, &out);
                    if (st != CH_DISPATCH_OK) return st;
                    regs[dst] = out;
                    return CH_DISPATCH_OK;
                }
            }
        }
    }

L_native_slow:;
    uint64_t out = CH_ETAG_UNDEFINED;
    const int32_t nativeSt = ch_interp_call_native(vm, fp, ip, ics, callee, thisVal, &regs[argStart], argc, dst, &out);
    if (__builtin_expect(nativeSt == CH_INTERP_FRAME_PUSHED, 0)) {
        vm->fp = fp + 1;
        return CH_INTERP_FRAME_PUSHED;
    }
    if (nativeSt != CH_DISPATCH_OK) {
        vm->fp = fp;
        return nativeSt;
    }
    regs[dst] = out;
    return CH_DISPATCH_OK;
}

#define CH_TC_FINISH_COLD_CALL(ST) do { \
    int32_t _cst = (ST); \
    cage = vm->cageBase; \
    if (_cst == CH_INTERP_FRAME_PUSHED) { \
        fp = vm->fp; \
        fm = &vm->funcs[fp->fnId]; \
        ip = fm->code; \
        regs = fp->regs; \
        ics = fm->ics; \
        CH_TC_DISPATCH(); \
    } \
    if (__builtin_expect(_cst != CH_DISPATCH_OK, 0)) { \
        if (_cst == CH_DISPATCH_THROW) { \
            fp = vm->fp; \
            fm = &vm->funcs[fp->fnId]; \
            regs = fp->regs; \
            ics = fm->ics; \
            CH_TC_TAIL(ch_tc_unwind_throw); \
        } \
        return _cst; \
    } \
    fm = &vm->funcs[fp->fnId]; \
    ics = fm->ics; \
    CH_TC_DISPATCH(); \
} while (0)

#define CH_TC_TRY_JSI_HOST_CALL(CALLEE, THIS_VAL, DST, ARG_START, ARGC) do { \
    if (vm->hasFuelLimit == 0u && vm->jsiHostCallFast != NULL && ch_is_object(CALLEE)) { \
        const uint32_t _hoff = ch_as_ptr(CALLEE); \
        if (_hoff != 0u) { \
            ChCellHeader _hhdr; \
            memcpy(&_hhdr, cage + _hoff, sizeof(_hhdr)); \
            if (_hhdr.kind == CH_CELL_NATIVE_FN && (_hhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u && \
                _hhdr.aux != CH_JSI_FN_AUX_CLASS && \
                _hhdr.extra < vm->jsiHostFnCount) { \
                void *_hctx = vm->jsiHostFnCtxs[_hhdr.extra]; \
                if (_hctx != NULL) { \
                    ch_sync_before_slow(vm, fp, ip); \
                    uint64_t _hout = CH_ETAG_UNDEFINED; \
                    CH_TC_HANDLE_STATUS(vm->jsiHostCallFast(vm, _hctx, (THIS_VAL), &regs[(ARG_START)], (ARGC), &_hout)); \
                    CH_TC_RELOAD_SLOW(); \
                    regs[(DST)] = _hout; \
                    CH_TC_DISPATCH(); \
                } \
            } \
        } \
    } \
} while (0)

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_slow(CH_TC_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t reg = B_OF(w);
    uint8_t argc = C_OF(w);
    uint64_t callee = regs[reg];
    CH_TC_TRY_JSI_HOST_CALL(callee, CH_ETAG_UNDEFINED, dst, (uint8_t)(reg + 1u), argc);
    if (__builtin_expect(!ch_is_closure(callee) && vm->hasFuelLimit == 0u, 1)) {
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && OP_OF(ip[-1]) == CH_OP_CALL && ch_is_object(callee)) {
            const uint32_t _boff = ch_as_ptr(callee);
            if (_boff != 0u) {
                ChCellHeader _bhdr;
                memcpy(&_bhdr, cage + _boff, sizeof(_bhdr));
                if (_bhdr.kind == CH_CELL_NATIVE_FN &&
                    (_bhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                    ch_is_call_builtin_quicken_kind(_bhdr.aux)) {
                    const uint32_t _cop = (_bhdr.aux == CH_NATIVE_FAST_AWAIT_THEN ||
                                           _bhdr.aux == CH_NATIVE_FAST_ASYNC_PROMISE ||
                                           _bhdr.aux == CH_NATIVE_FAST_ASYNC_RESOLVE)
                        ? CH_XOP_CALL_ASYNC : CH_XOP_CALL_BUILTIN;
                    ch_interp_quicken(fm, ip - 1, _cop);
                }
            }
        }
        uint64_t out = CH_ETAG_UNDEFINED;
        const int32_t nativeSt = ch_interp_call_native(vm, fp, ip, ics, callee, CH_ETAG_UNDEFINED, &regs[reg + 1u], argc, dst, &out);
        if (__builtin_expect(nativeSt == CH_INTERP_FRAME_PUSHED, 0)) {
            fp = fp + 1;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_HANDLE_STATUS(nativeSt);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_FINISH_COLD_CALL(ch_tc_do_call_cold_impl(vm, fp, fm, ip, regs, ics, dst, (uint8_t)(reg + 1u), argc, callee, CH_ETAG_UNDEFINED));
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_this_slow(CH_TC_PARAMS) {
    uint8_t dst = A_OF(w);
    uint8_t reg = B_OF(w);
    uint8_t argc = C_OF(w);
    uint64_t callee = regs[reg];
    uint64_t thisVal = regs[reg + 1u];
    CH_TC_TRY_JSI_HOST_CALL(callee, thisVal, dst, (uint8_t)(reg + 2u), argc);
    if (__builtin_expect(!ch_is_closure(callee) && vm->hasFuelLimit == 0u, 1)) {
        if (OP_OF(ip[-1]) == CH_OP_CALL_THIS && ch_is_object(callee)) {
            const uint32_t _boff = ch_as_ptr(callee);
            if (_boff != 0u) {
                ChCellHeader _bhdr;
                memcpy(&_bhdr, cage + _boff, sizeof(_bhdr));
                if (_bhdr.kind == CH_CELL_NATIVE_FN &&
                    (_bhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                    ch_is_call_this_builtin_quicken_kind(_bhdr.aux)) {
                    ch_interp_quicken(fm, ip - 1, CH_XOP_CALL_THIS_BUILTIN);
                }
            }
        }
        uint64_t out = CH_ETAG_UNDEFINED;
        const int32_t nativeSt = ch_interp_call_native(vm, fp, ip, ics, callee, thisVal, &regs[(uint8_t)(reg + 2u)], argc, dst, &out);
        if (__builtin_expect(nativeSt == CH_INTERP_FRAME_PUSHED, 0)) {
            fp = fp + 1;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_HANDLE_STATUS(nativeSt);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_FINISH_COLD_CALL(ch_tc_do_call_cold_impl(vm, fp, fm, ip, regs, ics, dst, (uint8_t)(reg + 2u), argc, callee, thisVal));
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_method_slow(CH_TC_PARAMS) {
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint8_t dst = A_OF(w);
    uint8_t reg = B_OF(w);
    uint8_t argc = C_OF(w);
    uint64_t thisVal = regs[reg];
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    uint64_t calleeOut = CH_ETAG_UNDEFINED;
    if (ic != NULL && ch_interp_get_method_fast(cage, vm->picEpoch, thisVal, ic, &calleeOut)) {
        goto L_have_callee;
    }
    uint32_t accFnId = 0;
    int hit = (ic != NULL) ? ch_pic_get_prop_fast(vm, cage, vm->picEpoch, thisVal, ic, &calleeOut, &accFnId) : 0;
    if (__builtin_expect(hit != 1, 0)) {
        if (hit == 0 && ic != NULL && ch_interp_call_method_prim(vm, thisVal, ic, &calleeOut)) {
            goto L_have_callee;
        }
        const int wasFull = (ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
                             (ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                             (ic->entries[3].kindEpoch >> 8) == vm->picEpoch);
        CH_TC_HANDLE_STATUS(ch_interp_call_method_lookup_slow(vm, fp, ip, thisVal, atomId, ic, hit, accFnId, &calleeOut));
        CH_TC_RELOAD_SLOW();
        thisVal = regs[reg];
        if (wasFull && vm->megaGetCache != NULL && ch_is_closure(calleeOut) && ch_is_object(thisVal) && ics != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0) {
            const uint32_t gAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
            if (gAtom != 0u) {
                ChPic4 *ic2 = &ics[icIdx];
                if (ic2->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                    ic2->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                    ic2->entries[0].slot = gAtom;
                    ic2->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                }
                if (OP_OF(ip[-2]) == CH_OP_CALL_METHOD || OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_JSI ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_BUILTIN || OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_BUILTIN_DEAD ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_PROMISE_RESOLVE ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_MAP_GET ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_MAP_SET || OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_STATIC) {
                    ch_interp_quicken(fm, ip - 2, CH_XOP_CALL_METHOD_MEGA);
                }
            }
        }
    }
L_have_callee:
    if (vm->hasFuelLimit == 0u && vm->jsiHostCallFast != NULL && ch_is_object(calleeOut)) {
        const uint32_t _hoff = ch_as_ptr(calleeOut);
        if (_hoff != 0u) {
            ChCellHeader _hhdr;
            memcpy(&_hhdr, cage + _hoff, sizeof(_hhdr));
            if (_hhdr.kind == CH_CELL_NATIVE_FN && (_hhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u &&
                _hhdr.aux != CH_JSI_FN_AUX_CLASS &&
                _hhdr.extra < vm->jsiHostFnCount) {
                void *_hctx = vm->jsiHostFnCtxs[_hhdr.extra];
                if (_hctx != NULL) {
                    if (ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
                        OP_OF(ip[-2]) == CH_OP_CALL_METHOD) {
                        const uint32_t _k0 = ic->entries[0].kindEpoch & 0xffu;
                        if (_k0 == CH_PIC_OWN_INLINE || _k0 == CH_PIC_OWN_OVERFLOW ||
                            _k0 == CH_PIC_PROTO_INLINE || _k0 == CH_PIC_PROTO_OVERFLOW ||
                            _k0 == CH_PIC_PROTO_DEEP_INLINE) {
                            ch_interp_quicken(fm, ip - 2, CH_XOP_CALL_METHOD_JSI);
                        }
                    }
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t _hout = CH_ETAG_UNDEFINED;
                    CH_TC_HANDLE_STATUS(vm->jsiHostCallFast(vm, _hctx, thisVal, &regs[(uint8_t)(reg + 1u)], argc, &_hout));
                    CH_TC_RELOAD_SLOW();
                    regs[dst] = _hout;
                    CH_TC_DISPATCH();
                }
            }
        }
    }
    if (__builtin_expect(!ch_is_closure(calleeOut) && vm->hasFuelLimit == 0u, 1)) {
        if (ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
            OP_OF(ip[-2]) == CH_OP_CALL_METHOD && ch_is_object(calleeOut)) {
            const uint32_t _boff = ch_as_ptr(calleeOut);
            if (_boff != 0u) {
                ChCellHeader _bhdr;
                memcpy(&_bhdr, cage + _boff, sizeof(_bhdr));
                if (_bhdr.kind == CH_CELL_NATIVE_FN && (_bhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u) {
                    if ((_bhdr.aux == CH_NATIVE_FAST_MAP_GET || _bhdr.aux == CH_NATIVE_FAST_MAP_SET) &&
                        vm->collShape != 0u &&
                        ic->entries[0].shapeId == vm->collShape &&
                        ic->entries[0].aux != 0u &&
                        ic->entries[0].kindEpoch == ((vm->picEpoch << 8) | CH_PIC_PROTO_INLINE)) {
                        const uint32_t mop = (_bhdr.aux == CH_NATIVE_FAST_MAP_GET)
                            ? CH_XOP_CALL_METHOD_MAP_GET : CH_XOP_CALL_METHOD_MAP_SET;
                        ch_interp_quicken(fm, ip - 2, mop);
                    } else if (ch_is_builtin_quicken_kind(_bhdr.aux) &&
                               ch_is_builtin_quicken_pic_entry(&ic->entries[0], vm->picEpoch)) {
                        uint32_t _bop = CH_XOP_CALL_METHOD_BUILTIN;
                        if (_bhdr.aux == CH_NATIVE_FAST_PROMISE_RESOLVE) {
                            _bop = CH_XOP_CALL_METHOD_PROMISE_RESOLVE;
                        } else if ((_bhdr.aux == CH_NATIVE_FAST_REGEXP_EXEC || _bhdr.aux == CH_NATIVE_FAST_STR_REPLACE) &&
                            ch_ip_in_code(fm, ip) &&
                            ch_interp_reg_dead_soon_static(fm->code, ip, fm->code + fm->codeLen, dst)) {
                            _bop = CH_XOP_CALL_METHOD_BUILTIN_DEAD;
                        }
                        ch_interp_quicken(fm, ip - 2, _bop);
                    }
                }
            }
        }
        uint64_t out = CH_ETAG_UNDEFINED;
        const int32_t nativeSt = ch_interp_call_native(vm, fp, ip, ics, calleeOut, thisVal, &regs[reg + 1u], argc, dst, &out);
        if (__builtin_expect(nativeSt == CH_INTERP_FRAME_PUSHED, 0)) {
            fp = fp + 1;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_HANDLE_STATUS(nativeSt);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    if (ch_is_closure(calleeOut) && ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
        OP_OF(ip[-2]) == CH_OP_CALL_METHOD &&
        ic->entries[0].kindEpoch == ((vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE)) {
        ch_interp_quicken(fm, ip - 2, CH_XOP_CALL_METHOD_STATIC);
    }
    CH_TC_FINISH_COLD_CALL(ch_tc_do_call_cold_impl(vm, fp, fm, ip, regs, ics, dst, (uint8_t)(reg + 1u), argc, calleeOut, thisVal));
}
#undef CH_TC_TRY_JSI_HOST_CALL
#undef CH_TC_FINISH_COLD_CALL

#define CH_TC_PUSH_CLOSURE_OFF_FAST(CL_OFF, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN) do { \
    const uint32_t _clOff = (CL_OFF); \
    ChCellHeader _hdr; \
    memcpy(&_hdr, cage + _clOff, sizeof(_hdr)); \
    const uint32_t _calleeFnId = _hdr.extra; \
    if (__builtin_expect(((_hdr.flags & CH_FLAG_CLASS_CTOR) | (_calleeFnId & CH_UNMAT_FN_BIT)) != 0u, 0)) CH_TC_TAIL(SLOW_FN); \
    ChFuncMeta *_cfm = &vm->funcs[_calleeFnId]; \
    if (__builtin_expect((((uint64_t)(_cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)_cfm->aotFn | (uint64_t)(vm->hasFuelLimit | vm->debugFlags)) != 0u, 0)) CH_TC_TAIL(SLOW_FN); \
    ChCallFrame *_nxt = fp + 1; \
    uint64_t *_newRegs = regs + fm->numRegs; \
    const uint32_t _calleeRegs = _cfm->numRegs; \
    if (__builtin_expect(_nxt >= vm->frameEnd || _newRegs + _calleeRegs > vm->regEnd, 0)) { \
        CH_TC_TAIL(ch_tc_stack_overflow); \
    } \
    const uint32_t _copyCount = (ARGC) < _calleeRegs ? (ARGC) : _calleeRegs; \
    const uint64_t *_argSrc = &regs[(ARG_START)]; \
    ch_tc_init_call_regs(_newRegs, _argSrc, _copyCount, _calleeRegs); \
    _nxt->savedIp = (SAVED_IP); \
    _nxt->savedRegs = regs; \
    _nxt->savedIcs = ics; \
    _nxt->savedFm = fm; \
    _nxt->regs = _newRegs; \
    _nxt->argPtr = _argSrc; \
    _nxt->thisVal = (THIS_VAL); \
    _nxt->newTarget = CH_ETAG_UNDEFINED; \
    ch_frame_store_ids(_nxt, _calleeFnId, _clOff); \
    ch_frame_store_argc_dst(_nxt, (ARGC), (DST)); \
    fp = _nxt; \
    vm->fp = fp; \
    fm = _cfm; \
    ip = _cfm->code; \
    regs = _newRegs; \
    ics = _cfm->ics; \
    CH_TC_DISPATCH(); \
} while (0)

#define CH_TC_PUSH_CLOSURE_FAST(CALLEE, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN) do { \
    if (__builtin_expect(!ch_is_closure(CALLEE), 0)) CH_TC_TAIL(SLOW_FN); \
    CH_TC_PUSH_CLOSURE_OFF_FAST(ch_as_ptr(CALLEE), THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN); \
} while (0)

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    CH_TC_PUSH_CLOSURE_FAST(callee, CH_ETAG_UNDEFINED, dst, (uint8_t)(reg + 1u), argc, ip, ch_tc_call_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call_this(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    const uint64_t thisVal = regs[reg + 1u];
    CH_TC_PUSH_CLOSURE_FAST(callee, thisVal, dst, (uint8_t)(reg + 2u), argc, ip, ch_tc_call_this_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_tail_call(CH_TC_PARAMS) {
    const uint8_t tcBase = B_OF(w);
    const uint8_t tcArgc = C_OF(w);
    const int32_t tcSt = ch_interp_tail_call_frame(vm, fp, vm->entryFp, ip, tcBase, tcArgc);
    if (__builtin_expect(tcSt == CH_INTERP_FRAME_PUSHED, 1)) {
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        regs = fp->regs;
        ics = fm->ics;
        CH_TC_DISPATCH();
    }
    if (__builtin_expect(tcSt != CH_DISPATCH_FALLBACK, 0)) {
        CH_TC_HANDLE_STATUS(tcSt);
    }
    CH_TC_RELOAD_SLOW();
    CH_TC_TAIL(ch_tc_call_this);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call_method(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t clOff;
    if (__builtin_expect(!ch_interp_get_method_closure_off(cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &clOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_mega(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t clOff;
    if (__builtin_expect(!ch_interp_mega_method_closure_off(vm, cage, fm, thisVal, ip[0] & 0xffffu, &clOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow);
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Quickened JSI HostFunction method dispatch without spills in ch_tc_call_method
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_jsi(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->jsiHostCallFast == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t fnOff;
    if (__builtin_expect(!ch_interp_get_jsi_method_off(cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &fnOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(fnOff == 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    ChCellHeader hhdr;
    memcpy(&hhdr, cage + fnOff, sizeof(hhdr));
    if (__builtin_expect(hhdr.kind != CH_CELL_NATIVE_FN ||
            (hhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u ||
            hhdr.aux == CH_JSI_FN_AUX_CLASS ||
            hhdr.extra >= vm->jsiHostFnCount, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    void *hctx = vm->jsiHostFnCtxs[hhdr.extra];
    if (__builtin_expect(hctx == NULL, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    ip++;
    ch_sync_before_slow(vm, fp, ip);
    uint64_t hout = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->jsiHostCallFast(vm, hctx, thisVal, &regs[(uint8_t)(reg + 1u)], argc, &hout));
    CH_TC_RELOAD_SLOW();
    regs[dst] = hout;
    CH_TC_DISPATCH();
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Quickened C builtin method dispatch without bouncing through ch_tc_call_method_slow
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t fnOff;
    if (__builtin_expect(!ch_interp_get_builtin_method_off(vm, cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &fnOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + fnOff, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux == CH_NATIVE_FAST_NONE, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint16_t bKind = nhdr.aux;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (bKind == CH_NATIVE_FAST_ARRAY_PUSH && argc == 1u) {
        if (__builtin_expect(ch_try_array_append_fast(vm, cage, thisVal, regs[reg + 1u], &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (bKind >= CH_NATIVE_FAST_MATH_FLOOR && bKind <= CH_NATIVE_FAST_MATH_SQRT) {
        if (__builtin_expect(argc >= 1u && ch_is_number(regs[reg + 1u]), 1)) {
            const double x = ch_u64_to_f64(regs[reg + 1u]);
            double r;
            if (bKind == CH_NATIVE_FAST_MATH_SQRT) {
                if (__builtin_expect(!(x >= 0.0), 0)) CH_TC_TAIL(ch_tc_call_method_slow);
                r = sqrt(x);
            } else if (bKind == CH_NATIVE_FAST_MATH_FLOOR) {
                r = floor(x);
            } else if (bKind == CH_NATIVE_FAST_MATH_CEIL) {
                r = ceil(x);
            } else if (bKind == CH_NATIVE_FAST_MATH_TRUNC) {
                r = trunc(x);
            } else {
                r = fabs(x);
            }
            ip++;
            regs[dst] = ch_f64_to_u64(r);
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if ((bKind >= CH_NATIVE_FAST_MAP_GET && bKind <= CH_NATIVE_FAST_SET_ADD) ||
        bKind == CH_NATIVE_FAST_MAP_DELETE || bKind == CH_NATIVE_FAST_SET_DELETE ||
        (bKind >= CH_NATIVE_FAST_WEAKMAP_GET && bKind <= CH_NATIVE_FAST_WEAKMAP_DELETE) ||
        (bKind >= CH_NATIVE_FAST_WEAKSET_HAS && bKind <= CH_NATIVE_FAST_WEAKSET_DELETE)) {
        if (__builtin_expect(ch_interp_coll_op(vm, bKind, thisVal, &regs[reg + 1u], argc, &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if ((bKind >= CH_NATIVE_FAST_ARRAY_FOR_EACH && bKind <= CH_NATIVE_FAST_ARRAY_FIND_INDEX) ||
        bKind == CH_NATIVE_FAST_ARRAY_REDUCE || bKind == CH_NATIVE_FAST_ARRAY_FLAT_MAP) {
        ip++;
        const int32_t st = ch_interp_array_iter(vm, fp, ip, bKind, thisVal, &regs[reg + 1u], argc, &out);
        if (__builtin_expect(st == CH_DISPATCH_FALLBACK, 0)) {
            ip--;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        CH_TC_HANDLE_STATUS(st);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    if (bKind == CH_NATIVE_FAST_MAP_FOR_EACH || bKind == CH_NATIVE_FAST_SET_FOR_EACH) {
        ip++;
        const int32_t st = ch_interp_coll_for_each(vm, fp, ip, bKind, thisVal, &regs[reg + 1u], argc, &out);
        if (__builtin_expect(st == CH_DISPATCH_FALLBACK, 0)) {
            ip--;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        CH_TC_HANDLE_STATUS(st);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    if (bKind == CH_NATIVE_FAST_FN_CALL) {
        if (ch_is_closure(thisVal)) {
            const uint32_t clOff = ch_as_ptr(thisVal);
            if (__builtin_expect(clOff != 0u, 1)) {
                const uint64_t callThis = (argc >= 1u) ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                const uint8_t callArgStart = (argc >= 1u) ? (uint8_t)(reg + 2u) : (uint8_t)(reg + 1u);
                const uint8_t callArgc = (argc >= 1u) ? (uint8_t)(argc - 1u) : 0u;
                CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, callThis, dst, callArgStart, callArgc, ip + 1, ch_tc_call_method_slow);
            }
        } else if (ch_is_object(thisVal)) {
            const uint32_t toff = ch_as_ptr(thisVal);
            if (__builtin_expect(toff != 0u, 1)) {
                ChCellHeader thdr;
                memcpy(&thdr, cage + toff, sizeof(thdr));
                if (thdr.kind == CH_CELL_NATIVE_FN &&
                    (thdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                    ch_is_direct_interp_builtin_kind(thdr.aux)) {
                    const uint64_t callThis = (argc >= 1u) ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                    const uint64_t *callArgs = (argc >= 1u) ? &regs[(uint8_t)(reg + 2u)] : &regs[(uint8_t)(reg + 1u)];
                    const uint8_t callArgc = (argc >= 1u) ? (uint8_t)(argc - 1u) : 0u;
                    if (__builtin_expect(ch_interp_call_builtin(vm, thdr.aux, callThis, callArgs, callArgc, &out), 1)) {
                        ip++;
                        regs[dst] = out;
                        CH_TC_DISPATCH();
                    }
                }
            }
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (bKind == CH_NATIVE_FAST_FN_APPLY || bKind == CH_NATIVE_FAST_REFLECT_APPLY) {
        if (__builtin_expect(ch_interp_apply_frame(vm, fp, ip + 1, ics, bKind, thisVal, &regs[(uint8_t)(reg + 1u)], argc, dst) != NULL, 1)) {
            fp = fp + 1;
            vm->fp = fp;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(bKind == CH_NATIVE_FAST_REGEXP_TEST, 0)) {
        if (__builtin_expect(ch_interp_regexp_test_exec_ex(vm, 0, 0, thisVal, &regs[reg + 1u], argc, &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(bKind == CH_NATIVE_FAST_REGEXP_EXEC, 0)) {
        if (__builtin_expect(ch_interp_regexp_test_exec_ex(vm, 1, 0, thisVal, &regs[reg + 1u], argc, &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(bKind == CH_NATIVE_FAST_STR_REPLACE, 0)) {
        if (__builtin_expect(argc >= 2u && ch_interp_str_replace_fast_ex(vm, 0, thisVal, regs[reg + 1u], regs[(uint8_t)(reg + 2u)], &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(ch_interp_call_builtin(vm, bKind, thisVal, &regs[reg + 1u], argc, &out), 1)) {
        ip++;
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

/* Spill-free quickened Promise.resolve(v) site: zero C calls on the hot path. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_promise_resolve(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    if (__builtin_expect(vm->promiseCtor == 0u || thisVal != vm->promiseCtor, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const ChPicEntry *e0 = &ics[ip[0] >> 16].entries[0];
    if (__builtin_expect(e0->kindEpoch != ((vm->picEpoch << 8) | CH_PIC_FN_OWN_INLINE), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint32_t ctorOff = ch_as_ptr(thisVal);
    if (__builtin_expect(ctorOff == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    ChNativeFnCell nf;
    memcpy(&nf, cage + ctorOff, sizeof(nf));
    if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
            (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nf.hostId == 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint32_t holder = nf.hostId;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint32_t slot = e0->slot;
    uint32_t sv;
    if (__builtin_expect(slot < ho.header.aux, 1)) {
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else {
        if (__builtin_expect(ho.overflow == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        const uint32_t oi = slot - ho.header.aux;
        uint32_t olen;
        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(oi >= olen, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~7u) == 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + (sv & ~7u), sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux != CH_NATIVE_FAST_PROMISE_RESOLVE, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    const uint64_t pv = argc >= 1u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_interp_promise_resolve_fast(vm, CH_NATIVE_FAST_PROMISE_RESOLVE, thisVal, pv, &out), 1)) {
        ip++;
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

/* Quickened RegExp.prototype.exec / String.prototype.replace whose destination register was
 * statically proven dead at quicken time (zero per-call bytecode scan). */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin_dead(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t fnOff;
    if (__builtin_expect(!ch_interp_get_builtin_method_off(vm, cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &fnOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + fnOff, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint16_t bKind = nhdr.aux;
    const int discard = (fp->tryDepth == 0u && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u) ? 1 : 0;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (bKind == CH_NATIVE_FAST_REGEXP_EXEC) {
        if (__builtin_expect(ch_interp_regexp_test_exec_ex(vm, 1, discard, thisVal, &regs[reg + 1u], argc, &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (bKind == CH_NATIVE_FAST_STR_REPLACE) {
        if (__builtin_expect(argc >= 2u && ch_interp_str_replace_fast_ex(vm, discard, thisVal, regs[reg + 1u], regs[(uint8_t)(reg + 2u)], &out), 1)) {
            ip++;
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Spill-free quickened Map.prototype.get
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_map_get(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    ChCollTable *t = ch_interp_map_method_table(vm, cage, regs[reg], &ics[ip[0] >> 16], CH_NATIVE_FAST_MAP_GET);
    if (__builtin_expect(t == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t raw = argc > 0u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    const uint64_t ptag = raw & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT || ptag == CH_PTAG_CLOSURE) {
        if (__builtin_expect(ch_as_ptr(raw) == 0u || (t->addressKeys != 0u && t->validEpoch != vm->gcEpoch), 0)) {
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        if (__builtin_expect(t->slotCount == 0u, 0)) {
            ip++;
            regs[dst] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        const ChCollEntry *entries = t->entries;
        uint32_t i = ch_coll_mix(raw) & mask;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                ip++;
                regs[dst] = CH_ETAG_UNDEFINED;
                CH_TC_DISPATCH();
            }
            if (s != CH_COLL_DELETED_SLOT) {
                const ChCollEntry *e = &entries[s - 1u];
                if (e->key == raw) {
                    ip++;
                    regs[dst] = e->value;
                    CH_TC_DISPATCH();
                }
            }
            i = (i + 1u) & mask;
        }
    }
    if (ptag == CH_PTAG_STRING) {
        const uint32_t sOff = ch_as_ptr(raw);
        if (__builtin_expect(sOff == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        if (__builtin_expect(t->slotCount == 0u, 0)) {
            ip++;
            regs[dst] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        uint32_t hash;
        memcpy(&hash, cage + sOff + offsetof(ChStringInlineCell, hash), 4);
        if (__builtin_expect(hash == 0u, 0)) {
            ChCellHeader sh;
            memcpy(&sh, cage + sOff, sizeof(sh));
            if (__builtin_expect(sh.kind != CH_CELL_STRING_INLINE, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
            const uint8_t *sb = cage + sOff + sizeof(ChStringInlineCell);
            const uint32_t slen = sh.extra;
            uint32_t h = 2166136261u;
            for (uint32_t k = 0; k < slen; k++) {
                h ^= sb[k];
                h *= 16777619u;
            }
            if (h != 0u) memcpy(cage + sOff + offsetof(ChStringInlineCell, hash), &h, 4);
            hash = h;
        }
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        const ChCollEntry *entries = t->entries;
        uint32_t i = hash & mask;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                ip++;
                regs[dst] = CH_ETAG_UNDEFINED;
                CH_TC_DISPATCH();
            }
            if (s != CH_COLL_DELETED_SLOT) {
                const ChCollEntry *e = &entries[s - 1u];
                if (e->key == raw) {
                    ip++;
                    regs[dst] = e->value;
                    CH_TC_DISPATCH();
                }
                if (e->hash == hash && ch_is_string(e->key)) {
                    const int eq = ch_interp_coll_str_eq_inline(cage, e->key, raw);
                    if (eq > 0) {
                        ip++;
                        regs[dst] = e->value;
                        CH_TC_DISPATCH();
                    }
                    if (__builtin_expect(eq < 0, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
                }
            }
            i = (i + 1u) & mask;
        }
    }
    if (ch_is_number(raw)) {
        const double d = ch_u64_to_f64(raw);
        if (__builtin_expect(d != d, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        if (__builtin_expect(t->slotCount == 0u, 0)) {
            ip++;
            regs[dst] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        const uint64_t key = (d == 0.0) ? 0u : raw;
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        const ChCollEntry *entries = t->entries;
        uint32_t i = ch_coll_mix(key) & mask;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                ip++;
                regs[dst] = CH_ETAG_UNDEFINED;
                CH_TC_DISPATCH();
            }
            if (s != CH_COLL_DELETED_SLOT) {
                const ChCollEntry *e = &entries[s - 1u];
                if (e->key == key) {
                    ip++;
                    regs[dst] = e->value;
                    CH_TC_DISPATCH();
                }
            }
            i = (i + 1u) & mask;
        }
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Spill-free quickened Map.prototype.set
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_map_set(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    ChCollTable *t = ch_interp_map_method_table(vm, cage, thisVal, &ics[ip[0] >> 16], CH_NATIVE_FAST_MAP_SET);
    if (__builtin_expect(t == NULL || t->slotCount == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t raw = argc > 0u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    const uint64_t val = argc > 1u ? regs[reg + 2u] : CH_ETAG_UNDEFINED;
    const uint64_t ptag = raw & CH_PTAG_MASK;
    uint64_t key;
    uint32_t hash;
    uint32_t insertSlot;
    uint8_t byAddress;
    if (ptag == CH_PTAG_OBJECT || ptag == CH_PTAG_CLOSURE) {
        if (__builtin_expect(ch_as_ptr(raw) == 0u || (t->addressKeys != 0u && t->validEpoch != vm->gcEpoch), 0)) {
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        key = raw;
        hash = ch_coll_mix(raw);
        byAddress = 1u;
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        ChCollEntry *entries = t->entries;
        uint32_t i = hash & mask;
        uint32_t firstDeleted = UINT32_MAX;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                insertSlot = (firstDeleted != UINT32_MAX) ? firstDeleted : i;
                break;
            }
            if (s != CH_COLL_DELETED_SLOT) {
                ChCollEntry *e = &entries[s - 1u];
                if (e->key == raw) {
                    e->value = val;
                    ip++;
                    regs[dst] = thisVal;
                    CH_TC_DISPATCH();
                }
            } else if (firstDeleted == UINT32_MAX) {
                firstDeleted = i;
            }
            i = (i + 1u) & mask;
        }
    } else if (ptag == CH_PTAG_STRING) {
        const uint32_t sOff = ch_as_ptr(raw);
        if (__builtin_expect(sOff == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        memcpy(&hash, cage + sOff + offsetof(ChStringInlineCell, hash), 4);
        if (__builtin_expect(hash == 0u, 0)) {
            ChCellHeader sh;
            memcpy(&sh, cage + sOff, sizeof(sh));
            if (__builtin_expect(sh.kind != CH_CELL_STRING_INLINE, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
            const uint8_t *sb = cage + sOff + sizeof(ChStringInlineCell);
            const uint32_t slen = sh.extra;
            uint32_t h = 2166136261u;
            for (uint32_t k = 0; k < slen; k++) {
                h ^= sb[k];
                h *= 16777619u;
            }
            if (h != 0u) memcpy(cage + sOff + offsetof(ChStringInlineCell, hash), &h, 4);
            hash = h;
        }
        key = raw;
        byAddress = 0u;
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        ChCollEntry *entries = t->entries;
        uint32_t i = hash & mask;
        uint32_t firstDeleted = UINT32_MAX;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                insertSlot = (firstDeleted != UINT32_MAX) ? firstDeleted : i;
                break;
            }
            if (s != CH_COLL_DELETED_SLOT) {
                ChCollEntry *e = &entries[s - 1u];
                if (e->key == raw) {
                    e->value = val;
                    ip++;
                    regs[dst] = thisVal;
                    CH_TC_DISPATCH();
                }
                if (e->hash == hash && ch_is_string(e->key)) {
                    const int eq = ch_interp_coll_str_eq_inline(cage, e->key, raw);
                    if (eq > 0) {
                        e->value = val;
                        ip++;
                        regs[dst] = thisVal;
                        CH_TC_DISPATCH();
                    }
                    if (__builtin_expect(eq < 0, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
                }
            } else if (firstDeleted == UINT32_MAX) {
                firstDeleted = i;
            }
            i = (i + 1u) & mask;
        }
    } else if (ch_is_number(raw)) {
        const double d = ch_u64_to_f64(raw);
        if (__builtin_expect(d != d, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
        key = (d == 0.0) ? 0u : raw;
        hash = ch_coll_mix(key);
        byAddress = 0u;
        const uint32_t mask = t->slotCount - 1u;
        const uint32_t *slots = t->slots;
        ChCollEntry *entries = t->entries;
        uint32_t i = hash & mask;
        uint32_t firstDeleted = UINT32_MAX;
        for (;;) {
            const uint32_t s = slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                insertSlot = (firstDeleted != UINT32_MAX) ? firstDeleted : i;
                break;
            }
            if (s != CH_COLL_DELETED_SLOT) {
                ChCollEntry *e = &entries[s - 1u];
                if (e->key == key) {
                    e->value = val;
                    ip++;
                    regs[dst] = thisVal;
                    CH_TC_DISPATCH();
                }
            } else if (firstDeleted == UINT32_MAX) {
                firstDeleted = i;
            }
            i = (i + 1u) & mask;
        }
    } else {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    /* Not present: fast in-capacity append without realloc/rebuild (zero function calls). */
    const uint32_t pos = t->count;
    if (__builtin_expect(pos >= t->cap || ((uint64_t)t->used + 1u) * 2u > (uint64_t)t->slotCount, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const ChCollEntry ne = { key, val, hash, 1u, byAddress, 0u };
    t->entries[pos] = ne;
    t->count = pos + 1u;
    t->liveCount++;
    if (byAddress != 0u) {
        if (t->addressKeys == 0u) {
            t->minorGCs = vm->minorGCs;
            t->majorGCs = vm->majorGCs;
            t->youngAddressKeys = 0u;
            t->validEpoch = vm->gcEpoch;
        }
        t->addressKeys++;
        const uint32_t koff = (uint32_t)key;
        if (koff >= vm->nurseryStart && koff < vm->nurseryEnd) {
            if (t->youngAddressKeys == 0u) t->minorGCs = vm->minorGCs;
            t->youngAddressKeys = 1u;
        }
    }
    if (t->slots[insertSlot] == CH_COLL_EMPTY_SLOT) {
        t->used++;
    }
    t->slots[insertSlot] = pos + 1u;
    ip++;
    regs[dst] = thisVal;
    CH_TC_DISPATCH();
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Quickened static closure method dispatch (e.g. Cls.method())
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_static(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t clOff;
    if (__builtin_expect(!ch_interp_get_static_closure_off(cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &clOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_builtin(CH_TC_PARAMS) {
    if (__builtin_expect(vm->hasFuelLimit != 0u, 0)) CH_TC_TAIL(ch_tc_call_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    if (__builtin_expect(!ch_is_object(callee), 0)) CH_TC_TAIL(ch_tc_call_slow);
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(off == 0u, 0)) CH_TC_TAIL(ch_tc_call_slow);
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + off, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux == CH_NATIVE_FAST_NONE, 0)) {
        CH_TC_TAIL(ch_tc_call_slow);
    }
    const uint16_t bKind = nhdr.aux;
    if (bKind == CH_NATIVE_FAST_BOUND) {
        if (__builtin_expect(ch_interp_bound_frame(vm, fp, ip, ics, off, &regs[reg + 1u], argc, dst) != NULL, 1)) {
            fp = fp + 1;
            vm->fp = fp;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_slow);
    }
    if (bKind == CH_NATIVE_FAST_CONSTRUCT_ARGS ||
        bKind == CH_NATIVE_FAST_CONSTRUCT_FORWARD ||
        bKind == CH_NATIVE_FAST_REFLECT_CONSTRUCT) {
        const int direct = bKind == CH_NATIVE_FAST_CONSTRUCT_FORWARD ? 2 : (bKind == CH_NATIVE_FAST_CONSTRUCT_ARGS ? 1 : 0);
        if (__builtin_expect(ch_interp_reflect_construct_frame(vm, fp, ip, ics, &regs[reg + 1u], argc, dst, direct) != NULL, 1)) {
            fp = fp + 1;
            vm->fp = fp;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ics = fm->ics;
        CH_TC_TAIL(ch_tc_call_slow);
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_interp_call_builtin(vm, bKind, CH_ETAG_UNDEFINED, &regs[reg + 1u], argc, &out), 1)) {
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_slow);
}

/* Spill-free quickened async helper calls (__ch_await_then / __ch_async_promise / __ch_async_resolve). */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_async(CH_TC_PARAMS) {
    if (__builtin_expect(vm->hasFuelLimit != 0u, 0)) CH_TC_TAIL(ch_tc_call_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    if (__builtin_expect(!ch_is_object(callee), 0)) CH_TC_TAIL(ch_tc_call_slow);
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(off == 0u, 0)) CH_TC_TAIL(ch_tc_call_slow);
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + off, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_slow);
    }
    const uint16_t bKind = nhdr.aux;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (bKind == CH_NATIVE_FAST_AWAIT_THEN && argc == 2u) {
        if (__builtin_expect(ch_interp_await_then_step_fast(vm, regs[reg + 1u], regs[(uint8_t)(reg + 2u)]), 1)) {
            regs[dst] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_slow);
    }
    if (bKind == CH_NATIVE_FAST_ASYNC_PROMISE) {
        if (__builtin_expect(ch_interp_async_promise_fast(vm, &out), 1)) {
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_slow);
    }
    if (bKind == CH_NATIVE_FAST_ASYNC_RESOLVE && argc >= 1u) {
        const uint64_t rv = argc >= 2u ? regs[(uint8_t)(reg + 2u)] : CH_ETAG_UNDEFINED;
        if (__builtin_expect(ch_interp_async_resolve_fast(vm, regs[reg + 1u], rv), 1)) {
            regs[dst] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_slow);
    }
    CH_TC_TAIL(ch_tc_call_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_this_builtin(CH_TC_PARAMS) {
    if (__builtin_expect(vm->hasFuelLimit != 0u, 0)) CH_TC_TAIL(ch_tc_call_this_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    if (__builtin_expect(!ch_is_object(callee), 0)) CH_TC_TAIL(ch_tc_call_this_slow);
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(off == 0u, 0)) CH_TC_TAIL(ch_tc_call_this_slow);
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + off, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux == CH_NATIVE_FAST_NONE, 0)) {
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    const uint64_t thisVal = regs[(uint8_t)(reg + 1u)];
    const uint16_t bKind = nhdr.aux;
    uint64_t out = CH_ETAG_UNDEFINED;
    if (bKind == CH_NATIVE_FAST_FN_CALL) {
        if (ch_is_closure(thisVal)) {
            const uint32_t clOff = ch_as_ptr(thisVal);
            if (__builtin_expect(clOff != 0u, 1)) {
                const uint64_t callThis = (argc >= 1u) ? regs[(uint8_t)(reg + 2u)] : CH_ETAG_UNDEFINED;
                const uint8_t callArgStart = (argc >= 1u) ? (uint8_t)(reg + 3u) : (uint8_t)(reg + 2u);
                const uint8_t callArgc = (argc >= 1u) ? (uint8_t)(argc - 1u) : 0u;
                CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, callThis, dst, callArgStart, callArgc, ip, ch_tc_call_this_slow);
            }
        } else if (ch_is_object(thisVal)) {
            const uint32_t toff = ch_as_ptr(thisVal);
            if (__builtin_expect(toff != 0u, 1)) {
                ChCellHeader thdr;
                memcpy(&thdr, cage + toff, sizeof(thdr));
                if (thdr.kind == CH_CELL_NATIVE_FN &&
                    (thdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                    ch_is_direct_interp_builtin_kind(thdr.aux)) {
                    const uint64_t callThis = (argc >= 1u) ? regs[(uint8_t)(reg + 2u)] : CH_ETAG_UNDEFINED;
                    const uint64_t *callArgs = (argc >= 1u) ? &regs[(uint8_t)(reg + 3u)] : &regs[(uint8_t)(reg + 2u)];
                    const uint8_t callArgc = (argc >= 1u) ? (uint8_t)(argc - 1u) : 0u;
                    if (__builtin_expect(ch_interp_call_builtin(vm, thdr.aux, callThis, callArgs, callArgc, &out), 1)) {
                        regs[dst] = out;
                        CH_TC_DISPATCH();
                    }
                }
            }
        }
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    if (bKind == CH_NATIVE_FAST_FN_APPLY || bKind == CH_NATIVE_FAST_REFLECT_APPLY) {
        if (__builtin_expect(ch_interp_apply_frame(vm, fp, ip, ics, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, dst) != NULL, 1)) {
            fp = fp + 1;
            vm->fp = fp;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    if (bKind == CH_NATIVE_FAST_BOUND) {
        if (__builtin_expect(ch_interp_bound_frame(vm, fp, ip, ics, off, &regs[(uint8_t)(reg + 2u)], argc, dst) != NULL, 1)) {
            fp = fp + 1;
            vm->fp = fp;
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    if ((bKind >= CH_NATIVE_FAST_ARRAY_FOR_EACH && bKind <= CH_NATIVE_FAST_ARRAY_FIND_INDEX) ||
        bKind == CH_NATIVE_FAST_ARRAY_REDUCE || bKind == CH_NATIVE_FAST_ARRAY_FLAT_MAP) {
        const int32_t st = ch_interp_array_iter(vm, fp, ip, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out);
        if (__builtin_expect(st == CH_DISPATCH_FALLBACK, 0)) {
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            CH_TC_TAIL(ch_tc_call_this_slow);
        }
        CH_TC_HANDLE_STATUS(st);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    if (bKind == CH_NATIVE_FAST_MAP_FOR_EACH || bKind == CH_NATIVE_FAST_SET_FOR_EACH) {
        const int32_t st = ch_interp_coll_for_each(vm, fp, ip, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out);
        if (__builtin_expect(st == CH_DISPATCH_FALLBACK, 0)) {
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            CH_TC_TAIL(ch_tc_call_this_slow);
        }
        CH_TC_HANDLE_STATUS(st);
        CH_TC_RELOAD_SLOW();
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    if (__builtin_expect(bKind == CH_NATIVE_FAST_REGEXP_EXEC, 0)) {
        if (__builtin_expect(ch_interp_regexp_exec_tail(vm, fp, fm, ip, dst, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out), 1)) {
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    if (__builtin_expect(bKind == CH_NATIVE_FAST_STR_REPLACE, 0)) {
        if (__builtin_expect(ch_interp_str_replace_tail(vm, fp, fm, ip, dst, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out), 1)) {
            regs[dst] = out;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_call_this_slow);
    }
    if (__builtin_expect(ch_interp_call_builtin(vm, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out), 1)) {
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_this_slow);
}
#undef CH_TC_PUSH_CLOSURE_FAST
#undef CH_TC_PUSH_CLOSURE_OFF_FAST

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_slow(CH_TC_PARAMS) {
    ChCallFrame *nxt = ch_interp_construct_frame(vm, fp, regs, ip, ics, w);
    if (__builtin_expect(nxt != NULL, 1)) {
        fp = nxt;
        vm->fp = fp;
        if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_JIT) != 0u, 0)) {
            chamois_jit_record_event(vm, fp->fnId, CH_DEBUG_EVENT_CALL);
        }
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        regs = fp->regs;
        ics = fm->ics;
        CH_TC_DISPATCH();
    }
    uint8_t dst = A_OF(w);
    uint8_t calleeReg = B_OF(w);
    uint8_t argc = C_OF(w);
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (vm->aotHelpers != NULL && vm->aotHelpers->constructGeneric != NULL) {
        CH_TC_HANDLE_STATUS(vm->aotHelpers->constructGeneric(vm, fp, fm->numRegs, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    } else {
        CH_TC_HANDLE_STATUS(vm->ops.construct(vm, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    }
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_construct(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t calleeReg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[calleeReg];
    if (__builtin_expect(!ch_is_closure(callee), 0)) CH_TC_TAIL(ch_tc_construct_slow);
    const uint32_t clOff = ch_as_ptr(callee);
    if (__builtin_expect(clOff == 0, 0)) CH_TC_TAIL(ch_tc_construct_slow);
    ChClosureCell cl;
    memcpy(&cl, cage + clOff, sizeof(cl));
    const uint32_t calleeFnId = cl.header.extra;
    if (__builtin_expect(((cl.header.flags & CH_FLAG_NON_CTOR) | (calleeFnId & CH_UNMAT_FN_BIT)) != 0u || cl.env == 0u, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) |
                          (uintptr_t)cfm->aotFn |
                          (uint64_t)(vm->hasFuelLimit | vm->debugFlags | (uint32_t)vm->gcStress)) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    ChCallFrame *nxt = fp + 1;
    uint64_t *newRegs = regs + fm->numRegs;
    const uint32_t calleeRegs = cfm->numRegs;
    if (__builtin_expect(nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    uint64_t instVal;
    if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0u, 0)) {
        instVal = CH_ETAG_UNDEFINED;
    } else {
        const uint32_t cap = ch_ctor_inline_cap(cfm);
        const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
        const uint32_t objOff = vm->nurseryPtr;
        if (__builtin_expect(objOff + objSize > vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_construct_slow);
        }
        vm->nurseryPtr = objOff + objSize;
        uint8_t *objDst = cage + objOff;
        ChObjectCell oc = { { CH_CELL_OBJECT, 0, (uint16_t)cap, 0 }, 0, cl.env };
        memcpy(objDst, &oc, sizeof(oc));
        uint8_t *slots = objDst + sizeof(ChObjectCell);
        const uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
        if (__builtin_expect(cap == 8u, 1)) {
            memcpy(slots, &undef2, 8);
            memcpy(slots + 8u, &undef2, 8);
            memcpy(slots + 16u, &undef2, 8);
            memcpy(slots + 24u, &undef2, 8);
        } else {
            for (uint32_t i = 0; i < cap; i += 2u) {
                __asm__("" : "+r"(slots));
                memcpy(slots + (size_t)i * 4u, &undef2, 8);
            }
        }
        instVal = CH_PTAG_OBJECT | (uint64_t)objOff;
    }
    const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
    const uint64_t *argSrc = &regs[calleeReg + 1u];
    ch_tc_init_call_regs(newRegs, argSrc, copyCount, calleeRegs);
    nxt->savedIp = ip;
    nxt->savedRegs = regs;
    nxt->savedIcs = ics;
    nxt->savedFm = fm;
    nxt->regs = newRegs;
    nxt->argPtr = argSrc;
    nxt->thisVal = instVal;
    nxt->newTarget = callee;
    ch_frame_store_ids(nxt, calleeFnId, clOff);
    ch_frame_store_argc_dst(nxt, argc, dst);
    fp = nxt;
    vm->fp = fp;
    fm = cfm;
    ip = cfm->code;
    regs = newRegs;
    ics = cfm->ics;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_typeof(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_typeof_fast(vm, cage, regs[B_OF(w)]);
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_ret_construct_err(CH_TC_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    ip = fp->savedIp;
    regs = fp->savedRegs;
    ics = fp->savedIcs;
    fm = fp->savedFm;
    fp--;
    vm->fp = fp;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.derivedCtorReturn(vm, retVal));
    cage = vm->cageBase;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_ret_construct(CH_TC_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    if (!ch_is_object(retVal) && !ch_is_closure(retVal)) {
        if (__builtin_expect(!ch_is_object(fp->thisVal), 0)) {
            CH_TC_TAIL(ch_tc_ret_construct_err);
        }
        retVal = fp->thisVal;
    }
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    regs = fp->savedRegs;
    ics = fp->savedIcs;
    fm = fp->savedFm;
    fp--;
    vm->fp = fp;
    regs[dst] = retVal;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_microtask_next_slow(CH_TC_PARAMS) {
    for (;;) {
        if (vm->microtaskDrainLimit >= 0 && vm->microtaskDrainCount >= vm->microtaskDrainLimit) {
            return CH_DISPATCH_OK;
        }
        if (__builtin_expect(vm->microtasks == NULL || vm->microtaskHead >= vm->microtaskTail ||
                vm->hasFuelLimit != 0u || vm->hostCallFastEnabled == 0u || vm->debugFlags != 0u, 0)) {
            return CH_DISPATCH_OK;
        }
        const ChMicrotaskEntry headEntry = vm->microtasks[vm->microtaskHead];
        if ((headEntry.pad & CH_MICROTASK_FLAG_RESOLVE_PROMISE) != 0u) {
            if (!ch_interp_resolve_pending_promise_fast(vm, headEntry.callback, headEntry.arg0)) {
                return CH_DISPATCH_OK;
            }
            vm->microtaskHead++;
            if (vm->microtaskHead == vm->microtaskTail) {
                vm->microtaskHead = 0u;
                vm->microtaskTail = 0u;
            } else if (vm->microtaskHead >= 256u) {
                const uint32_t live = vm->microtaskTail - vm->microtaskHead;
                memmove(vm->microtasks, vm->microtasks + vm->microtaskHead, (size_t)live * sizeof(ChMicrotaskEntry));
                vm->microtaskHead = 0u;
                vm->microtaskTail = live;
            }
            vm->microtaskDrainCount++;
            continue;
        }
        if (vm->microtaskHead >= 256u) {
            const uint32_t live = vm->microtaskTail - vm->microtaskHead;
            memmove(vm->microtasks, vm->microtasks + vm->microtaskHead, (size_t)live * sizeof(ChMicrotaskEntry));
            vm->microtaskHead = 0u;
            vm->microtaskTail = live;
        }
        break;
    }
    vm->microtaskDrainCount--;
    CH_TC_TAIL(ch_tc_microtask_next);
}

/* Spill-free fast microtask chaining (zero C calls on the common closure-resume path). */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_microtask_next(CH_TC_PARAMS) {
    vm->microtaskDrainCount++;
    if (__builtin_expect(vm->microtaskDrainLimit >= 0 && vm->microtaskDrainCount >= vm->microtaskDrainLimit, 0)) {
        return CH_DISPATCH_OK;
    }
    if (__builtin_expect(vm->microtasks == NULL || vm->microtaskHead >= vm->microtaskTail ||
            vm->hasFuelLimit != 0u || vm->hostCallFastEnabled == 0u || vm->debugFlags != 0u, 0)) {
        return CH_DISPATCH_OK;
    }
    const ChMicrotaskEntry entry = vm->microtasks[vm->microtaskHead];
    if (__builtin_expect((entry.pad & CH_MICROTASK_FLAG_RESOLVE_PROMISE) != 0u || vm->microtaskHead >= 255u, 0)) {
        CH_TC_TAIL(ch_tc_microtask_next_slow);
    }
    if (__builtin_expect(!ch_is_closure(entry.callback), 0)) {
        return CH_DISPATCH_OK;
    }
    const uint32_t clOff = ch_as_ptr(entry.callback);
    if (__builtin_expect(clOff == 0u, 0)) {
        return CH_DISPATCH_OK;
    }
    cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + clOff, sizeof(hdr));
    const uint32_t fnId = hdr.extra;
    if (__builtin_expect(hdr.kind != CH_CELL_CLOSURE ||
            ((hdr.flags & CH_FLAG_CLASS_CTOR) | (fnId & CH_UNMAT_FN_BIT)) != 0u ||
            fnId >= vm->numFuncs, 0)) {
        return CH_DISPATCH_OK;
    }
    ChFuncMeta *cfm = &vm->funcs[fnId];
    if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u, 0)) {
        return CH_DISPATCH_OK;
    }
    const uint32_t argc = (entry.arg0 == CH_ETAG_EMPTY)
        ? 0u
        : (((entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u) ? 2u : 1u);
    const uint32_t numRegs = cfm->numRegs;
    uint64_t *base = fp->regs;
    if (__builtin_expect(argc > numRegs || base + numRegs > vm->regEnd, 0)) {
        return CH_DISPATCH_OK;
    }
    vm->microtaskHead++;
    if (vm->microtaskHead == vm->microtaskTail) {
        vm->microtaskHead = 0u;
        vm->microtaskTail = 0u;
    }
    if (argc >= 1u) base[0] = entry.arg0;
    if (argc >= 2u) base[1] = CH_ETAG_TRUE;
    ch_fill_undefined_regs(base + argc, numRegs - argc);
    fp->argPtr = base;
    fp->thisVal = CH_ETAG_UNDEFINED;
    fp->newTarget = CH_ETAG_UNDEFINED;
    ch_frame_store_ids(fp, fnId, clOff);
    ch_frame_store_argc_dst(fp, (uint16_t)argc, 0u);
    fp->tryDepth = 0;
    vm->microtaskCurSwallow = entry.swallowJSException;
    fm = cfm;
    ip = cfm->code;
    regs = base;
    ics = cfm->ics;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_ret(CH_TC_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    if (__builtin_expect(fp == vm->entryFp, 0)) {
        if (__builtin_expect(vm->dispatchOutRet != NULL, 1)) {
            *vm->dispatchOutRet = retVal;
            return CH_DISPATCH_OK;
        }
        CH_TC_TAIL(ch_tc_microtask_next);
    }
    if (__builtin_expect((fp->newTarget & CH_CONSTRUCT_FRAME_BIT) != 0, 0)) {
        CH_TC_TAIL(ch_tc_ret_construct);
    }
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    regs = fp->savedRegs;
    ics = fp->savedIcs;
    fm = fp->savedFm;
    fp--;
    vm->fp = fp;
    regs[dst] = retVal;
    CH_TC_DISPATCH();
}

/* ENTER_TRY in a frame that runs raw code after its function became warm (see ch_ip_in_code):
 * catchPc is an index in the code of the function, so Swift finds it from the raw code. */
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_enter_try_raw(CH_TC_PARAMS) {
    ChTryHandler *h = &fp->tryStack[fp->tryDepth++];
    h->excReg = A_OF(w);
    h->catchPc = vm->ops.rawCodePc(vm, fp->fnId, ip) + (uint32_t)(int32_t)SBX_OF(w);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_enter_try(CH_TC_PARAMS) {
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        if (__builtin_expect(!ch_ip_in_code(fm, ip), 0)) {
            CH_TC_TAIL(ch_tc_enter_try_raw);
        }
        ChTryHandler *h = &fp->tryStack[fp->tryDepth++];
        h->excReg = A_OF(w);
        h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(w));
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_leave_try(CH_TC_PARAMS) {
    if (fp->tryDepth > 0) {
        fp->tryDepth--;
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_throw(CH_TC_PARAMS) {
    vm->exception = regs[A_OF(w)];
    vm->exceptionPauseReported = 0u;
    CH_TC_TAIL(ch_tc_unwind_throw);
}

/* ---- Inc/Dec, this, instanceof, proto, super, arguments ---- */

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_inc_reg_slow(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_INC_REG, v, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[a] = out;
        CH_TC_DISPATCH();
    }
    double n;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, v, &n));
    CH_TC_RELOAD_SLOW();
    regs[a] = ch_f64_to_u64(n + 1.0);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_inc_reg(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_inc_reg_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_dec_reg_slow(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_DEC_REG, v, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[a] = out;
        CH_TC_DISPATCH();
    }
    double n;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.toNumber(vm, v, &n));
    CH_TC_RELOAD_SLOW();
    regs[a] = ch_f64_to_u64(n - 1.0);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_dec_reg(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) - 1.0);
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_dec_reg_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_load_this_slow(CH_TC_PARAMS) {
    uint64_t tv = fp->thisVal;
    ch_sync_before_slow(vm, fp, ip);
    uint64_t boxed = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.boxThis(vm, tv, &boxed));
    cage = vm->cageBase;
    fp->thisVal = boxed;
    regs[A_OF(w)] = boxed;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_this(CH_TC_PARAMS) {
    uint32_t kind = B_OF(w);
    uint64_t tv;
    if (__builtin_expect(kind <= 1u, 1)) {
        tv = fp->thisVal;
        if (kind == 0u && __builtin_expect(!ch_is_object(tv), 0)) {
            if (tv == CH_ETAG_UNDEFINED || tv == CH_ETAG_NULL) {
                tv = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
            } else if (!ch_is_closure(tv)) {
                CH_TC_TAIL(ch_tc_load_this_slow);
            }
        }
    } else if (kind == 2u) {
        tv = CH_PTAG_CLOSURE | (uint64_t)fp->closure;
    } else {
        tv = fp->newTarget;
    }
    regs[A_OF(w)] = tv;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_instanceof_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    int32_t ioRes = vm->ops.instanceOf(vm, regs[B_OF(w)], regs[C_OF(w)]);
    CH_TC_RELOAD_SLOW();
    if (__builtin_expect(ioRes < 0, 0)) CH_TC_TAIL(ch_tc_unwind_throw);
    regs[A_OF(w)] = ioRes ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_instanceof(CH_TC_PARAMS) {
    const int r = ch_interp_instanceof_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)]);
    if (__builtin_expect(r >= 0, 1)) {
        regs[A_OF(w)] = r ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_instanceof_slow);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_set_proto(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.setProto(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_super_init_slow(CH_TC_PARAMS) {
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.superInit(vm, regs[B_OF(w)], regs[C_OF(w)], &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_super_init(CH_TC_PARAMS) {
    const uint64_t inst = regs[B_OF(w)];
    const uint64_t tc = regs[C_OF(w)];
    if (ch_is_object(inst) && ch_is_closure(tc) && ch_as_ptr(inst) != 0) {
        const uint32_t io = ch_as_ptr(inst);
        ChCellHeader ih;
        memcpy(&ih, cage + io, sizeof(ih));
        uint32_t env;
        memcpy(&env, cage + ch_as_ptr(tc) + offsetof(ChClosureCell, env), sizeof(env));
        if (ih.kind == CH_CELL_OBJECT && env != 0) {
            uint32_t proto;
            memcpy(&proto, cage + io + offsetof(ChObjectCell, proto), sizeof(proto));
            if (proto == env) {
                regs[A_OF(w)] = inst;
                CH_TC_DISPATCH();
            }
        }
    }
    CH_TC_TAIL(ch_tc_super_init_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_load_arguments(CH_TC_PARAMS) {
    uint8_t dst = A_OF(w);
    uint16_t restStart = BX_OF(w);
    uint64_t argsObj;
    if (restStart == 0xFFFFu) {
        if (ch_interp_new_arguments(vm, fp, &argsObj)) {
            regs[dst] = argsObj;
            CH_TC_DISPATCH();
        }
    } else if (ch_interp_new_rest_array(vm, fp, (uint32_t)restStart, &argsObj)) {
        regs[dst] = argsObj;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    CH_TC_HANDLE_STATUS(vm->ops.newArguments(vm, fp, (uint32_t)restStart, &out));
    cage = vm->cageBase;
    regs[dst] = out;
    CH_TC_DISPATCH();
}

/* ---- Fused superinstructions (CH_XOP_*) ---- */

#define CH_TC_FUSED_CMP_JUMP(NAME, CANON, CMP, JUMP_WHEN) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        const int cond = (ch_u64_to_f64(lb) CMP ch_u64_to_f64(rb)); \
        regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
        if (cond == (JUMP_WHEN)) { \
            const int16_t off = SBX_OF(ip[0]); \
            if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) CH_TC_DISPATCH(); \
            ip += off; \
        } \
        ip++; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_TAIL(CANON); \
}

CH_TC_FUSED_CMP_JUMP(lt_jf, ch_tc_lt, <,  0)
CH_TC_FUSED_CMP_JUMP(le_jf, ch_tc_le, <=, 0)
CH_TC_FUSED_CMP_JUMP(gt_jf, ch_tc_gt, >,  0)
CH_TC_FUSED_CMP_JUMP(ge_jf, ch_tc_ge, >=, 0)
CH_TC_FUSED_CMP_JUMP(lt_jt, ch_tc_lt, <,  1)
CH_TC_FUSED_CMP_JUMP(le_jt, ch_tc_le, <=, 1)
CH_TC_FUSED_CMP_JUMP(gt_jt, ch_tc_gt, >,  1)
CH_TC_FUSED_CMP_JUMP(ge_jt, ch_tc_ge, >=, 1)
#undef CH_TC_FUSED_CMP_JUMP

#define CH_TC_FUSED_LOOSE_EQ_JUMP(NAME, CANON, NEGATE, JUMP_WHEN) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const uint64_t lb = regs[B_OF(w)]; \
    const uint64_t rb = regs[C_OF(w)]; \
    int eq; \
    if (ch_is_number(lb) && ch_is_number(rb)) { \
        eq = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)); \
    } else if ((ch_is_object(lb) || ch_is_closure(lb)) && (ch_is_object(rb) || ch_is_closure(rb))) { \
        eq = (lb == rb); \
    } else if (lb == CH_ETAG_NULL || lb == CH_ETAG_UNDEFINED) { \
        eq = (rb == CH_ETAG_NULL || rb == CH_ETAG_UNDEFINED); \
    } else if (rb == CH_ETAG_NULL || rb == CH_ETAG_UNDEFINED) { \
        eq = 0; \
    } else { \
        CH_TC_TAIL(CANON); \
    } \
    const int cond = eq != (NEGATE); \
    regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (cond == (JUMP_WHEN)) { \
        const int16_t off = SBX_OF(ip[0]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) CH_TC_DISPATCH(); \
        ip += off; \
    } \
    ip++; \
    CH_TC_DISPATCH(); \
}

CH_TC_FUSED_LOOSE_EQ_JUMP(eq_jf,  ch_tc_eq,  0, 0)
CH_TC_FUSED_LOOSE_EQ_JUMP(neq_jf, ch_tc_neq, 1, 0)
CH_TC_FUSED_LOOSE_EQ_JUMP(eq_jt,  ch_tc_eq,  0, 1)
CH_TC_FUSED_LOOSE_EQ_JUMP(neq_jt, ch_tc_neq, 1, 1)
#undef CH_TC_FUSED_LOOSE_EQ_JUMP

#define CH_TC_FUSED_STRICT_JUMP(NAME, CANON, NEGATE, JUMP_WHEN) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const uint64_t a = regs[B_OF(w)]; \
    const uint64_t b = regs[C_OF(w)]; \
    int eq; \
    if (ch_is_number(a) && ch_is_number(b)) { \
        eq = (ch_u64_to_f64(a) == ch_u64_to_f64(b)); \
    } else if (a == b) { \
        eq = 1; \
    } else if (__builtin_expect((ch_is_string(a) && ch_is_string(b)) || (ch_is_cell(a) && ch_is_cell(b)), 0)) { \
        CH_TC_TAIL(CANON); \
    } else { \
        eq = 0; \
    } \
    const int cond = eq != (NEGATE); \
    regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (cond == (JUMP_WHEN)) { \
        const int16_t off = SBX_OF(ip[0]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) CH_TC_DISPATCH(); \
        ip += off; \
    } \
    ip++; \
    CH_TC_DISPATCH(); \
}

CH_TC_FUSED_STRICT_JUMP(strict_eq_jf,  ch_tc_strict_eq,  0, 0)
CH_TC_FUSED_STRICT_JUMP(strict_neq_jf, ch_tc_strict_neq, 1, 0)
CH_TC_FUSED_STRICT_JUMP(strict_eq_jt,  ch_tc_strict_eq,  0, 1)
CH_TC_FUSED_STRICT_JUMP(strict_neq_jt, ch_tc_strict_neq, 1, 1)
#undef CH_TC_FUSED_STRICT_JUMP

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_ki_strict_eq_jt(CH_TC_PARAMS) {
    for (;;) {
        const double kd = (double)SBX_OF(w);
        regs[A_OF(w)] = ch_f64_to_u64_nonan(kd);
        const uint32_t w2 = ip[0];
        const uint64_t lb = regs[B_OF(w2)];
        const int cond = ch_is_number(lb) && ch_u64_to_f64(lb) == kd;
        regs[A_OF(w2)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        if (cond) {
            const int16_t off = SBX_OF(ip[1]);
            if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
                ip++;
                CH_TC_DISPATCH();
            }
            ip += 2 + off;
            CH_TC_DISPATCH();
        }
        ip += 2;
        if (OP_OF(ip[0]) != CH_XOP_KI_STRICT_EQ_JT) break;
        w = *ip++;
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_imm_ret(CH_TC_PARAMS) {
    regs[A_OF(w)] = ch_interp_imm_value(B_OF(w));
    w = *ip++;
    CH_TC_TAIL(ch_tc_ret);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_move_ret(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    CH_TC_TAIL(ch_tc_ret);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_move2(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    regs[A_OF(w)] = regs[B_OF(w)];
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_move_call(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL, 0)) {
        const ChTcHandler *_t = (const ChTcHandler *)tbl;
        CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS);
    }
    CH_TC_TAIL(ch_tc_call);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_move_call_method(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL_METHOD, 0)) {
        const ChTcHandler *_t = (const ChTcHandler *)tbl;
        CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS);
    }
    CH_TC_TAIL(ch_tc_call_method);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_undef_prologue(CH_TC_PARAMS) {
    if (__builtin_expect(fp->argc <= C_OF(w), 1)) {
        ip += B_OF(w) - 1u;
        CH_TC_DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_UNDEFINED;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_x_fuse_entry(CH_TC_PARAMS) {
    fm = &vm->funcs[fp->fnId];
    if (__builtin_expect(fm->code == chamois_interp_prep_stub_ptr(), 1)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 0u));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        ics = fm->ics;
        CH_TC_DISPATCH();
    }
    uint32_t *code = (uint32_t *)(uintptr_t)fm->code;
    code[0] = code[fm->codeLen];
    chamois_interp_fuse(code, fm->codeLen, fm->atomMap[fm->atomMapCount], fm->atomMap[fm->atomMapCount + 1u]);
    ip = code;
    ics = fm->ics;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_imm_strict_jmp(CH_TC_PARAMS) {
    const uint64_t kv = ch_interp_imm_value(B_OF(w));
    regs[A_OF(w)] = kv;
    const uint32_t w2 = ip[0];
    const uint32_t w3 = ip[1];
    const uint32_t xr = B_OF(w2) == A_OF(w) ? C_OF(w2) : B_OF(w2);
    const int cond = (regs[xr] == kv) != (OP_OF(w2) == CH_OP_STRICT_NEQ);
    regs[A_OF(w2)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        ip += off;
    }
    ip += 2;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_imm_nullish_jmp(CH_TC_PARAMS) {
    const uint64_t kv = ch_interp_imm_value(B_OF(w));
    regs[A_OF(w)] = kv;
    const uint32_t w2 = ip[0];
    const uint32_t w3 = ip[1];
    const uint32_t xr = B_OF(w2) == A_OF(w) ? C_OF(w2) : B_OF(w2);
    const uint64_t xv = regs[xr];
    const int isNullish = (xv == CH_ETAG_NULL || xv == CH_ETAG_UNDEFINED);
    const int cond = isNullish != (OP_OF(w2) == CH_OP_NEQ);
    regs[A_OF(w2)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        ip += off;
    }
    ip += 2;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_load_cell(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
        const uint32_t cellOff = sv & ~7u;
        regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
        const uint32_t w2 = ip[0];
        uint32_t csv;
        memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(csv != CH_SV_EMPTY, 1)) {
            regs[A_OF(w2)] = ch_unpack_sv_hot(cage, csv);
            ip++;
            CH_TC_DISPATCH();
        }
        CH_TC_DISPATCH();
    }
    regs[A_OF(w)] = ch_unpack_sv(cage, sv);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_store_cell(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CELL, 0)) {
        regs[A_OF(w)] = ch_unpack_sv(cage, sv);
        CH_TC_DISPATCH();
    }
    const uint32_t cellOff = sv & ~7u;
    regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
    const uint32_t w2 = ip[0];
    if (__builtin_expect(C_OF(w2) != 0u, 0)) {
        uint32_t prevSv;
        memcpy(&prevSv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv == CH_SV_EMPTY, 0)) CH_TC_DISPATCH();
    }
    const uint64_t val = regs[B_OF(w2)];
    uint32_t nsv;
    if (__builtin_expect(!ch_interp_pack_sv_noalloc(val, &nsv), 0)) {
        if (__builtin_expect(!ch_is_number(val) || vm->gcStress != 0, 0)) CH_TC_DISPATCH();
        const uint32_t boxOff = vm->nurseryPtr;
        const uint32_t nextOff = boxOff + 16u;
        if (__builtin_expect(nextOff > vm->nurseryEnd || nextOff < boxOff, 0)) CH_TC_DISPATCH();
        uint8_t flags = cage[cellOff + 1];
        if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
                boxOff < vm->barrierLimit, 0)) {
            if (__builtin_expect(vm->remBuf == NULL || vm->remCount >= vm->remCap, 0)) CH_TC_DISPATCH();
            cage[cellOff + 1] = (uint8_t)(flags | CH_FLAG_REMEMBERED);
            vm->remBuf[vm->remCount++] = cellOff;
        }
        vm->nurseryPtr = nextOff;
        ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, 0, 0, 0 };
        memcpy(cage + boxOff, &bhdr, sizeof(bhdr));
        memcpy(cage + boxOff + 8u, &val, sizeof(val));
        nsv = boxOff | CH_STAG_BOXED_DOUBLE;
        memcpy(cage + cellOff + offsetof(ChUpvalCell, slot), &nsv, 4);
        ip++;
        CH_TC_DISPATCH();
    }
    uint8_t flags = cage[cellOff + 1];
    if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, nsv), 0)) {
        if (__builtin_expect(vm->remBuf == NULL || vm->remCount >= vm->remCap, 0)) CH_TC_DISPATCH();
        cage[cellOff + 1] = (uint8_t)(flags | CH_FLAG_REMEMBERED);
        vm->remBuf[vm->remCount++] = cellOff;
    }
    memcpy(cage + cellOff + offsetof(ChUpvalCell, slot), &nsv, 4);
    ip++;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_inc_jmp(CH_TC_PARAMS) {
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (__builtin_expect(ch_is_number(v), 1)) {
        regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
        const int16_t off = SBX_OF(w);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            CH_TC_DISPATCH();
        }
        ip += 1 + off;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_inc_reg);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop2(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        const uint32_t w2 = ip[1];
        if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w2)], &ics[ip[2] >> 16], &hitVal), 1)) {
            regs[A_OF(w2)] = hitVal;
            ip += 3;
            CH_TC_DISPATCH();
        }
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_prop);
}

#define CH_TC_FUSED_ARITH_MOVE(NAME, CANON, OPER) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        const uint64_t res = ch_box_arith_result(ch_u64_to_f64(lb) OPER ch_u64_to_f64(rb)); \
        regs[A_OF(w)] = res; \
        regs[A_OF(ip[0])] = res; \
        ip++; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_TAIL(CANON); \
}

CH_TC_FUSED_ARITH_MOVE(add_move, ch_tc_add, +)
CH_TC_FUSED_ARITH_MOVE(sub_move, ch_tc_sub, -)
CH_TC_FUSED_ARITH_MOVE(mul_move, ch_tc_mul, *)
#undef CH_TC_FUSED_ARITH_MOVE

#define CH_TC_K_INT() \
    const double kd = (double)SBX_OF(w); \
    const uint64_t kb = ch_f64_to_u64_nonan(kd)
#define CH_TC_K_CONST() \
    const uint64_t kb = ch_f64_to_u64_nonan(fm->consts[BX_OF(w)]); \
    const double kd = ch_u64_to_f64(kb)

#define CH_TC_FUSED_K_ARITH(NAME, KLOAD, OPER) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    KLOAD(); \
    regs[A_OF(w)] = kb; \
    const uint32_t w2 = ip[0]; \
    const uint64_t lb = regs[B_OF(w2)]; \
    if (__builtin_expect(ch_is_number(lb), 1)) { \
        regs[A_OF(w2)] = ch_box_arith_result(ch_u64_to_f64(lb) OPER kd); \
        ip++; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_DISPATCH(); \
}

#define CH_TC_FUSED_KI_BITOP(NAME, EXPR) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const int32_t ki = (int32_t)SBX_OF(w); \
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ki); \
    const uint32_t w2 = ip[0]; \
    const uint64_t lb = regs[B_OF(w2)]; \
    if (__builtin_expect(ch_is_number(lb), 1)) { \
        const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb)); \
        regs[A_OF(w2)] = ch_f64_to_u64_nonan((double)(EXPR)); \
        ip++; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_DISPATCH(); \
}

#define CH_TC_FUSED_K_BITOP(NAME, KLOAD, EXPR) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    KLOAD(); \
    regs[A_OF(w)] = kb; \
    const uint32_t w2 = ip[0]; \
    const uint64_t lb = regs[B_OF(w2)]; \
    if (__builtin_expect(ch_is_number(lb), 1)) { \
        const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb)); \
        const int32_t ki = ch_interp_to_i32(kd); \
        regs[A_OF(w2)] = ch_f64_to_u64_nonan((double)(EXPR)); \
        ip++; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_DISPATCH(); \
}

#define CH_TC_FUSED_K_CMP_JF(NAME, KLOAD, CMP) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    KLOAD(); \
    regs[A_OF(w)] = kb; \
    const uint32_t w2 = ip[0]; \
    const uint64_t lb = regs[B_OF(w2)]; \
    if (__builtin_expect(ch_is_number(lb), 1)) { \
        const int cond = (ch_u64_to_f64(lb) CMP kd); \
        regs[A_OF(w2)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
        if (!cond) { \
            const int16_t off = SBX_OF(ip[1]); \
            if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) { \
                ip++; \
                CH_TC_DISPATCH(); \
            } \
            ip += off; \
        } \
        ip += 2; \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_DISPATCH(); \
}

CH_TC_FUSED_K_ARITH(ki_add,     CH_TC_K_INT, +)
CH_TC_FUSED_K_ARITH(ki_sub,     CH_TC_K_INT, -)
CH_TC_FUSED_K_ARITH(ki_mul,     CH_TC_K_INT, *)
CH_TC_FUSED_KI_BITOP(ki_bit_and, li & ki)
CH_TC_FUSED_KI_BITOP(ki_bit_or,  li | ki)
CH_TC_FUSED_KI_BITOP(ki_bit_xor, li ^ ki)
CH_TC_FUSED_KI_BITOP(ki_shl,     (int32_t)((uint32_t)li << ((uint32_t)ki & 31u)))
CH_TC_FUSED_KI_BITOP(ki_shr,     li >> ((uint32_t)ki & 31u))
CH_TC_FUSED_KI_BITOP(ki_ushr,    (uint32_t)li >> ((uint32_t)ki & 31u))
CH_TC_FUSED_K_ARITH(kc_add,     CH_TC_K_CONST, +)
CH_TC_FUSED_K_ARITH(kc_sub,     CH_TC_K_CONST, -)
CH_TC_FUSED_K_ARITH(kc_mul,     CH_TC_K_CONST, *)
CH_TC_FUSED_K_BITOP(kc_bit_and, CH_TC_K_CONST, li & ki)
CH_TC_FUSED_K_BITOP(kc_bit_or,  CH_TC_K_CONST, li | ki)
CH_TC_FUSED_K_BITOP(kc_bit_xor, CH_TC_K_CONST, li ^ ki)
CH_TC_FUSED_K_CMP_JF(ki_lt_jf,         CH_TC_K_INT, <)
CH_TC_FUSED_K_CMP_JF(ki_le_jf,         CH_TC_K_INT, <=)
CH_TC_FUSED_K_CMP_JF(ki_gt_jf,         CH_TC_K_INT, >)
CH_TC_FUSED_K_CMP_JF(ki_ge_jf,         CH_TC_K_INT, >=)
CH_TC_FUSED_K_CMP_JF(ki_eq_jf,         CH_TC_K_INT, ==)
CH_TC_FUSED_K_CMP_JF(ki_neq_jf,        CH_TC_K_INT, !=)
CH_TC_FUSED_K_CMP_JF(ki_strict_eq_jf,  CH_TC_K_INT, ==)
CH_TC_FUSED_K_CMP_JF(ki_strict_neq_jf, CH_TC_K_INT, !=)
CH_TC_FUSED_K_CMP_JF(kc_lt_jf,         CH_TC_K_CONST, <)
CH_TC_FUSED_K_CMP_JF(kc_le_jf,         CH_TC_K_CONST, <=)
CH_TC_FUSED_K_CMP_JF(kc_gt_jf,         CH_TC_K_CONST, >)
CH_TC_FUSED_K_CMP_JF(kc_ge_jf,         CH_TC_K_CONST, >=)
CH_TC_FUSED_K_CMP_JF(kc_eq_jf,         CH_TC_K_CONST, ==)
CH_TC_FUSED_K_CMP_JF(kc_neq_jf,        CH_TC_K_CONST, !=)
CH_TC_FUSED_K_CMP_JF(kc_strict_eq_jf,  CH_TC_K_CONST, ==)
CH_TC_FUSED_K_CMP_JF(kc_strict_neq_jf, CH_TC_K_CONST, !=)
#undef CH_TC_FUSED_K_ARITH
#undef CH_TC_FUSED_KI_BITOP
#undef CH_TC_FUSED_K_BITOP
#undef CH_TC_FUSED_K_CMP_JF
#undef CH_TC_K_INT
#undef CH_TC_K_CONST

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_iter_moves(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    if (OP_OF(w) == CH_XOP_ITER_MOVE3) {
        const uint32_t w1 = *ip++;
        regs[A_OF(w1)] = regs[B_OF(w1)];
    }
    const uint32_t wm = *ip++;
    regs[A_OF(wm)] = regs[B_OF(wm)];
    w = *ip++;
    CH_TC_TAIL(ch_tc_x_iter_step);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_iter_step(CH_TC_PARAMS) {
    const uint32_t c = B_OF(w);
    uint64_t v;
    const int r = ch_interp_array_iter_step(vm, regs[c], regs[c + 1u], regs[c + 2u], &v);
    if (__builtin_expect(r >= 0, 1)) {
        const uint32_t op = OP_OF(w);
        const uint32_t wd = ip[0];
        regs[A_OF(w)] = CH_ETAG_UNDEFINED;
        regs[A_OF(wd)] = r != 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        if (op == CH_XOP_ITER_STEP_NOT) {
            const uint32_t wn = ip[2], wj = ip[3];
            regs[A_OF(wn)] = r != 0 ? CH_ETAG_FALSE : CH_ETAG_TRUE;
            if (r != 0) {
                ip = ip + 4 + SBX_OF(wj);
                CH_TC_DISPATCH();
            }
            ip += 4;
        } else {
            const uint32_t wj = ip[2];
            if (r != 0) {
                ip = ip + 3 + SBX_OF(wj);
                CH_TC_DISPATCH();
            }
            ip += 3;
        }
        if (op != CH_XOP_ITER_STEP) {
            const uint32_t wi = ip[0];
            const uint32_t k = B_OF(wi);
            regs[A_OF(wi)] = k == 1 ? CH_ETAG_NULL : k == 2 ? CH_ETAG_FALSE : k == 3 ? CH_ETAG_TRUE : k == 4 ? CH_ETAG_EMPTY : CH_ETAG_UNDEFINED;
            ip++;
        }
        regs[A_OF(ip[0])] = v;
        ip += 2;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_new_closure_upvals(CH_TC_PARAMS) {
    const uint8_t a = A_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_tc_new_closure_inline(vm, cage, fm->closureBase + BX_OF(w), &out), 0)) {
        CH_TC_TAIL(ch_tc_new_closure_slow);
    }
    regs[a] = out;
    uint8_t *const upvals = cage + ch_as_ptr(out) + sizeof(ChClosureCell);
    for (;;) {
        const uint32_t wu = ip[0];
        if (OP_OF(wu) != CH_OP_SET_CL_UPVAL || A_OF(wu) != a) break;
        uint32_t sv;
        if (__builtin_expect(!ch_interp_pack_sv_noalloc(regs[C_OF(wu)], &sv), 0)) break;
        memcpy(upvals + (size_t)B_OF(wu) * 4u, &sv, 4);
        ip++;
    }
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_typeof_is_slow(CH_TC_PARAMS) {
    const uint64_t t = regs[A_OF(w)];
    const uint32_t w2 = ip[0];
    const uint64_t k = regs[A_OF(w2)];
    const uint32_t w3 = ip[1];
    const int eq = ch_is_string(k) && ch_str_eq_fast(cage, t, k);
    const int cond = (OP_OF(w3) == CH_OP_STRICT_EQ) ? eq : !eq;
    regs[A_OF(w3)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (OP_OF(w) == CH_XOP_TYPEOF_IS) {
        ip += 2;
        CH_TC_DISPATCH();
    }
    const uint32_t w4 = ip[2];
    if ((OP_OF(w4) == CH_OP_JMP_TRUE) == cond) {
        const int16_t off = SBX_OF(w4);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip += off;
    }
    ip += 3;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_typeof_is(CH_TC_PARAMS) {
    const uint64_t t = ch_typeof_fast(vm, cage, regs[B_OF(w)]);
    regs[A_OF(w)] = t;
    const uint32_t w2 = ip[0];
    const uint32_t idx = BX_OF(w2);
    if (__builtin_expect(fm->strPool == NULL || idx >= fm->numStrings, 0)) CH_TC_DISPATCH();
    const uint64_t k = fm->strPool[idx];
    if (__builtin_expect(k == 0u, 0)) CH_TC_DISPATCH();
    regs[A_OF(w2)] = k;
    int eq = (t == k);
    if (!eq && ch_is_string(k)) {
        const uint32_t tp = ch_as_ptr(t);
        const uint32_t kp = ch_as_ptr(k);
        if (tp != 0 && kp != 0) {
            /* Rare non-interned string compare (usually distinct lengths, checked in cold handler). */
            uint32_t tl, kl;
            memcpy(&tl, cage + tp + offsetof(ChCellHeader, extra), 4);
            memcpy(&kl, cage + kp + offsetof(ChCellHeader, extra), 4);
            if (__builtin_expect(tl == kl, 0)) CH_TC_TAIL(ch_tc_x_typeof_is_slow);
        }
    }
    const uint32_t w3 = ip[1];
    const int cond = (OP_OF(w3) == CH_OP_STRICT_EQ) ? eq : !eq;
    regs[A_OF(w3)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (OP_OF(w) == CH_XOP_TYPEOF_IS) {
        ip += 2;
        CH_TC_DISPATCH();
    }
    const uint32_t w4 = ip[2];
    if ((OP_OF(w4) == CH_OP_JMP_TRUE) == cond) {
        const int16_t off = SBX_OF(w4);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip += off;
    }
    ip += 3;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_set_prop_run(CH_TC_PARAMS) {
    const uint32_t objReg = A_OF(ip[0]);
    const uint64_t objVal = regs[objReg];
    if (__builtin_expect(!ch_is_object(objVal), 0)) goto L_canonical;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) goto L_canonical;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & CH_FLAG_FROZEN) != 0, 0)) goto L_canonical;
    const uint32_t addCap = (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER)) != 0 ? 0u : (uint32_t)hdr.aux;
    const int ptrNeedsBarrier = (hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN;
    uint8_t *const slots = cage + off + sizeof(ChObjectCell);
    const uint32_t shape0 = hdr.extra;
    uint32_t shape = shape0;
    for (;;) {
        const ChPicEntry *e0 = &ics[ip[1] >> 16].entries[0];
        if (__builtin_expect(e0->shapeId != shape, 0)) {
            e0 = ch_interp_set_scan(&ics[ip[1] >> 16], shape);
            if (e0 == NULL) break;
        }
        const uint32_t ke = e0->kindEpoch;
        uint32_t slot = e0->slot;
        uint32_t newShape = shape;
        if ((ke & 0xffu) != CH_PIC_OWN_INLINE) {
            const uint32_t epoch = vm->picEpoch;
            newShape = e0->aux;
            if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
                uint32_t objProto;
                memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                if (__builtin_expect(newShape != objProto, 0)) break;
                newShape = CH_PIC_ADD_PROTO_SHAPE(slot);
                slot = CH_PIC_ADD_PROTO_SLOT(slot);
            } else if (__builtin_expect(ke != ((epoch << 8) | CH_PIC_ADD_INLINE), 0)) {
                break;
            }
            if (__builtin_expect(slot >= addCap, 0)) break;
        }
        uint64_t v;
        uint32_t sv;
        const uint32_t kind = OP_OF(w) - CH_XOP_KI_SET_PROP;
        if (kind == 0u) {
            const int32_t k = SBX_OF(w);
            v = ch_f64_to_u64_nonan((double)k);
            sv = ((uint32_t)k << 3) | CH_STAG_SMI;
        } else if (kind == 1u) {
            v = regs[B_OF(w)];
            if (__builtin_expect(!ch_interp_pack_sv_noalloc(v, &sv), 0)) {
                if (v >= CH_FIRST_TAG_BITS || ptrNeedsBarrier || vm->gcStress != 0) break;
                const uint32_t dOff = vm->nurseryPtr;
                if (__builtin_expect(dOff + 16u > vm->nurseryEnd, 0)) break;
                vm->nurseryPtr = dOff + 16u;
                ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, CH_FLAG_BOXED_OWNED, 0, 0 };
                memcpy(cage + dOff, &dh, sizeof(dh));
                memcpy(cage + dOff + 8u, &v, 8u);
                sv = dOff | CH_STAG_BOXED_DOUBLE;
                goto L_store_sv_ready;
            }
        } else if (kind == 2u) {
            static const uint64_t immVals[4] = { CH_ETAG_UNDEFINED, CH_ETAG_NULL, CH_ETAG_FALSE, CH_ETAG_TRUE };
            static const uint32_t immSvs[4] = { CH_SV_UNDEFINED, CH_SV_NULL, CH_SV_FALSE, CH_SV_TRUE };
            const uint32_t k = B_OF(w);
            if (__builtin_expect(k > 3u, 0)) break;
            v = immVals[k];
            sv = immSvs[k];
        } else {
            const uint32_t idx = BX_OF(w);
            if (__builtin_expect(fm->strPool == NULL || idx >= fm->numStrings, 0)) break;
            v = fm->strPool[idx];
            if (__builtin_expect(v == 0u, 0)) break;
            sv = ((uint32_t)v) | CH_STAG_STRING;
        }
        if (__builtin_expect(ptrNeedsBarrier && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) break;
    L_store_sv_ready:
        regs[A_OF(w)] = v;
        memcpy(slots + (size_t)slot * 4u, &sv, 4);
        shape = newShape;
        ip += 2;
        const uint32_t nw = ip[0];
        if (OP_OF(nw) - CH_XOP_KI_SET_PROP >= 4u || A_OF(ip[1]) != objReg) {
            if (shape != shape0) {
                memcpy(cage + off + offsetof(ChCellHeader, extra), &shape, sizeof(shape));
            }
            CH_TC_DISPATCH();
        }
        w = nw;
        ip++;
    }
    if (shape != shape0) {
        memcpy(cage + off + offsetof(ChCellHeader, extra), &shape, sizeof(shape));
    }
L_canonical:
    switch (OP_OF(w) - CH_XOP_KI_SET_PROP) {
        case 0u: CH_TC_TAIL(ch_tc_load_int);
        case 1u: CH_TC_TAIL(ch_tc_move);
        case 2u: CH_TC_TAIL(ch_tc_load_imm);
        default: CH_TC_TAIL(ch_tc_load_str);
    }
}

#define CH_TC_INC_LOOP_BEGIN(NAME) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const uint8_t ia = A_OF(w); \
    const uint64_t iv = regs[ia]; \
    if (__builtin_expect(!ch_is_number(iv), 0)) CH_TC_TAIL(ch_tc_inc_reg); \
    regs[ia] = ch_f64_to_u64_nonan(ch_u64_to_f64(iv) + 1.0); \
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) CH_TC_DISPATCH(); \
    const uint32_t *hp = ip + 1 + SBX_OF(w);

#define CH_TC_INC_LOOP_END(CMP, CW, RHS_KNOWN, RHS) \
    const uint32_t wc = hp[CW]; \
    const uint64_t lb = regs[B_OF(wc)]; \
    const uint64_t rb = (RHS_KNOWN) ? 0 : regs[C_OF(wc)]; \
    if (__builtin_expect(ch_is_number(lb) && ((RHS_KNOWN) || ch_is_number(rb)), 1)) { \
        const double rd = (RHS_KNOWN) ? (RHS) : ch_u64_to_f64(rb); \
        const int cond = (ch_u64_to_f64(lb) CMP rd); \
        regs[A_OF(wc)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
        ip = hp + (CW) + 2; \
        if (__builtin_expect(!cond, 0)) ip += SBX_OF(hp[(CW) + 1]); \
        CH_TC_DISPATCH(); \
    } \
    ip = hp + (CW); \
    CH_TC_DISPATCH(); \
}

#define CH_TC_INC_LOOP_KI(NAME, CMP) \
CH_TC_INC_LOOP_BEGIN(NAME) \
    const uint32_t h0 = hp[0]; \
    const double kd = (double)SBX_OF(h0); \
    regs[A_OF(h0)] = ch_f64_to_u64_nonan(kd); \
CH_TC_INC_LOOP_END(CMP, 1, 1, kd)

#define CH_TC_INC_LOOP_KC(NAME, CMP) \
CH_TC_INC_LOOP_BEGIN(NAME) \
    const uint32_t h0 = hp[0]; \
    const uint64_t kb = ch_f64_to_u64_nonan(fm->consts[BX_OF(h0)]); \
    regs[A_OF(h0)] = kb; \
CH_TC_INC_LOOP_END(CMP, 1, 1, ch_u64_to_f64(kb))

#define CH_TC_INC_LOOP_R(NAME, CMP) \
CH_TC_INC_LOOP_BEGIN(NAME) \
CH_TC_INC_LOOP_END(CMP, 0, 0, 0.0)

#define CH_TC_INC_LOOP_LEN(NAME, CMP) \
CH_TC_INC_LOOP_BEGIN(NAME) \
    const uint32_t h0 = hp[0]; \
    uint64_t lenBits; \
    if (__builtin_expect(!ch_interp_fast_length(cage, regs[B_OF(h0)], &lenBits), 0)) { \
        ip = hp; \
        CH_TC_DISPATCH(); \
    } \
    regs[A_OF(h0)] = lenBits; \
CH_TC_INC_LOOP_END(CMP, 1, 1, ch_u64_to_f64(lenBits))

CH_TC_INC_LOOP_KI(inc_loop_ki_lt, <)
CH_TC_INC_LOOP_KI(inc_loop_ki_le, <=)
CH_TC_INC_LOOP_KC(inc_loop_kc_lt, <)
CH_TC_INC_LOOP_KC(inc_loop_kc_le, <=)
CH_TC_INC_LOOP_R(inc_loop_r_lt, <)
CH_TC_INC_LOOP_R(inc_loop_r_le, <=)
CH_TC_INC_LOOP_LEN(inc_loop_len_lt, <)
CH_TC_INC_LOOP_LEN(inc_loop_len_le, <=)
#undef CH_TC_INC_LOOP_KI
#undef CH_TC_INC_LOOP_KC
#undef CH_TC_INC_LOOP_R
#undef CH_TC_INC_LOOP_LEN
#undef CH_TC_INC_LOOP_BEGIN
#undef CH_TC_INC_LOOP_END

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_ki_get_elem(CH_TC_PARAMS) {
    const uint32_t idx = (uint32_t)SBX_OF(w);
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)idx);
    const uint32_t w2 = ip[0];
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_get_elem_array_idx(cage, regs[B_OF(w2)], idx, &hitVal), 1)) {
        regs[A_OF(w2)] = hitVal;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_inc_get_elem(CH_TC_PARAMS) {
    const uint8_t ir = A_OF(w);
    const uint64_t iv = regs[ir];
    if (__builtin_expect(!ch_is_number(iv), 0)) CH_TC_TAIL(ch_tc_inc_reg);
    const double nv = ch_u64_to_f64(iv) + 1.0;
    regs[ir] = ch_f64_to_u64_nonan(nv);
    uint32_t idx;
    uint64_t hitVal;
    const uint32_t w2 = ip[0];
    if (__builtin_expect(ch_interp_array_index(nv, &idx) && ch_interp_get_elem_array_idx(cage, regs[B_OF(w2)], idx, &hitVal), 1)) {
        regs[A_OF(w2)] = hitVal;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_postinc_get_elem(CH_TC_PARAMS) {
    const uint8_t tmp = A_OF(w);
    const uint8_t ir = B_OF(w);
    const uint64_t iv = regs[ir];
    regs[tmp] = iv;
    if (__builtin_expect(!ch_is_number(iv), 0)) CH_TC_DISPATCH();
    const double ov = ch_u64_to_f64(iv);
    regs[ir] = ch_f64_to_u64_nonan(ov + 1.0);
    uint32_t idx;
    uint64_t hitVal;
    const uint32_t w3 = ip[1];
    if (__builtin_expect(ch_interp_array_index(ov, &idx) && ch_interp_get_elem_array_idx(cage, regs[B_OF(w3)], idx, &hitVal), 1)) {
        regs[A_OF(w3)] = hitVal;
        ip += 2;
        CH_TC_DISPATCH();
    }
    ip++;
    CH_TC_DISPATCH();
}

#define CH_TC_DEC_KI_CMP_JF(NAME, CMP) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const uint8_t r = A_OF(w); \
    const uint64_t rv = regs[r]; \
    if (__builtin_expect(!ch_is_number(rv), 0)) CH_TC_TAIL(ch_tc_dec_reg); \
    const double nv = ch_u64_to_f64(rv) - 1.0; \
    regs[r] = ch_f64_to_u64_nonan(nv); \
    const uint32_t wk = ip[0]; \
    const double kd = (double)SBX_OF(wk); \
    regs[A_OF(wk)] = ch_f64_to_u64_nonan(kd); \
    const uint32_t wc = ip[1]; \
    const int cond = (nv CMP kd); \
    regs[A_OF(wc)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (!cond) { \
        const int16_t off = SBX_OF(ip[2]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) { \
            ip += 2; \
            CH_TC_DISPATCH(); \
        } \
        ip += 3 + off; \
        CH_TC_DISPATCH(); \
    } \
    ip += 3; \
    CH_TC_DISPATCH(); \
}

CH_TC_DEC_KI_CMP_JF(dec_ki_ge_jf, >=)
CH_TC_DEC_KI_CMP_JF(dec_ki_gt_jf, >)
#undef CH_TC_DEC_KI_CMP_JF

#define CH_TC_JMP_DEC_LOOP(NAME, CMP) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) CH_TC_TAIL(ch_tc_jmp); \
    const uint32_t *hp = ip + SBX_OF(w); \
    const uint8_t r = A_OF(hp[0]); \
    const uint64_t rv = regs[r]; \
    if (__builtin_expect(!ch_is_number(rv), 0)) { \
        ip = hp; \
        CH_TC_DISPATCH(); \
    } \
    const double nv = ch_u64_to_f64(rv) - 1.0; \
    regs[r] = ch_f64_to_u64_nonan(nv); \
    const uint32_t wk = hp[1]; \
    const double kd = (double)SBX_OF(wk); \
    regs[A_OF(wk)] = ch_f64_to_u64_nonan(kd); \
    const uint32_t wc = hp[2]; \
    const int cond = (nv CMP kd); \
    regs[A_OF(wc)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    ip = hp + 4; \
    if (__builtin_expect(!cond, 0)) ip += SBX_OF(hp[3]); \
    CH_TC_DISPATCH(); \
}

CH_TC_JMP_DEC_LOOP(jmp_dec_loop_ge, >=)
CH_TC_JMP_DEC_LOOP(jmp_dec_loop_gt, >)
#undef CH_TC_JMP_DEC_LOOP

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_this_get_prop(CH_TC_PARAMS) {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) CH_TC_TAIL(ch_tc_load_this);
    regs[A_OF(w)] = tv;
    if (__builtin_expect(ics != NULL, 1)) {
        const uint32_t w2 = ip[0];
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, tv, &ics[ip[1] >> 16], &hitVal), 1)) {
            regs[A_OF(w2)] = hitVal;
            ip += 2;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_this_set_prop(CH_TC_PARAMS) {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) CH_TC_TAIL(ch_tc_load_this);
    regs[A_OF(w)] = tv;
    if (__builtin_expect(ics != NULL && ch_interp_set_prop_fast(vm, cage, tv, regs[B_OF(ip[0])], &ics[ip[1] >> 16]), 1)) {
        ip += 2;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_this_call_method(CH_TC_PARAMS) {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) CH_TC_TAIL(ch_tc_load_this);
    regs[A_OF(w)] = tv;
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL_METHOD, 0)) {
        const ChTcHandler *_t = (const ChTcHandler *)tbl;
        CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS);
    }
    CH_TC_TAIL(ch_tc_call_method);
}

/* ---- Switch jump / hash tables ---- */

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_switch_int(CH_TC_PARAMS) {
    const uint32_t range = BX_OF(w);
    int32_t minVal;
    memcpy(&minVal, ip, 4);
    const uint32_t slot = ch_switch_int_slot(regs[A_OF(w)], minVal, range);
    int32_t rel;
    memcpy(&rel, (slot < range) ? (ip + 2u + slot) : (ip + 1u), 4);
    ip = ip + 2u + range + rel;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_switch_str_slow(CH_TC_PARAMS) {
    const uint32_t log2Sz = BX_OF(w);
    const uint32_t size = 1u << log2Sz;
    const uint32_t a = A_OF(w);
    while (1) {
        uint32_t needIdx = 0;
        int32_t slot = ch_switch_str_probe(cage, fm->strPool, fm->numStrings, regs[a], ip, log2Sz, &needIdx);
        if (slot >= 0) {
            int32_t rel;
            memcpy(&rel, ((uint32_t)slot < size) ? (ip + 2u + ((uint32_t)slot << 1)) : ip, 4);
            ip = ip + 1u + (size << 1) + rel;
            CH_TC_DISPATCH();
        }
        uint64_t tmp = CH_ETAG_UNDEFINED;
        if (!ch_interp_load_mapped_str(vm, fm, needIdx, &tmp)) {
            ch_sync_before_slow(vm, fp, ip);
            CH_TC_HANDLE_STATUS(vm->ops.loadStr(vm, needIdx, &tmp));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
        }
    }
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_switch_str(CH_TC_PARAMS) {
    const uint32_t log2Sz = BX_OF(w);
    const uint32_t size = 1u << log2Sz;
    uint32_t needIdx = 0;
    int32_t slot = ch_switch_str_probe(cage, fm->strPool, fm->numStrings, regs[A_OF(w)], ip, log2Sz, &needIdx);
    if (__builtin_expect(slot >= 0, 1)) {
        int32_t rel;
        memcpy(&rel, ((uint32_t)slot < size) ? (ip + 2u + ((uint32_t)slot << 1)) : ip, 4);
        ip = ip + 1u + (size << 1) + rel;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_switch_str_slow);
}

/* ---- Dispatch table & entry point ---- */

static const ChTcHandler ch_tc_dispatch[CH_XOP_COUNT] = {
    [CH_OP_NOP] = ch_tc_nop,
    [CH_OP_LOAD_CONST] = ch_tc_load_const,
    [CH_OP_LOAD_INT] = ch_tc_load_int,
    [CH_OP_LOAD_IMM] = ch_tc_load_imm,
    [CH_OP_LOAD_STR] = ch_tc_load_str,
    [CH_OP_MOVE] = ch_tc_move,

    [CH_OP_ADD] = ch_tc_add,
    [CH_OP_SUB] = ch_tc_sub,
    [CH_OP_MUL] = ch_tc_mul,
    [CH_OP_DIV] = ch_tc_div,
    [CH_OP_MOD] = ch_tc_mod,
    [CH_OP_NEG] = ch_tc_neg,
    [CH_OP_NOT] = ch_tc_not,

    [CH_OP_BIT_AND] = ch_tc_bit_and,
    [CH_OP_BIT_OR] = ch_tc_bit_or,
    [CH_OP_BIT_XOR] = ch_tc_bit_xor,
    [CH_OP_SHL] = ch_tc_shl,
    [CH_OP_SHR] = ch_tc_shr,
    [CH_OP_USHR] = ch_tc_ushr,

    [CH_OP_LT] = ch_tc_lt,
    [CH_OP_LE] = ch_tc_le,
    [CH_OP_GT] = ch_tc_gt,
    [CH_OP_GE] = ch_tc_ge,
    [CH_OP_EQ] = ch_tc_eq,
    [CH_OP_NEQ] = ch_tc_neq,
    [CH_OP_STRICT_EQ] = ch_tc_strict_eq,
    [CH_OP_STRICT_NEQ] = ch_tc_strict_neq,

    [CH_OP_JMP] = ch_tc_jmp,
    [CH_OP_JMP_FALSE] = ch_tc_jmp_false,
    [CH_OP_JMP_TRUE] = ch_tc_jmp_true,

    [CH_OP_NEW_OBJECT] = ch_tc_new_object,
    [CH_OP_NEW_ARRAY] = ch_tc_new_array,
    [CH_OP_GET_PROP] = ch_tc_get_prop,
    [CH_OP_SET_PROP] = ch_tc_set_prop,
    [CH_OP_GET_ELEM] = ch_tc_get_elem,
    [CH_OP_SET_ELEM] = ch_tc_set_elem,
    [CH_OP_GET_LENGTH] = ch_tc_get_length,
    [CH_OP_ARRAY_PUSH] = ch_tc_array_push,

    [CH_OP_NEW_CLOSURE] = ch_tc_new_closure,
    [CH_OP_SET_CL_UPVAL] = ch_tc_set_cl_upval,
    [CH_OP_GET_UPVAL] = ch_tc_get_upval,
    [CH_OP_NEW_CELL] = ch_tc_new_cell,
    [CH_OP_LOAD_CELL] = ch_tc_load_cell,
    [CH_OP_STORE_CELL] = ch_tc_store_cell,

    [CH_OP_GET_GLOBAL] = ch_tc_get_global,
    [CH_OP_SET_GLOBAL] = ch_tc_set_global,

    [CH_OP_CALL] = ch_tc_call,
    [CH_OP_CALL_METHOD] = ch_tc_call_method,
    [CH_OP_CONSTRUCT] = ch_tc_construct,
    [CH_OP_TYPEOF] = ch_tc_typeof,

    [CH_OP_RET] = ch_tc_ret,
    [CH_OP_THROW] = ch_tc_throw,
    [CH_OP_ENTER_TRY] = ch_tc_enter_try,
    [CH_OP_LEAVE_TRY] = ch_tc_leave_try,

    [CH_OP_INC_REG] = ch_tc_inc_reg,
    [CH_OP_LOAD_THIS] = ch_tc_load_this,
    [CH_OP_INSTANCEOF] = ch_tc_instanceof,
    [CH_OP_SET_PROTO] = ch_tc_set_proto,
    [CH_OP_SUPER_INIT] = ch_tc_super_init,
    [CH_OP_LOAD_ARGUMENTS] = ch_tc_load_arguments,
    [CH_OP_BIT_NOT] = ch_tc_bit_not,
    [CH_OP_DEC_REG] = ch_tc_dec_reg,
    [CH_OP_CALL_THIS] = ch_tc_call_this,
    [CH_OP_SWITCH_INT] = ch_tc_switch_int,
    [CH_OP_SWITCH_STR] = ch_tc_switch_str,
    [CH_OP_NEW_OBJ_BUF] = ch_tc_new_obj_buf,
    [CH_OP_NEW_ARR_BUF] = ch_tc_new_arr_buf,
    [CH_OP_TAIL_CALL] = ch_tc_tail_call,

    [CH_XOP_LT_JF] = ch_tc_x_lt_jf,
    [CH_XOP_LE_JF] = ch_tc_x_le_jf,
    [CH_XOP_GT_JF] = ch_tc_x_gt_jf,
    [CH_XOP_GE_JF] = ch_tc_x_ge_jf,
    [CH_XOP_EQ_JF] = ch_tc_x_eq_jf,
    [CH_XOP_NEQ_JF] = ch_tc_x_neq_jf,
    [CH_XOP_STRICT_EQ_JF] = ch_tc_x_strict_eq_jf,
    [CH_XOP_STRICT_NEQ_JF] = ch_tc_x_strict_neq_jf,
    [CH_XOP_LT_JT] = ch_tc_x_lt_jt,
    [CH_XOP_LE_JT] = ch_tc_x_le_jt,
    [CH_XOP_GT_JT] = ch_tc_x_gt_jt,
    [CH_XOP_GE_JT] = ch_tc_x_ge_jt,
    [CH_XOP_EQ_JT] = ch_tc_x_eq_jt,
    [CH_XOP_NEQ_JT] = ch_tc_x_neq_jt,
    [CH_XOP_STRICT_EQ_JT] = ch_tc_x_strict_eq_jt,
    [CH_XOP_STRICT_NEQ_JT] = ch_tc_x_strict_neq_jt,
    [CH_XOP_INC_JMP] = ch_tc_x_inc_jmp,
    [CH_XOP_GET_PROP2] = ch_tc_x_get_prop2,
    [CH_XOP_ADD_MOVE] = ch_tc_x_add_move,
    [CH_XOP_SUB_MOVE] = ch_tc_x_sub_move,
    [CH_XOP_MUL_MOVE] = ch_tc_x_mul_move,
    [CH_XOP_KI_ADD] = ch_tc_x_ki_add,
    [CH_XOP_KI_SUB] = ch_tc_x_ki_sub,
    [CH_XOP_KI_MUL] = ch_tc_x_ki_mul,
    [CH_XOP_KI_BIT_AND] = ch_tc_x_ki_bit_and,
    [CH_XOP_KI_BIT_OR] = ch_tc_x_ki_bit_or,
    [CH_XOP_KI_BIT_XOR] = ch_tc_x_ki_bit_xor,
    [CH_XOP_KI_SHL] = ch_tc_x_ki_shl,
    [CH_XOP_KI_SHR] = ch_tc_x_ki_shr,
    [CH_XOP_KI_USHR] = ch_tc_x_ki_ushr,
    [CH_XOP_KC_ADD] = ch_tc_x_kc_add,
    [CH_XOP_KC_SUB] = ch_tc_x_kc_sub,
    [CH_XOP_KC_MUL] = ch_tc_x_kc_mul,
    [CH_XOP_KC_BIT_AND] = ch_tc_x_kc_bit_and,
    [CH_XOP_KC_BIT_OR] = ch_tc_x_kc_bit_or,
    [CH_XOP_KC_BIT_XOR] = ch_tc_x_kc_bit_xor,
    [CH_XOP_KI_LT_JF] = ch_tc_x_ki_lt_jf,
    [CH_XOP_KI_LE_JF] = ch_tc_x_ki_le_jf,
    [CH_XOP_KI_GT_JF] = ch_tc_x_ki_gt_jf,
    [CH_XOP_KI_GE_JF] = ch_tc_x_ki_ge_jf,
    [CH_XOP_KI_EQ_JF] = ch_tc_x_ki_eq_jf,
    [CH_XOP_KI_NEQ_JF] = ch_tc_x_ki_neq_jf,
    [CH_XOP_KI_STRICT_EQ_JF] = ch_tc_x_ki_strict_eq_jf,
    [CH_XOP_KI_STRICT_NEQ_JF] = ch_tc_x_ki_strict_neq_jf,
    [CH_XOP_KC_LT_JF] = ch_tc_x_kc_lt_jf,
    [CH_XOP_KC_LE_JF] = ch_tc_x_kc_le_jf,
    [CH_XOP_KC_GT_JF] = ch_tc_x_kc_gt_jf,
    [CH_XOP_KC_GE_JF] = ch_tc_x_kc_ge_jf,
    [CH_XOP_KC_EQ_JF] = ch_tc_x_kc_eq_jf,
    [CH_XOP_KC_NEQ_JF] = ch_tc_x_kc_neq_jf,
    [CH_XOP_KC_STRICT_EQ_JF] = ch_tc_x_kc_strict_eq_jf,
    [CH_XOP_KC_STRICT_NEQ_JF] = ch_tc_x_kc_strict_neq_jf,
    [CH_XOP_KI_SET_PROP] = ch_tc_x_set_prop_run,
    [CH_XOP_INC_LOOP_KI_LT] = ch_tc_x_inc_loop_ki_lt,
    [CH_XOP_INC_LOOP_KI_LE] = ch_tc_x_inc_loop_ki_le,
    [CH_XOP_INC_LOOP_KC_LT] = ch_tc_x_inc_loop_kc_lt,
    [CH_XOP_INC_LOOP_KC_LE] = ch_tc_x_inc_loop_kc_le,
    [CH_XOP_INC_LOOP_R_LT] = ch_tc_x_inc_loop_r_lt,
    [CH_XOP_INC_LOOP_R_LE] = ch_tc_x_inc_loop_r_le,
    [CH_XOP_INC_LOOP_LEN_LT] = ch_tc_x_inc_loop_len_lt,
    [CH_XOP_INC_LOOP_LEN_LE] = ch_tc_x_inc_loop_len_le,
    [CH_XOP_MV_SET_PROP] = ch_tc_x_set_prop_run,
    [CH_XOP_IMM_SET_PROP] = ch_tc_x_set_prop_run,
    [CH_XOP_STR_SET_PROP] = ch_tc_x_set_prop_run,
    [CH_XOP_TYPEOF_IS] = ch_tc_x_typeof_is,
    [CH_XOP_TYPEOF_IS_JMP] = ch_tc_x_typeof_is,
    [CH_XOP_NEW_CLOSURE_UPVALS] = ch_tc_x_new_closure_upvals,
    [CH_XOP_ITER_STEP] = ch_tc_x_iter_step,
    [CH_XOP_ITER_STEP_IMM] = ch_tc_x_iter_step,
    [CH_XOP_ITER_STEP_NOT] = ch_tc_x_iter_step,
    [CH_XOP_ITER_MOVE3] = ch_tc_x_iter_moves,
    [CH_XOP_ITER_MOVE2] = ch_tc_x_iter_moves,
    [CH_XOP_KI_STRICT_EQ_JT] = ch_tc_x_ki_strict_eq_jt,
    [CH_XOP_UPVAL_LOAD_CELL] = ch_tc_x_upval_load_cell,
    [CH_XOP_UPVAL_STORE_CELL] = ch_tc_x_upval_store_cell,
    [CH_XOP_IMM_STRICT_JMP] = ch_tc_x_imm_strict_jmp,
    [CH_XOP_IMM_NULLISH_JMP] = ch_tc_x_imm_nullish_jmp,
    [CH_XOP_IMM_RET] = ch_tc_x_imm_ret,
    [CH_XOP_MOVE_RET] = ch_tc_x_move_ret,
    [CH_XOP_MOVE2] = ch_tc_x_move2,
    [CH_XOP_MOVE_CALL] = ch_tc_x_move_call,
    [CH_XOP_MOVE_CALL_METHOD] = ch_tc_x_move_call_method,
    [CH_XOP_KI_ARRAY_PUSH] = ch_tc_array_push,
    [CH_XOP_KC_ARRAY_PUSH] = ch_tc_array_push,
    [CH_XOP_MV_ARRAY_PUSH] = ch_tc_array_push,
    [CH_XOP_IMM_ARRAY_PUSH] = ch_tc_array_push,
    [CH_XOP_STR_ARRAY_PUSH] = ch_tc_array_push,
    [CH_XOP_KI_GET_ELEM] = ch_tc_x_ki_get_elem,
    [CH_XOP_INC_GET_ELEM] = ch_tc_x_inc_get_elem,
    [CH_XOP_POSTINC_GET_ELEM] = ch_tc_x_postinc_get_elem,
    [CH_XOP_DEC_KI_GE_JF] = ch_tc_x_dec_ki_ge_jf,
    [CH_XOP_DEC_KI_GT_JF] = ch_tc_x_dec_ki_gt_jf,
    [CH_XOP_JMP_DEC_LOOP_GE] = ch_tc_x_jmp_dec_loop_ge,
    [CH_XOP_JMP_DEC_LOOP_GT] = ch_tc_x_jmp_dec_loop_gt,
    [CH_XOP_THIS_GET_PROP] = ch_tc_x_this_get_prop,
    [CH_XOP_THIS_SET_PROP] = ch_tc_x_this_set_prop,
    [CH_XOP_THIS_CALL_METHOD] = ch_tc_x_this_call_method,
    [CH_XOP_GET_PROP_MEGA] = ch_tc_x_get_prop_mega,
    [CH_XOP_CALL_METHOD_MEGA] = ch_tc_x_call_method_mega,
    [CH_XOP_CALL_METHOD_JSI] = ch_tc_x_call_method_jsi,
    [CH_XOP_CALL_METHOD_BUILTIN] = ch_tc_x_call_method_builtin,
    [CH_XOP_CALL_METHOD_BUILTIN_DEAD] = ch_tc_x_call_method_builtin_dead,
    [CH_XOP_CALL_METHOD_PROMISE_RESOLVE] = ch_tc_x_call_method_promise_resolve,
    [CH_XOP_CALL_METHOD_MAP_GET] = ch_tc_x_call_method_map_get,
    [CH_XOP_CALL_METHOD_MAP_SET] = ch_tc_x_call_method_map_set,
    [CH_XOP_CALL_METHOD_STATIC] = ch_tc_x_call_method_static,
    [CH_XOP_CALL_BUILTIN] = ch_tc_x_call_builtin,
    [CH_XOP_CALL_ASYNC] = ch_tc_x_call_async,
    [CH_XOP_GET_ELEM_BYVAL] = ch_tc_x_get_elem_byval,
    [CH_XOP_SET_ELEM_BYVAL] = ch_tc_x_set_elem_byval,
    [CH_XOP_GET_PROP_PRIM] = ch_tc_x_get_prop_prim,
    [CH_XOP_CALL_THIS_BUILTIN] = ch_tc_x_call_this_builtin,
    [CH_XOP_UNDEF_PROLOGUE] = ch_tc_x_undef_prologue,
    [CH_XOP_FUSE_ENTRY] = ch_tc_x_fuse_entry,
};

static CH_NOINLINE int32_t chamois_drain_c_microtasks_tail(ChVmState *vm, int32_t maxTasks, int32_t *outRan) {
    *outRan = 0;
    if (maxTasks == 0 || vm->microtasks == NULL || vm->microtaskHead >= vm->microtaskTail ||
        vm->hasFuelLimit != 0u || vm->hostCallFastEnabled == 0u || vm->debugFlags != 0u ||
        vm->hostCallDepth >= vm->hostCallDepthMax) {
        return CH_DISPATCH_FALLBACK;
    }
    const ChMicrotaskEntry entry = vm->microtasks[vm->microtaskHead];
    if (!ch_is_closure(entry.callback)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t clOff = ch_as_ptr(entry.callback);
    if (clOff == 0u) {
        return CH_DISPATCH_FALLBACK;
    }
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + clOff, sizeof(hdr));
    const uint32_t fnId = hdr.extra;
    if (hdr.kind != CH_CELL_CLOSURE ||
        ((hdr.flags & CH_FLAG_CLASS_CTOR) | (fnId & CH_UNMAT_FN_BIT)) != 0u ||
        fnId >= vm->numFuncs) {
        return CH_DISPATCH_FALLBACK;
    }
    ChFuncMeta *fm = &vm->funcs[fnId];
    if ((((uint64_t)(fm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)fm->aotFn) != 0u) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t argc = (entry.arg0 == CH_ETAG_EMPTY)
        ? 0u
        : (((entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u) ? 2u : 1u);
    const uint32_t numRegs = fm->numRegs;
    ChCallFrame *prevFp = vm->fp;
    ChCallFrame *frame;
    uint64_t *base;
    if (prevFp != NULL) {
        frame = prevFp + 1;
        base = prevFp->regs + vm->funcs[prevFp->fnId].numRegs;
    } else {
        frame = vm->frames;
        base = vm->regStack;
    }
    if (argc > numRegs || frame >= vm->frameEnd || base + numRegs > vm->regEnd) {
        return CH_DISPATCH_FALLBACK;
    }

    vm->microtaskHead++;
    if (vm->microtaskHead == vm->microtaskTail) {
        vm->microtaskHead = 0u;
        vm->microtaskTail = 0u;
    } else if (vm->microtaskHead >= 256u) {
        const uint32_t live = vm->microtaskTail - vm->microtaskHead;
        memmove(vm->microtasks, vm->microtasks + vm->microtaskHead, (size_t)live * sizeof(ChMicrotaskEntry));
        vm->microtaskHead = 0u;
        vm->microtaskTail = live;
    }

    if (argc >= 1u) base[0] = entry.arg0;
    if (argc >= 2u) base[1] = CH_ETAG_TRUE;
    ch_fill_undefined_regs(base + argc, numRegs - argc);
    frame->savedIp = NULL;
    frame->savedRegs = NULL;
    frame->savedIcs = NULL;
    frame->savedFm = NULL;
    frame->regs = base;
    frame->argPtr = base;
    frame->fnId = fnId;
    frame->closure = clOff;
    frame->thisVal = CH_ETAG_UNDEFINED;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = (uint16_t)argc;
    frame->dstReg = 0;
    frame->tryDepth = 0;

    ChCallFrame *prevEntry = vm->entryFp;
    uint64_t *prevOutRet = vm->dispatchOutRet;
    const int32_t prevLimit = vm->microtaskDrainLimit;
    const int32_t prevCount = vm->microtaskDrainCount;
    const uint32_t prevSwallow = vm->microtaskCurSwallow;
    vm->entryFp = frame;
    vm->dispatchOutRet = NULL;
    vm->microtaskDrainLimit = maxTasks;
    vm->microtaskDrainCount = 0;
    vm->microtaskCurSwallow = entry.swallowJSException;
    vm->fp = frame;
    vm->hostCallDepth++;

    const uint32_t *ip = fm->code;
    uint32_t w = *ip++;
    int32_t st = ch_tc_dispatch[OP_OF(w)](
        vm, frame, fm, ip, base, fm->ics, vm->cageBase,
        (const void *)ch_tc_dispatch, w
    );

    *outRan = vm->microtaskDrainCount;
    vm->hostCallDepth--;
    vm->fp = prevFp;
    vm->entryFp = prevEntry;
    vm->dispatchOutRet = prevOutRet;
    vm->microtaskDrainLimit = prevLimit;
    vm->microtaskDrainCount = prevCount;
    vm->microtaskCurSwallow = prevSwallow;
    return st;
}

static CH_NOINLINE int32_t chamois_dispatch_run_tail(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    ChCallFrame *prevEntry = vm->entryFp;
    uint64_t *prevOutRet = vm->dispatchOutRet;
    vm->entryFp = entryFp;
    vm->dispatchOutRet = outRet;

    ChFuncMeta *fm = &vm->funcs[entryFp->fnId];
    const uint32_t *ip = fm->code;
    uint32_t w = *ip++;
    int32_t st = ch_tc_dispatch[OP_OF(w)](
        vm, entryFp, fm, ip, entryFp->regs, fm->ics, vm->cageBase,
        (const void *)ch_tc_dispatch, w
    );

    vm->entryFp = prevEntry;
    vm->dispatchOutRet = prevOutRet;
    return st;
}

/* Zero-frame leaf fast path for trivial 1-to-2 instruction JSI/host callbacks (`() => {}`,
 * `(x) => x`, `(a, b) => a + b`, `(x) => x * 2`) so they avoid saving/restoring all
 * callee-saved registers across the preserve_none entry boundary. */
int32_t chamois_dispatch_run(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    if (__builtin_expect(vm->debugFlags == 0u, 1)) {
        const uint32_t *ip = vm->funcs[entryFp->fnId].code;
        const uint32_t w0 = ip[0];
        const uint32_t op0 = OP_OF(w0);
        const uint64_t *regs = entryFp->regs;
        if (op0 == CH_XOP_IMM_RET) {
            *outRet = ch_interp_imm_value(B_OF(w0));
            return CH_DISPATCH_OK;
        }
        if (op0 == CH_OP_RET) {
            *outRet = regs[A_OF(w0)];
            return CH_DISPATCH_OK;
        }
        if (op0 == CH_XOP_MOVE_RET) {
            *outRet = regs[B_OF(w0)];
            return CH_DISPATCH_OK;
        }
        if (op0 == CH_OP_ADD || op0 == CH_OP_SUB || op0 == CH_OP_MUL) {
            const uint32_t w1 = ip[1];
            if (OP_OF(w1) == CH_OP_RET && A_OF(w1) == A_OF(w0)) {
                const uint64_t lb = regs[B_OF(w0)];
                const uint64_t rb = regs[C_OF(w0)];
                if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
                    const double l = ch_u64_to_f64(lb);
                    const double r = ch_u64_to_f64(rb);
                    *outRet = ch_box_arith_result(op0 == CH_OP_ADD ? (l + r) : (op0 == CH_OP_SUB ? (l - r) : (l * r)));
                    return CH_DISPATCH_OK;
                }
            }
        } else if (op0 == CH_XOP_KI_ADD || op0 == CH_XOP_KI_SUB || op0 == CH_XOP_KI_MUL) {
            const uint32_t w1 = ip[1];
            const uint32_t w2 = ip[2];
            if (OP_OF(w2) == CH_OP_RET && A_OF(w2) == A_OF(w1)) {
                const uint64_t lb = regs[B_OF(w1)];
                if (__builtin_expect(ch_is_number(lb), 1)) {
                    const double l = ch_u64_to_f64(lb);
                    const double r = (double)SBX_OF(w0);
                    *outRet = ch_box_arith_result(op0 == CH_XOP_KI_ADD ? (l + r) : (op0 == CH_XOP_KI_SUB ? (l - r) : (l * r)));
                    return CH_DISPATCH_OK;
                }
            }
        }
    }
    return chamois_dispatch_run_tail(vm, entryFp, outRet);
}

#undef CH_TC_PARAMS
#undef CH_TC_ARGS
#undef CH_TC_DISPATCH
#undef CH_TC_TAIL
#undef CH_TC_HANDLE_STATUS
#undef CH_TC_RELOAD_SLOW
#undef CH_TC_ALIGN
