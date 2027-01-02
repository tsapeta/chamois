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

// On Apple platforms the handlers have a section of their own. In the section of all other code, their alignment would be
// the alignment of the section. Then each function of a prelinked library (`ld -r`) has a fixed address modulo 32, and the
// linker of an app adds padding after each function that it removes (about 34 KB in the engine for React Native).
#if defined(__APPLE__)
#  define CH_TC_SECTION __attribute__((section("__TEXT,__ch_interp,regular,pure_instructions")))
#else
#  define CH_TC_SECTION
#endif
#if defined(__aarch64__) || defined(_M_ARM64)
#  define CH_TC_ALIGN __attribute__((aligned(32))) CH_TC_SECTION
#else
#  define CH_TC_ALIGN __attribute__((aligned(16))) CH_TC_SECTION
#endif

#define CH_TC_DISPATCH() do { \
    w = *ip++; \
    const ChTcHandler *_t = (const ChTcHandler *)tbl; \
    CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS); \
} while (0)

#define CH_TC_TAIL(fn) do { \
    CH_MUSTTAIL return (fn)(CH_TC_ARGS); \
} while (0)

/* CH_TC_DISPATCH for one of several exits of a handler. The empty `asm` keeps the compiler from
 * joining the exits, so each one is a straight line of instructions. */
#define CH_TC_DISPATCH_OWN() do { \
    w = *ip++; \
    ChTcHandler _t = ((const ChTcHandler *)tbl)[OP_OF(w)]; \
    __asm__ volatile("" : "+r"(_t)); \
    CH_MUSTTAIL return _t(CH_TC_ARGS); \
} while (0)

/* Stores the SmallValue `SV` as a value in the register `DST`, and runs the instruction that is
 * `ADV` words after `ip`. Objects, numbers, and strings each have their own exit. */
#define CH_TC_SET_SV_DISPATCH(DST, SV, ADV) do { \
    const uint32_t _sv = (SV); \
    uint64_t *const _rd = &regs[(DST)]; \
    if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_OBJECT, 1)) { \
        *_rd = CH_PTAG_OBJECT | (uint64_t)_sv; \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) { \
        const double _d = (double)((int32_t)_sv >> 3); \
        memcpy(_rd, &_d, 8); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_STRING, 1)) { \
        *_rd = CH_PTAG_STRING | (uint64_t)(_sv ^ CH_STAG_STRING); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    *_rd = ch_unpack_sv_hot(cage, _sv); \
    ip += (ADV); \
    CH_TC_DISPATCH_OWN(); \
} while (0)

/* Same as CH_TC_SET_SV_DISPATCH, with straight-line exits for closures and cells (symbols/BigInts)
 * while keeping CH_STAG_OBJECT (tag 0) as the zero-branch fall-through path. */
#define CH_TC_SET_UPVAL_SV_DISPATCH(DST, SV, ADV) do { \
    const uint32_t _sv = (SV); \
    uint64_t *const _rd = &regs[(DST)]; \
    const uint32_t _tag = _sv & CH_STAG_MASK; \
    if (__builtin_expect(_tag == CH_STAG_OBJECT, 1)) { \
        *_rd = CH_PTAG_OBJECT | (uint64_t)_sv; \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (_tag == CH_STAG_CLOSURE) { \
        *_rd = CH_PTAG_CLOSURE | (uint64_t)(_sv ^ CH_STAG_CLOSURE); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (_tag == CH_STAG_STRING) { \
        *_rd = CH_PTAG_STRING | (uint64_t)(_sv ^ CH_STAG_STRING); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (_tag == CH_STAG_SMI) { \
        const double _d = (double)((int32_t)_sv >> 3); \
        memcpy(_rd, &_d, 8); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    if (_tag == CH_STAG_CELL) { \
        *_rd = CH_PTAG_CELL | (uint64_t)(_sv ^ CH_STAG_CELL); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    *_rd = ch_unpack_sv_hot(cage, _sv); \
    ip += (ADV); \
    CH_TC_DISPATCH_OWN(); \
} while (0)

/* Sets `OFF` to the cage offset of the object value `V`. Runs `ELSE` when `V` is not an object. (The
 * `asm` keeps two short branches instead of one long comparison.) */
#define CH_TC_OBJECT_OFF(OFF, V, ELSE) \
    uint64_t OFF = (V) ^ CH_PTAG_OBJECT; \
    if (__builtin_expect((OFF >> 32) != 0u, 0)) { ELSE; } \
    __asm__("" : "+r"(OFF)); \
    if (__builtin_expect(OFF == 0u, 0)) { ELSE; }

/* 1 when both values are strings with different lengths or different first bytes. 0 says nothing. */
static inline __attribute__((always_inline)) int ch_tc_strings_differ(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (!ch_is_string(a) || !ch_is_string(b)) return 0;
    const uint32_t oa = ch_as_ptr(a), ob = ch_as_ptr(b);
    if (__builtin_expect(oa == 0u || ob == 0u, 0)) return 0;
    ChCellHeader ha, hb;
    memcpy(&ha, cage + oa, sizeof(ha));
    memcpy(&hb, cage + ob, sizeof(hb));
    if (ha.extra != hb.extra) return 1;
    if (__builtin_expect(ha.kind != CH_CELL_STRING_INLINE || hb.kind != CH_CELL_STRING_INLINE || ha.extra == 0u, 0)) return 0;
    return cage[oa + sizeof(ChStringInlineCell)] != cage[ob + sizeof(ChStringInlineCell)];
}

/* The slot of an own inline property of the object `v`, when `v` is a plain object with the shape in
 * the first entry of the cache. NULL in all other cases. */
static inline __attribute__((always_inline)) const uint8_t *ch_tc_own_slot(const uint8_t *cage, uint64_t v, const ChPic4 *ic) {
    CH_TC_OBJECT_OFF(off, v, return NULL)
    const uint8_t *const cell = cage + off;
    uint32_t shape;
    memcpy(&shape, cell + offsetof(ChCellHeader, extra), 4);
    const uint32_t kind = cell[offsetof(ChCellHeader, kind)];
    const ChPicEntry *const e = &ic->entries[0];
    const uint32_t eShape = e->shapeId, eKind = e->kindEpoch & 0xffu;
    if (__builtin_expect(!((kind == CH_CELL_OBJECT) & (eShape == shape) & (eKind == CH_PIC_OWN_INLINE)), 0)) return NULL;
    return cell + sizeof(ChObjectCell) + (size_t)e->slot * 4u;
}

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
/* Copies the arguments of a call and sets the other registers of the callee to undefined. With at most
 * four arguments it always copies four values and fills four registers at a time, so it writes up to
 * eight values above `newRegs + calleeRegs`. JSVM keeps CH_REG_STACK_SLACK values free above
 * vm->regEnd for this. No code reads a register above the last frame. */
static inline __attribute__((always_inline)) void ch_tc_init_call_regs(
    uint64_t *newRegs,
    const uint64_t *argSrc,
    uint32_t copyCount,
    uint32_t calleeRegs
) {
    struct { uint64_t v[4]; } four;
    uint64_t *dstp = newRegs + copyCount;
    uint64_t *const end = newRegs + calleeRegs;
    if (__builtin_expect(copyCount <= 4u, 1)) {
        memcpy(&four, argSrc, sizeof(four));
        memcpy(newRegs, &four, sizeof(four));
    } else {
        for (uint32_t i = 0; i < copyCount; i++) {
            __asm__("" : "+r"(i));
            newRegs[i] = argSrc[i];
        }
    }
    four.v[0] = four.v[1] = four.v[2] = four.v[3] = CH_ETAG_UNDEFINED;
    do {
        memcpy(dstp, &four, sizeof(four));
        __asm__("" : "+r"(dstp));
        dstp += 4;
    } while (__builtin_expect(dstp < end, 1));
}

/* Forward declarations of canonical handlers and shared cold helpers */
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_unwind_throw(CH_TC_PARAMS);
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_stack_overflow(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_backedge_slow(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_ret_construct(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_ret_gen(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_method(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_call(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_this(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_slow(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_leaf(CH_TC_PARAMS);
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_apply_init(CH_TC_PARAMS);

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_prop_getter(CH_TC_PARAMS);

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
static CH_PRESERVE_NONE int32_t ch_tc_x_new_object_props(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_typed_only(CH_TC_PARAMS);
static CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_str_only(CH_TC_PARAMS);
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
static int ch_tc_reaction_finish(ChVmState *vm, uint32_t state, uint64_t result);
/* Returned only to chamois_drain_c_microtasks_tail (see ch_tc_reaction_finish). */
#define CH_DISPATCH_MICROTASK_REST 101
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
static CH_PRESERVE_NONE int32_t ch_tc_x_call_this_builtin(CH_TC_PARAMS);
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
            ChTryHandler h = ch_frame_try_stack(vm, fp)[--fp->tryDepth];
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
                    const uint64_t reason = vm->exception;
                    vm->exception = CH_ETAG_UNDEFINED;
                    if (vm->microtaskCurSwallow == CH_MICROTASK_CUR_REACTION && !ch_tc_reaction_finish(vm, 2u, reason)) {
                        return CH_DISPATCH_MICROTASK_REST;
                    }
                    CH_TC_TAIL(ch_tc_microtask_next);
                }
                vm->microtaskDrainCount++;
            }
            return CH_DISPATCH_THROW;
        }
        if (__builtin_expect(ch_is_object(fp->newTarget), 0)) ch_interp_gen_set_state(vm->cageBase, fp->newTarget, 3u);
        ip = fp->savedIp;
        ics = fp->savedIcs;
        fp--;
        vm->fp = fp;
        regs = fp->regs;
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
    if (__builtin_expect((fm->pad0 & CH_FUNC_FLAG_COLD) != 0, 0) && ch_cold_backedge_promotes(vm, fm, fp->fnId)) {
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
    if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_ADD, lb, rb, &out)) {
        regs[A_OF(w)] = out;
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
    if (__builtin_expect(ch_interp_prim_or_str_to_number(cage, lb, &l) && ch_interp_prim_or_str_to_number(cage, rb, &r), 1)) { \
        regs[A_OF(w)] = ch_f64_to_u64(l OPER r); \
        CH_TC_DISPATCH(); \
    } \
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) { \
        uint64_t out = CH_ETAG_UNDEFINED; \
        if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, (OP_CODE), lb, rb, &out)) { \
            regs[A_OF(w)] = out; \
            CH_TC_DISPATCH(); \
        } \
        ch_sync_before_slow(vm, fp, ip); \
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, (OP_CODE), lb, rb, &out)); \
        CH_TC_RELOAD_SLOW(); \
        regs[A_OF(w)] = out; \
        CH_TC_DISPATCH(); \
    } \
    ch_sync_before_slow(vm, fp, ip); \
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
    if (__builtin_expect(ch_interp_prim_or_str_to_number(cage, lb, &l) && ch_interp_prim_or_str_to_number(cage, rb, &r), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(fmod(l, r));
        CH_TC_DISPATCH();
    }
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_MOD, lb, rb, &out)) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_MOD, lb, rb, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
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
    if (__builtin_expect(ch_interp_prim_or_str_to_number(cage, lb, &l), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64(-l);
        CH_TC_DISPATCH();
    }
    if (__builtin_expect(ch_may_be_bigint(lb), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        if (ch_is_cell(lb) && ch_bigint_op_fast(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out)) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_NEG, lb, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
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
    if (__builtin_expect(ch_interp_prim_or_str_to_number(cage, lb, &l) && ch_interp_prim_or_str_to_number(cage, rb, &r), 1)) { \
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(SLOW_EXPR)); \
        CH_TC_DISPATCH(); \
    } \
    if (__builtin_expect(ch_may_be_bigint(lb) || ch_may_be_bigint(rb), 0)) { \
        uint64_t out = CH_ETAG_UNDEFINED; \
        if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, (OP_CODE), lb, rb, &out)) { \
            regs[A_OF(w)] = out; \
            CH_TC_DISPATCH(); \
        } \
        ch_sync_before_slow(vm, fp, ip); \
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, (OP_CODE), lb, rb, &out)); \
        CH_TC_RELOAD_SLOW(); \
        regs[A_OF(w)] = out; \
        CH_TC_DISPATCH(); \
    } \
    ch_sync_before_slow(vm, fp, ip); \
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
    if (__builtin_expect(ch_interp_prim_or_str_to_number(cage, lb, &ln), 1)) {
        regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ln)));
        CH_TC_DISPATCH();
    }
    if (ch_may_be_bigint(lb)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        if (ch_is_cell(lb) && ch_bigint_op_fast(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out)) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_BIT_NOT, lb, CH_ETAG_UNDEFINED, &out));
        CH_TC_RELOAD_SLOW();
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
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
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)], out;
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order < 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_LT, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLt(vm, lb, rb);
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
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)], out;
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order <= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_LE, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLe(vm, lb, rb);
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
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)], out = CH_ETAG_FALSE;
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order > 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_GT, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_GT, lb, rb, &out));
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
    uint64_t lb = regs[B_OF(w)], rb = regs[C_OF(w)], out = CH_ETAG_FALSE;
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
    if (ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_op_fast(vm, CH_OP_GE, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.binaryOp(vm, CH_OP_GE, lb, rb, &out));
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
    if (lb == rb || ch_tc_strings_differ(cage, lb, rb)) {
        regs[A_OF(w)] = CH_ETAG_FALSE + (uint64_t)(lb == rb);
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
    if (lb == rb || ch_tc_strings_differ(cage, lb, rb)) {
        regs[A_OF(w)] = CH_ETAG_FALSE + (uint64_t)(lb != rb);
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
    ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, vm->objectProto };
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
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_interp_new_obj_buf_first(vm, fm, BX_OF(w), &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.newObjBuf(vm, BX_OF(w), &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_obj_buf(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_obj_buf_inline(vm, fm, BX_OF(w), &out), 1)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_new_obj_buf_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_new_arr_buf_slow(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_interp_new_arr_buf_first(vm, fm, BX_OF(w), &out)) {
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.newArrBuf(vm, BX_OF(w), &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_new_arr_buf(CH_TC_PARAMS) {
    if (__builtin_expect(vm->gcStress != 0u, 0)) CH_TC_TAIL(ch_tc_new_arr_buf_slow);
    const ChLitBufTable *litTbl = fm->litBuf;
    const uint32_t tplIdx = BX_OF(w);
    if (__builtin_expect(litTbl == NULL || tplIdx >= litTbl->arrCount, 0)) CH_TC_TAIL(ch_tc_new_arr_buf_slow);
    const ChLitArrDesc desc = litTbl->arrs[tplIdx];
    const uint32_t count = desc.count;
    const uint32_t elemKind = desc.elemKind;
    const uint32_t cap = count < 4u ? 4u : count;
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
    uint32_t curPtr = vm->nurseryPtr;
    const uint8_t aFlags = vm->allocFlags;
    if (elemKind == CH_ELEM_PACKED_DOUBLE) {
        if (__builtin_expect((uint64_t)desc.entryOffset + (uint64_t)count > (uint64_t)litTbl->doubleCount, 0)) {
            CH_TC_TAIL(ch_tc_new_arr_buf_slow);
        }
        const uint32_t stSz = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)cap * 8u) + 7u) & ~7u);
        if (__builtin_expect((uint64_t)curPtr + (uint64_t)stSz + (uint64_t)arrSz > (uint64_t)vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_new_arr_buf_slow);
        }
        const uint32_t stOff = curPtr;
        const uint32_t arrOff = stOff + stSz;
        vm->nurseryPtr = arrOff + arrSz;
        ChDoubleArrayCell da = { { CH_CELL_DOUBLE_ARRAY, aFlags, 0, cap }, count, 0 };
        memcpy(cage + stOff, &da, sizeof(da));
        uint8_t *dstElems = cage + stOff + sizeof(ChDoubleArrayCell);
        const uint8_t *srcElems = (const uint8_t *)(litTbl->doubles + desc.entryOffset);
        for (uint32_t i = 0u; i < count; i++) {
            __asm__("" : "+r"(dstElems));
            uint64_t bits;
            memcpy(&bits, srcElems + (size_t)i * 8u, 8u);
            memcpy(dstElems + (size_t)i * 8u, &bits, 8u);
        }
        ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, (uint16_t)elemKind, count }, stOff, vm->arrayProto };
        memcpy(cage + arrOff, &ac, sizeof(ac));
        regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)arrOff;
        CH_TC_DISPATCH();
    }
    if (elemKind == CH_ELEM_PACKED_SV) {
        if (__builtin_expect((uint64_t)desc.entryOffset + (uint64_t)count > (uint64_t)litTbl->arrEntryCount, 0)) {
            CH_TC_TAIL(ch_tc_new_arr_buf_slow);
        }
        const uint32_t stSz = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u) + 7u) & ~7u);
        if (__builtin_expect((uint64_t)curPtr + (uint64_t)stSz + (uint64_t)arrSz > (uint64_t)vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_new_arr_buf_slow);
        }
        const uint32_t stOff = curPtr;
        const uint32_t arrOff = stOff + stSz;
        curPtr = arrOff + arrSz;
        const uint32_t *entries = litTbl->arrEntries + desc.entryOffset;
        uint8_t *dstElems = cage + stOff + sizeof(ChSmallValueArrayCell);
        if (__builtin_expect((desc.flags & CH_LIT_ARR_ALL_SMI) != 0u, 1)) {
            uint32_t i = 0u;
            const uint8_t *srcBytes = (const uint8_t *)entries;
            for (; i + 2u <= count; i += 2u) {
                __asm__("" : "+r"(dstElems));
                uint64_t pair;
                memcpy(&pair, srcBytes + (size_t)i * 4u, 8u);
                memcpy(dstElems + (size_t)i * 4u, &pair, 8u);
            }
            if (i < count) {
                uint32_t last = entries[i];
                memcpy(dstElems + (size_t)i * 4u, &last, 4u);
            }
        } else {
            const uint64_t *strPool = fm->strPool;
            for (uint32_t i = 0u; i < count; i++) {
                const uint32_t packed = entries[i];
                if (__builtin_expect((packed & 7u) == CH_LIT_SMI, 1)) {
                    memcpy(dstElems + (size_t)i * 4u, &packed, 4u);
                    continue;
                }
                uint32_t sv;
                const uint32_t kind = packed & 7u;
                if (kind == CH_LIT_STR_IDX) {
                    const uint32_t sIdx = packed >> 3;
                    if (__builtin_expect(sIdx >= fm->numStrings, 0)) CH_TC_TAIL(ch_tc_new_arr_buf_slow);
                    const uint64_t sVal = strPool[sIdx];
                    if (__builtin_expect(sVal == 0u, 0)) CH_TC_TAIL(ch_tc_new_arr_buf_slow);
                    sv = ch_as_ptr(sVal) | CH_STAG_STRING;
                } else if (kind == CH_LIT_DOUBLE) {
                    const uint32_t dIdx = packed >> 3;
                    if (__builtin_expect(dIdx >= litTbl->doubleCount, 0)) CH_TC_TAIL(ch_tc_new_arr_buf_slow);
                    const uint32_t dbSz = (uint32_t)((sizeof(ChBoxedDoubleCell) + 7u) & ~7u);
                    if (__builtin_expect((uint64_t)curPtr + (uint64_t)dbSz > (uint64_t)vm->nurseryEnd, 0)) {
                        CH_TC_TAIL(ch_tc_new_arr_buf_slow);
                    }
                    const uint32_t dbOff = curPtr;
                    curPtr += dbSz;
                    ChBoxedDoubleCell db;
                    db.header.kind = CH_CELL_BOXED_DOUBLE;
                    db.header.flags = (uint8_t)(CH_FLAG_BOXED_OWNED | aFlags);
                    db.header.aux = 0;
                    db.header.extra = 0;
                    double rawD;
                    memcpy(&rawD, &litTbl->doubles[dIdx], sizeof(double));
                    uint64_t dbits = ch_f64_to_u64(rawD);
                    memcpy(&db.value, &dbits, sizeof(dbits));
                    memcpy(cage + dbOff, &db, sizeof(db));
                    sv = dbOff | CH_STAG_BOXED_DOUBLE;
                } else if (kind == CH_LIT_FALSE) {
                    sv = CH_SV_FALSE;
                } else if (kind == CH_LIT_TRUE) {
                    sv = CH_SV_TRUE;
                } else if (kind == CH_LIT_NULL) {
                    sv = CH_SV_NULL;
                } else {
                    sv = CH_SV_UNDEFINED;
                }
                memcpy(dstElems + (size_t)i * 4u, &sv, 4u);
            }
        }
        ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, count, 0 };
        memcpy(cage + stOff, &sa, sizeof(sa));
        ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, (uint16_t)elemKind, count }, stOff, vm->arrayProto };
        memcpy(cage + arrOff, &ac, sizeof(ac));
        vm->nurseryPtr = curPtr;
        regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)arrOff;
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
                    uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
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
    int hit = (ic != NULL && ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL)
        ? ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId) : 0;
    if (__builtin_expect(hit == 1, 1)) {
        const uint32_t prevOp = OP_OF(ip[-2]);
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
            (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
             prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
             prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
             prevOp == CH_XOP_GET_PROP_NULLISH_JMP)) {
            const uint32_t epoch = vm->picEpoch;
            int hasProtoOrOverflow = 0;
            for (int ei = 0; ei < 4; ei++) {
                const uint32_t kei = ic->entries[ei].kindEpoch;
                const uint32_t ki = kei & 0xffu;
                if (ki == CH_PIC_EMPTY) break;
                if ((kei >> 8) == epoch &&
                    (ki == CH_PIC_PROTO_INLINE || ki == CH_PIC_PROTO_DEEP_INLINE ||
                     ki == CH_PIC_PROTO_OVERFLOW || ki == CH_PIC_PROTO_METHOD ||
                     ki == CH_PIC_PROTO_ABSENT || ki == CH_PIC_OWN_OVERFLOW)) {
                    hasProtoOrOverflow = 1;
                    break;
                }
            }
            if (hasProtoOrOverflow) {
                ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_PROTO);
            }
        }
        regs[A_OF(w)] = out;
        CH_TC_DISPATCH();
    }
    if (hit == 3) {
        const uint32_t prevOp = OP_OF(ip[-2]);
        if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
            prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
            prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
            prevOp == CH_XOP_GET_PROP_NULLISH_JMP) {
            ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_PROTO);
        }
        if (ch_interp_eval_getter(vm, out, obj, &out)) {
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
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
        CH_TC_HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
    } else if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        if (!ch_interp_coll_size(vm, accFnId, obj, &out)) {
            CH_TC_HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, NULL, 0, &out));
        }
    } else {
        if (ic != NULL && ch_interp_get_prim_method(vm, cage, vm->picEpoch, obj, ic, &out)) {
            const uint32_t prevOp = OP_OF(ip[-2]);
            if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
                prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
                prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
                prevOp == CH_XOP_GET_PROP_NULLISH_JMP) {
                ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_PRIM);
            }
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        int wasFull = (ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
                       (ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                       (ic->entries[3].kindEpoch >> 8) == vm->picEpoch);
        if (!wasFull && ic != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
            ic->entries[0].shapeId == 0u && ch_is_object(obj)) {
            const uint32_t _off = ch_as_ptr(obj);
            if (_off != 0u && cage[_off] == CH_CELL_OBJECT) {
                uint32_t _sh = 0u;
                memcpy(&_sh, cage + _off + offsetof(ChCellHeader, extra), 4);
                if (CH_SHAPE_IS_DICT(_sh)) wasFull = 1;
            }
        }
        const int mhit = ch_mega_get_fast(vm, cage, obj, globalAtom, &out, ic);
        if (mhit == 1) {
            if (wasFull && ch_is_object(obj) && globalAtom != 0u) {
                if (ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                    ic->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                    ic->entries[0].slot = globalAtom;
                    ic->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                }
                const uint32_t prevOp = OP_OF(ip[-2]);
                if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
                    prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
                    prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
                    prevOp == CH_XOP_GET_PROP_PROTO ||
                    prevOp == CH_XOP_GET_PROP_NULLISH_JMP) {
                    ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_MEGA);
                }
            }
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        if (mhit == 3) {
            if (ch_interp_eval_getter(vm, out, obj, &out)) {
                regs[A_OF(w)] = out;
                CH_TC_DISPATCH();
            }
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
            CH_TC_HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
            CH_TC_RELOAD_SLOW();
            regs[A_OF(w)] = out;
            CH_TC_DISPATCH();
        }
        if (ch_interp_absent_cache_hit(vm, cage, obj, globalAtom)) {
            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
            CH_TC_DISPATCH();
        }
        {
            int found = ch_plain_get_prop_cached(vm, cage, obj, globalAtom, ic, ic != NULL, &out);
            if (found == 0) {
                found = ch_get_prop_uncached(vm, cage, obj, globalAtom, ic != NULL, &out);
            }
            if (found == 1) {
                if (wasFull && ch_is_object(obj) && globalAtom != 0u) {
                    if (ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                        ic->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                        ic->entries[0].slot = globalAtom;
                        ic->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                    }
                    const uint32_t prevOp = OP_OF(ip[-2]);
                    if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
                        prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
                        prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
                        prevOp == CH_XOP_GET_PROP_PROTO ||
                        prevOp == CH_XOP_GET_PROP_NULLISH_JMP) {
                        ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_MEGA);
                    }
                }
                regs[A_OF(w)] = out;
                CH_TC_DISPATCH();
            }
            if (found == 3) {
                if (ch_interp_eval_getter(vm, out, obj, &out)) {
                    regs[A_OF(w)] = out;
                    CH_TC_DISPATCH();
                }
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
                CH_TC_HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
                CH_TC_RELOAD_SLOW();
                regs[A_OF(w)] = out;
                CH_TC_DISPATCH();
            }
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
                if (prevOp == CH_OP_GET_PROP || prevOp == CH_XOP_GET_PROP2 ||
                    prevOp == CH_XOP_GET_PROP2_ADD || prevOp == CH_XOP_GET_PROP2_SUB ||
                    prevOp == CH_XOP_GET_PROP2_MUL || prevOp == CH_XOP_GET_PROP_MUL ||
                    prevOp == CH_XOP_GET_PROP_PROTO ||
                    prevOp == CH_XOP_GET_PROP_NULLISH_JMP) {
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

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_proto_general(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_interp_get_prop_proto_fast(vm, cage, vm->picEpoch, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_get_prop_getter);
    }
    CH_TC_TAIL(ch_tc_get_prop_slow);
}

/* A read of a prototype method, an own property, or a property that no prototype has, with the first
 * entry of the cache. ch_tc_x_get_prop_proto_general does all other cases. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_proto(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
    CH_TC_OBJECT_OFF(off, regs[B_OF(w)], CH_TC_TAIL(ch_tc_get_prop_slow))
    const uint8_t *const cell = cage + off;
    uint32_t shape;
    memcpy(&shape, cell + offsetof(ChCellHeader, extra), 4);
    const ChPicEntry *const e = &ics[ip[0] >> 16].entries[0];
    const uint32_t cellKind = cell[offsetof(ChCellHeader, kind)], ke = e->kindEpoch;
    if (__builtin_expect(!((cellKind == CH_CELL_OBJECT) & (e->shapeId == shape)), 0)) CH_TC_TAIL(ch_tc_x_get_prop_proto_general);
    if ((ke & 0xffu) == CH_PIC_OWN_INLINE) {
        uint32_t sv;
        memcpy(&sv, cell + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
        CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
    }
    if ((ke & 0xffu) == CH_PIC_OWN_OVERFLOW) {
        uint32_t over, sv;
        memcpy(&over, cell + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(over == 0u, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
        memcpy(&sv, cage + over + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
        CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
    }
    uint32_t proto;
    memcpy(&proto, cell + offsetof(ChObjectCell, proto), 4);
    if (__builtin_expect((e->aux != proto) | ((ke >> 8) != vm->picEpoch), 0)) CH_TC_TAIL(ch_tc_x_get_prop_proto_general);
    if (__builtin_expect((ke & 0xffu) == CH_PIC_PROTO_METHOD, 1)) {
        regs[A_OF(w)] = CH_PTAG_CLOSURE | (uint64_t)e->slot;
        ip++;
        CH_TC_DISPATCH_OWN();
    }
    if ((ke & 0xffu) == CH_PIC_PROTO_ABSENT && proto != 0u) {
        ChCellHeader ph;
        memcpy(&ph, cage + proto, sizeof(ph));
        if (__builtin_expect(ph.kind == CH_CELL_OBJECT && ph.extra == e->slot, 1)) {
            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
            ip++;
            CH_TC_DISPATCH_OWN();
        }
    }
    if ((ke & 0xffu) == CH_PIC_PROTO_SLOT_ACCESSOR) CH_TC_TAIL(ch_tc_get_prop_getter);
    CH_TC_TAIL(ch_tc_x_get_prop_proto_general);
}

/* GET_PROP when the first entry of the cache does not have the shape of the object. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_prop_poly(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_prop_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_prop(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        const uint8_t *const slot = ch_tc_own_slot(cage, regs[B_OF(w)], &ics[ip[0] >> 16]);
        if (__builtin_expect(slot != NULL, 1)) {
            uint32_t sv;
            memcpy(&sv, slot, 4);
            CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
        }
        CH_TC_TAIL(ch_tc_get_prop_poly);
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
                    uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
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
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        if (ch_mega_set_fast(vm, obj, globalAtom, val, C_OF(w) != 0, ic) ||
            ch_plain_set_prop_cached(vm, obj, globalAtom, val, C_OF(w) != 0, ic, ic != NULL)) {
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

/* GET_ELEM, also as the first part of a fused form for arrays. */
static inline int ch_is_plain_get_elem(uint32_t op) {
    return op == CH_OP_GET_ELEM || op == CH_XOP_GET_ELEM_ADD || op == CH_XOP_GET_ELEM_KI_AND;
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_elem_slow(CH_TC_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    uint64_t hitVal;
    if (__builtin_expect(ch_get_elem_fast(vm, cage, obj, key, &hitVal), 1)) {
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && ch_is_string(key) && ch_is_object(obj) &&
            ch_is_plain_get_elem(OP_OF(ip[-1]))) {
            const uint32_t _off = ch_as_ptr(obj);
            if (_off != 0u && cage[_off] == CH_CELL_OBJECT) {
                ch_interp_quicken(fm, ip - 1, CH_XOP_GET_ELEM_BYVAL);
            }
        } else if ((ch_is_number(key) && OP_OF(ip[-1]) == CH_XOP_GET_ELEM_BYVAL) || OP_OF(ip[-1]) == CH_XOP_GET_ELEM_SYMBOL) {
            ch_interp_quicken(fm, ip - 1, CH_OP_GET_ELEM);
        }
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    if (ch_interp_args_read(vm, obj, 0, key, &hitVal) || ch_ascii_string_index(vm, obj, key, &hitVal) ||
        ch_string_char_at_c(vm, obj, key, 1, &hitVal)) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    if (ch_number_key_absent(vm, cage, obj, key)) {
        regs[A_OF(w)] = CH_ETAG_UNDEFINED;
        CH_TC_DISPATCH();
    }
    const int hit = ch_get_elem_by_atom(vm, cage, obj, key, (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u, &hitVal);
    if (hit == CH_ELEM_CACHED && (ch_is_string(key) || ch_is_cell(key)) && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 &&
        ch_is_plain_get_elem(OP_OF(ip[-1]))) {
        ch_interp_quicken(fm, ip - 1, ch_is_string(key) ? CH_XOP_GET_ELEM_BYVAL : CH_XOP_GET_ELEM_SYMBOL);
    }
    if (hit == 1 || hit == CH_ELEM_CACHED) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    if (hit == 3) {
        if (ch_interp_eval_getter(vm, hitVal, obj, &hitVal)) {
            regs[A_OF(w)] = hitVal;
            CH_TC_DISPATCH();
        }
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
        obj = regs[B_OF(w)];
        key = regs[C_OF(w)];
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.getElem(vm, obj, key, &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

/* The array index of the number key `KEY`. Runs `ELSE` for all other keys, and for -0 where the
 * processor has an instruction for the conversion. No comparison with the bounds is needed: the
 * comparison with the length rejects a negative index. */
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
#define CH_TC_ELEM_INDEX(IDX, KEY, ELSE) \
    uint32_t IDX; \
    { \
        uint32_t _exact; \
        const double _kd = ch_u64_to_f64(KEY); /* a value that is not a number is a NaN */ \
        __asm__("fjcvtzs %w0, %d2" : "=r"(IDX), "=@cceq"(_exact) : "w"(_kd)); \
        if (__builtin_expect(!_exact, 0)) { ELSE; } \
    }
#else
#define CH_TC_ELEM_INDEX(IDX, KEY, ELSE) \
    uint32_t IDX; \
    { \
        const uint64_t _k = (KEY); \
        if (__builtin_expect(!ch_is_number(_k) || !ch_interp_array_index(ch_u64_to_f64(_k), &IDX), 0)) { ELSE; } \
    }
#endif

/* GET_ELEM of a value that is not an array: typed arrays and strings get their own instruction. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_elem_other(CH_TC_PARAMS) {
    const uint64_t obj = regs[B_OF(w)];
    uint32_t op = 0u;
    if (ch_is_string(obj)) {
        op = CH_XOP_GET_ELEM_STR;
    } else if (ch_is_object(obj) && ch_as_ptr(obj) != 0u && cage[ch_as_ptr(obj)] == CH_CELL_TYPED_ARRAY) {
        op = CH_XOP_GET_ELEM_TYPED;
    }
    if (op != 0u && ch_is_number(regs[C_OF(w)])) {
        if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && OP_OF(ip[-1]) == CH_OP_GET_ELEM) ch_interp_quicken(fm, ip - 1, op);
        if (op == CH_XOP_GET_ELEM_STR) CH_TC_TAIL(ch_tc_x_get_elem_str_only);
        CH_TC_TAIL(ch_tc_x_get_elem_typed_only);
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

/* The element of a typed array. `MISS` runs for all other receivers, `ELSE` for an index or a buffer
 * that needs the general path.
 * @ref LLP 0003#element-instructions-by-receiver -- a wrong guess of the kind only costs time */
#define CH_TC_GET_ELEM_TYPED_BODY(MISS, ELSE) do { \
    CH_TC_OBJECT_OFF(_off, regs[B_OF(w)], MISS) \
    ChTypedArrayCell _ta; \
    memcpy(&_ta, cage + _off, sizeof(_ta)); \
    if (__builtin_expect(_ta.header.kind != CH_CELL_TYPED_ARRAY, 0)) { MISS; } \
    CH_TC_ELEM_INDEX(_idx, regs[C_OF(w)], ELSE) \
    if (__builtin_expect((_idx >= _ta.header.extra) | (_ta.buffer == 0u), 0)) { ELSE; } \
    ChArrayBufferCell _ab; \
    memcpy(&_ab, cage + _ta.buffer, sizeof(_ab)); \
    if (__builtin_expect((_ab.header.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u, 0)) { ELSE; } \
    if (__builtin_expect(_ab.data == NULL, 0)) { ELSE; } \
    const uint8_t *const _base = (const uint8_t *)_ab.data + _ta.byteOffset; \
    double _d; \
    switch (_ta.header.aux) { \
        case CH_TA_UINT8: case CH_TA_UINT8_CLAMPED: _d = (double)_base[_idx]; break; \
        case CH_TA_INT8: _d = (double)(int8_t)_base[_idx]; break; \
        case CH_TA_INT16: { int16_t _v; memcpy(&_v, _base + (size_t)_idx * 2u, 2); _d = (double)_v; break; } \
        case CH_TA_UINT16: { uint16_t _v; memcpy(&_v, _base + (size_t)_idx * 2u, 2); _d = (double)_v; break; } \
        case CH_TA_INT32: { int32_t _v; memcpy(&_v, _base + (size_t)_idx * 4u, 4); _d = (double)_v; break; } \
        case CH_TA_UINT32: { uint32_t _v; memcpy(&_v, _base + (size_t)_idx * 4u, 4); _d = (double)_v; break; } \
        case CH_TA_FLOAT32: { float _v; memcpy(&_v, _base + (size_t)_idx * 4u, 4); regs[A_OF(w)] = ch_f64_to_u64((double)_v); CH_TC_DISPATCH_OWN(); } \
        case CH_TA_FLOAT64: memcpy(&_d, _base + (size_t)_idx * 8u, 8); regs[A_OF(w)] = ch_f64_to_u64(_d); CH_TC_DISPATCH_OWN(); \
        default: ELSE; \
    } \
    memcpy(&regs[A_OF(w)], &_d, 8); \
    CH_TC_DISPATCH_OWN(); \
} while (0)

/* Spill-free inline UTF-16 code unit -> 1-char string helper for tail-call handlers. */
static inline __attribute__((always_inline)) uint64_t ch_tc_utf16_unit_to_str(ChVmState *vm, uint8_t *cage, uint32_t u) {
    if (u < 128u) {
        return vm->asciiCharStrings != NULL ? vm->asciiCharStrings[u] : 0u;
    }
    const uint32_t off = vm->nurseryPtr;
    if (__builtin_expect(vm->gcStress != 0u || (size_t)(vm->nurseryEnd - off) < 24u, 0)) return 0u;
    vm->nurseryPtr = off + 24u;
    uint8_t tmp[8] = { 0 };
    uint32_t bLen;
    if (u < 0x800u) {
        tmp[0] = (uint8_t)(0xC0u | (u >> 6));
        tmp[1] = (uint8_t)(0x80u | (u & 0x3Fu));
        bLen = 2u;
    } else {
        tmp[0] = (uint8_t)(0xE0u | (u >> 12));
        tmp[1] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
        tmp[2] = (uint8_t)(0x80u | (u & 0x3Fu));
        bLen = 3u;
    }
    const ChStringInlineCell cell = { { CH_CELL_STRING_INLINE, vm->allocFlags, 0u, bLen }, 0u, 1u };
    uint8_t *const dst = cage + off;
    memcpy(dst, &cell, sizeof(cell));
    memcpy(dst + sizeof(cell), tmp, 8u);
    return CH_PTAG_STRING | (uint64_t)off;
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_str_utf16(CH_TC_PARAMS) {
    const uint64_t s = regs[B_OF(w)];
    CH_TC_ELEM_INDEX(idx, regs[C_OF(w)], CH_TC_TAIL(ch_tc_get_elem_slow))
    const uint16_t *units = NULL;
    uint32_t uLen = 0u;
    if (__builtin_expect(vm->utf16CacheKey[0] == s && vm->utf16CacheBuf[0] != NULL, 1)) {
        units = vm->utf16CacheBuf[0];
        uLen = vm->utf16CacheLen[0];
    } else if (vm->utf16CacheKey[1] == s && vm->utf16CacheBuf[1] != NULL) {
        units = vm->utf16CacheBuf[1];
        uLen = vm->utf16CacheLen[1];
    }
    if (__builtin_expect(units != NULL && idx < uLen, 1)) {
        const uint64_t v = ch_tc_utf16_unit_to_str(vm, cage, units[idx]);
        if (__builtin_expect(v != 0u, 1)) {
            regs[A_OF(w)] = v;
            CH_TC_DISPATCH_OWN();
        }
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

/* The one-character string at a number index of a string. */
#define CH_TC_GET_ELEM_STR_BODY(MISS, ELSE) do { \
    const uint64_t _s = regs[B_OF(w)]; \
    if (__builtin_expect(!ch_is_string(_s) || ch_as_ptr(_s) == 0u, 0)) { MISS; } \
    ChCellHeader _h; \
    memcpy(&_h, cage + ch_as_ptr(_s), sizeof(_h)); \
    if (__builtin_expect((_h.flags & CH_FLAG_ASCII) == 0u, 0)) { CH_TC_TAIL(ch_tc_x_get_elem_str_utf16); } \
    CH_TC_ELEM_INDEX(_idx, regs[C_OF(w)], ELSE) \
    if (__builtin_expect((_idx >= _h.extra) | (vm->asciiCharStrings == NULL), 0)) { ELSE; } \
    const uint8_t *_bytes = cage + ch_as_ptr(_s) + sizeof(ChStringInlineCell); \
    if (_h.kind != CH_CELL_STRING_INLINE) { \
        if (__builtin_expect(_h.kind != CH_CELL_STRING_EXT, 0)) { ELSE; } \
        memcpy(&_bytes, cage + ch_as_ptr(_s) + offsetof(ChStringExternalCell, ptr), sizeof(_bytes)); \
        if (__builtin_expect(_bytes == NULL, 0)) { ELSE; } \
    } \
    const uint8_t _c = _bytes[_idx]; \
    if (__builtin_expect(_c >= 128u, 0)) { ELSE; } \
    const uint64_t _v = vm->asciiCharStrings[_c]; \
    if (__builtin_expect(_v == 0u, 0)) { ELSE; } \
    regs[A_OF(w)] = _v; \
    CH_TC_DISPATCH_OWN(); \
} while (0)

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_typed(CH_TC_PARAMS) {
    CH_TC_GET_ELEM_TYPED_BODY(CH_TC_TAIL(ch_tc_get_elem), CH_TC_TAIL(ch_tc_get_elem_slow));
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_typed_only(CH_TC_PARAMS) {
    CH_TC_GET_ELEM_TYPED_BODY(CH_TC_TAIL(ch_tc_get_elem_slow), CH_TC_TAIL(ch_tc_get_elem_slow));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_str(CH_TC_PARAMS) {
    CH_TC_GET_ELEM_STR_BODY(CH_TC_TAIL(ch_tc_get_elem), CH_TC_TAIL(ch_tc_get_elem_slow));
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_str_only(CH_TC_PARAMS) {
    CH_TC_GET_ELEM_STR_BODY(CH_TC_TAIL(ch_tc_get_elem_slow), CH_TC_TAIL(ch_tc_get_elem_slow));
}
#undef CH_TC_GET_ELEM_TYPED_BODY
#undef CH_TC_GET_ELEM_STR_BODY

/* Reads the element `KEY` of the array `OBJ` into `DST` and runs the instruction `ADV` words after `ip`. */
#define CH_TC_GET_ELEM_DISPATCH(OBJ, KEY, DST, ADV, ELSE) do { \
    CH_TC_ELEM_INDEX(_idx, KEY, ELSE) \
    CH_TC_OBJECT_OFF(_off, OBJ, ELSE) \
    ChArrayCell _ac; \
    memcpy(&_ac, cage + _off, sizeof(_ac)); \
    if (__builtin_expect(!((_ac.header.kind == CH_CELL_ARRAY) & (_idx < _ac.header.extra) & (_ac.storage != 0u)), 0)) { ELSE; } \
    const uint8_t *const _st = cage + _ac.storage; \
    uint32_t _len; \
    _Static_assert(offsetof(ChDoubleArrayCell, len) == offsetof(ChSmallValueArrayCell, len), "both kinds of storage have the length at one place"); \
    memcpy(&_len, _st + offsetof(ChSmallValueArrayCell, len), 4); \
    if (__builtin_expect(_idx >= _len, 0)) { ELSE; } \
    if (__builtin_expect(_ac.header.aux == CH_ELEM_PACKED_DOUBLE, 0)) { \
        double _d; \
        memcpy(&_d, _st + sizeof(ChDoubleArrayCell) + (size_t)_idx * 8u, 8); \
        regs[(DST)] = ch_f64_to_u64(_d); \
        ip += (ADV); \
        CH_TC_DISPATCH_OWN(); \
    } \
    uint32_t _esv; \
    memcpy(&_esv, _st + sizeof(ChSmallValueArrayCell) + (size_t)_idx * 4u, 4); \
    if (__builtin_expect(_esv == CH_SV_EMPTY, 0)) { ELSE; } \
    CH_TC_SET_SV_DISPATCH(DST, _esv, ADV); \
} while (0)

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_elem(CH_TC_PARAMS) {
    CH_TC_GET_ELEM_DISPATCH(regs[B_OF(w)], regs[C_OF(w)], A_OF(w), 0, CH_TC_TAIL(ch_tc_get_elem_other));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_byval(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_byval_get_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)], 0, &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_symbol(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_byval_get_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)], 1, &hitVal), 1)) {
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
        } else if ((ch_is_number(key) && OP_OF(ip[-1]) == CH_XOP_SET_ELEM_BYVAL) || OP_OF(ip[-1]) == CH_XOP_SET_ELEM_SYMBOL) {
            ch_interp_quicken(fm, ip - 1, CH_OP_SET_ELEM);
        }
        CH_TC_DISPATCH();
    }
    if (ch_interp_set_elem_append(vm, obj, key, val)) {
        CH_TC_DISPATCH();
    }
    const uint32_t atom = ch_elem_key_atom(vm, cage, obj, key);
    if (atom != 0u && ch_interp_set_elem_atom(vm, obj, key, atom, val, (fm->pad0 & CH_FUNC_FLAG_COLD) != 0u)) {
        if ((ch_is_string(key) || ch_is_cell(key)) && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0 && OP_OF(ip[-1]) == CH_OP_SET_ELEM) {
            ch_interp_quicken(fm, ip - 1, ch_is_string(key) ? CH_XOP_SET_ELEM_BYVAL : CH_XOP_SET_ELEM_SYMBOL);
        }
        CH_TC_DISPATCH();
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
    if (__builtin_expect(ch_interp_byval_set_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], 0, regs[C_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_set_elem_symbol(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_byval_set_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], 1, regs[C_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_elem_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_length_slow(CH_TC_PARAMS) {
    uint64_t obj = regs[B_OF(w)];
    if (ch_is_object(obj)) {
        uint64_t hitVal;
        if (ch_interp_args_read(vm, obj, 1, 0, &hitVal)) {
            regs[A_OF(w)] = hitVal;
            CH_TC_DISPATCH();
        }
        const int hit = chamois_cached_length(vm, obj, &hitVal);
        if (hit == 1) {
            regs[A_OF(w)] = hitVal;
            CH_TC_DISPATCH();
        }
        if (hit == 3) {
            if (ch_interp_eval_getter(vm, hitVal, obj, &hitVal)) {
                regs[A_OF(w)] = hitVal;
                CH_TC_DISPATCH();
            }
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
            obj = regs[B_OF(w)];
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
    if (__builtin_expect(ch_interp_array_push_slow(vm, regs[A_OF(w)], regs[B_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.arrayPush(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_array_push(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_array_push_one(cage, vm->barrierLimit, regs[A_OF(w)], regs[B_OF(w)]), 1)) {
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_array_push_slow);
}

/* CH_XOP_*_ARRAY_PUSH: a run of array items. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_array_push_run(CH_TC_PARAMS) {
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

/* CH_XOP_MV_ARRAY_PUSH: one variable, as in [...list, item], or the first item of a run. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_mv_array_push(CH_TC_PARAMS) {
    const uint64_t v = regs[B_OF(w)];
    if (__builtin_expect(OP_OF(ip[1]) - CH_XOP_KI_ARRAY_PUSH < 5u ||
                         !ch_interp_array_push_one(cage, vm->barrierLimit, regs[A_OF(ip[0])], v), 0)) {
        CH_TC_TAIL(ch_tc_x_array_push_run);
    }
    regs[A_OF(w)] = v;
    ip++;
    CH_TC_DISPATCH();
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
    ChClosureCell cl = { { CH_CELL_CLOSURE, (uint8_t)(cfm->closureFlags | vm->allocFlags), nuv, fnId }, 0, 0 };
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
    CH_TC_SET_UPVAL_SV_DISPATCH(A_OF(w), sv, 0);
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
    if (__builtin_expect(vm->gcStress != 0u, 0)) CH_TC_TAIL(ch_tc_new_cell_slow);
    const uint32_t savedNursery = vm->nurseryPtr;
    const uint32_t off = savedNursery;
    const uint32_t next = off + (uint32_t)sizeof(ChUpvalCell);
    if (__builtin_expect(next > vm->nurseryEnd, 0)) CH_TC_TAIL(ch_tc_new_cell_slow);
    vm->nurseryPtr = next;
    uint32_t sv;
    if (__builtin_expect(!ch_tc_pack_sv_owned_inline(vm, cage, regs[B_OF(w)], &sv), 0)) {
        vm->nurseryPtr = savedNursery;
        CH_TC_TAIL(ch_tc_new_cell_slow);
    }
    ChUpvalCell cell = { { CH_CELL_UPVAL_CELL, vm->allocFlags, 0, 0 }, sv, 0 };
    memcpy(cage + off, &cell, sizeof(cell));
    regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)off;
    CH_TC_DISPATCH();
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
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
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

/* GET_GLOBAL for the kinds of variables that are not in ch_tc_get_global. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_global_general(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[ip[0] >> 16], &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_global_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_get_global(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_get_global_slow);
    const ChPicEntry *const e = &ics[ip[0] >> 16].entries[0];
    const uint32_t ke = e->kindEpoch, fromEpoch = ke ^ (vm->picEpoch << 8);
    if (__builtin_expect(fromEpoch == CH_PIC_OWN_OVERFLOW, 1)) {
        /* A property of the global object: a builtin, a function, or a `var`. */
        ChObjectCell obj;
        memcpy(&obj, cage + vm->globalObj, sizeof(obj));
        if (__builtin_expect((e->shapeId == obj.header.extra) & (obj.overflow != 0u), 1)) {
            uint32_t sv;
            memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
            CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
        }
    } else if (fromEpoch == CH_PIC_OWN_INLINE) {
        uint32_t shapeId, sv;
        memcpy(&shapeId, cage + vm->globalObj + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e->shapeId == shapeId, 1)) {
            memcpy(&sv, cage + vm->globalObj + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
            CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
        }
    } else if (__builtin_expect(fromEpoch == CH_PIC_GLOBAL_LEX_INLINE, 1)) {
        /* A `let`, `const`, or class at the top level of a script. */
        const uint32_t holder = vm->globalLexEnv;
        uint32_t shapeId, sv;
        if (__builtin_expect(holder == 0u, 0)) CH_TC_TAIL(ch_tc_get_global_slow);
        memcpy(&shapeId, cage + holder + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e->shapeId != shapeId, 0)) CH_TC_TAIL(ch_tc_get_global_slow);
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_get_global_slow);
        CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
    }
    CH_TC_TAIL(ch_tc_get_global_general);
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
                    if (__builtin_expect(e0->shapeId == hdr.extra && !(hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)), 1)) {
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
                const uint32_t mat = ch_interp_materialize_cold_mapped(vm, mappedIdx);
                if (mat != UINT32_MAX) {
                    slot = mat + 1u;
                    justPrepared = 1;
                } else {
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
        nxt->savedIcs = ics;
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
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_MAP_SET ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_WEAKMAP_GET ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_WEAKMAP_HAS ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_WEAKMAP_SET ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_STATIC ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_LEAF || OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_LEAF_PROP ||
                    OP_OF(ip[-2]) == CH_XOP_CALL_METHOD_POLY) {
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
                    if ((_bhdr.aux == CH_NATIVE_FAST_MAP_GET || _bhdr.aux == CH_NATIVE_FAST_MAP_SET ||
                         _bhdr.aux == CH_NATIVE_FAST_WEAKMAP_GET || _bhdr.aux == CH_NATIVE_FAST_WEAKMAP_HAS ||
                         _bhdr.aux == CH_NATIVE_FAST_WEAKMAP_SET) &&
                        vm->collShape != 0u &&
                        ic->entries[0].shapeId == vm->collShape &&
                        ic->entries[0].aux != 0u &&
                        ic->entries[0].kindEpoch == ((vm->picEpoch << 8) | CH_PIC_PROTO_INLINE)) {
                        uint32_t mop;
                        if (_bhdr.aux == CH_NATIVE_FAST_MAP_GET) mop = CH_XOP_CALL_METHOD_MAP_GET;
                        else if (_bhdr.aux == CH_NATIVE_FAST_MAP_SET) mop = CH_XOP_CALL_METHOD_MAP_SET;
                        else if (_bhdr.aux == CH_NATIVE_FAST_WEAKMAP_GET) mop = CH_XOP_CALL_METHOD_WEAKMAP_GET;
                        else if (_bhdr.aux == CH_NATIVE_FAST_WEAKMAP_HAS) mop = CH_XOP_CALL_METHOD_WEAKMAP_HAS;
                        else mop = CH_XOP_CALL_METHOD_WEAKMAP_SET;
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

/* Pure-inline zero-frame evaluator for ChFuncMeta.leafKind (1..31).
 * Shares single ch_pic_get_prop_own4 and ch_interp_set_prop_fast sites so ch_tc_call_leaf_*
 * stay compact (~3 KB) with 0-byte frames and zero non-tail C calls.
 * Returns 1 = evaluated (*outRet set), 0 = miss (caller falls back to normal frame push). */
static inline __attribute__((always_inline)) int ch_interp_eval_leaf(
    ChVmState *vm,
    uint8_t *cage,
    const ChFuncMeta *cfm,
    uint64_t thisVal,
    const uint64_t *argSrc,
    uint32_t argc,
    uint64_t *outRet,
    int mode /* 0 = call (this is undef), 1 = method, 2 = call_this */
) {
    const uint8_t kind = cfm->leafKind;
    const uint8_t aux = cfm->leafAux;
    const uint32_t *code = cfm->code;
    const ChPic4 *cics = cfm->ics;
    uint64_t setObj = thisVal;
    uint64_t setVal = CH_ETAG_UNDEFINED;
    uint32_t setIc = 0u;
    uint64_t setRet = CH_ETAG_UNDEFINED;
    uint64_t pVal = CH_ETAG_UNDEFINED;
    uint64_t getObj = thisVal;
    uint32_t getIc = 0u;

    /* Common `this.<prop>` initial read shared across all this-prop read/update leaves.
     * Dead-stripped in mode == 0 (CH_OP_CALL always passes thisVal == undefined). */
    if (mode != 0 && (kind == CH_LEAF_THIS_GET_PROP ||
        (kind >= CH_LEAF_THIS_GET_PROP_LEN && kind <= CH_LEAF_THIS_TERNARY_PROP &&
         kind != CH_LEAF_THIS_SET_PROP_IMM && kind != CH_LEAF_THIS_SET_PROP_ARG0 &&
         kind != CH_LEAF_THIS_SET_PROP_GLOBAL) ||
        kind == CH_LEAF_THIS_MASK_OR_EQ)) {
        if (__builtin_expect(!ch_is_object(thisVal), 0)) return 0;
        const uint32_t thisOff = ch_as_ptr(thisVal);
        if (__builtin_expect(thisOff == 0u, 0)) return 0;
        ChCellHeader thisHdr;
        memcpy(&thisHdr, cage + thisOff, sizeof(thisHdr));
        if (__builtin_expect(thisHdr.kind != CH_CELL_OBJECT, 0)) return 0;
        const uint32_t thisShape = thisHdr.extra;
        {
            const ChPic4 *ic0 = &cics[code[2] >> 16];
            const ChPicEntry *e0 = &ic0->entries[0];
            if (__builtin_expect(e0->shapeId != thisShape || (e0->kindEpoch & 0xffu) != CH_PIC_OWN_INLINE, 0)) {
                if (!ch_pic_get_prop_own4(cage, thisVal, ic0, &pVal)) return 0;
            } else {
                uint32_t sv0;
                memcpy(&sv0, cage + thisOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
                pVal = ch_unpack_sv_hot(cage, sv0);
            }
        }
        switch (kind) {
            case CH_LEAF_THIS_GET_PROP:
                *outRet = pVal;
                return 1;
            case CH_LEAF_THIS_GET_PROP_LEN: {
                if (__builtin_expect(!ch_is_object(pVal), 0)) return 0;
                const uint32_t aOff = ch_as_ptr(pVal);
                if (__builtin_expect(aOff == 0u, 0)) return 0;
                ChCellHeader ah;
                memcpy(&ah, cage + aOff, sizeof(ah));
                if (__builtin_expect(ah.kind != CH_CELL_ARRAY, 0)) return 0;
                *outRet = ch_f64_to_u64_nonan((double)ah.extra);
                return 1;
            }
            case CH_LEAF_THIS_GET_PROP_ELEM: {
                const uint64_t idxVal = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
                return ch_get_elem_sv_array_fast(cage, pVal, idxVal, outRet);
            }
            case CH_LEAF_THIS_INC_PROP: {
                if (__builtin_expect(!ch_is_number(pVal), 0)) return 0;
                setVal = ch_f64_to_u64_nonan(ch_u64_to_f64(pVal) + 1.0);
                setIc = code[5] >> 16;
                setRet = setVal;
                goto do_set_prop;
            }
            case CH_LEAF_THIS_BITOP_GLOBAL_SET: {
                uint64_t gVal;
                if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[4] >> 16], &gVal), 0)) return 0;
                if (__builtin_expect(!ch_is_number(pVal) || !ch_is_number(gVal), 0)) return 0;
                const int32_t li = ch_interp_to_i32(ch_u64_to_f64(pVal));
                const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(gVal));
                setVal = ch_f64_to_u64_nonan((double)((aux != 0u) ? (li & ri) : (li | ri)));
                setIc = code[7] >> 16;
                goto do_set_prop;
            }
            case CH_LEAF_THIS_MASK_OR_EQ: {
                uint64_t g1Val;
                if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[4] >> 16], &g1Val), 0)) return 0;
                if (__builtin_expect(!ch_is_number(pVal) || !ch_is_number(g1Val), 0)) return 0;
                if ((ch_interp_to_i32(ch_u64_to_f64(pVal)) & ch_interp_to_i32(ch_u64_to_f64(g1Val))) != 0) {
                    *outRet = CH_ETAG_TRUE;
                    return 1;
                }
                uint64_t p2Val, g2Val;
                if (aux != 0u) {
                    p2Val = pVal;
                } else {
                    if (__builtin_expect(!ch_pic_get_prop_own4(cage, thisVal, &cics[code[10] >> 16], &p2Val), 0)) return 0;
                }
                if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[12] >> 16], &g2Val), 0)) return 0;
                if (__builtin_expect(!ch_is_number(p2Val) || !ch_is_number(g2Val), 0)) return 0;
                *outRet = (ch_u64_to_f64(p2Val) == ch_u64_to_f64(g2Val)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
                return 1;
            }
            default: { /* CH_LEAF_THIS_PROP_CMP_GLOB_PROP & CH_LEAF_THIS_TERNARY_PROP */
                uint64_t gVal, gpVal;
                if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[4] >> 16], &gVal), 0)) return 0;
                if (__builtin_expect(!ch_pic_get_prop_own4(cage, gVal, &cics[code[6] >> 16], &gpVal), 0)) return 0;
                if (__builtin_expect(!ch_is_number(pVal) || !ch_is_number(gpVal), 0)) return 0;
                const int eq = (ch_u64_to_f64(pVal) == ch_u64_to_f64(gpVal));
                if (kind == CH_LEAF_THIS_PROP_CMP_GLOB_PROP) {
                    const int cond = ((aux & 1u) != 0u) ? !eq : eq;
                    *outRet = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
                    return 1;
                }
                const int takeTrue = (aux != 0u) ? !eq : eq;
                const uint32_t tIc = takeTrue ? (code[10] >> 16) : (code[13] >> 16);
                const ChPicEntry *te = &cics[tIc].entries[0];
                if (__builtin_expect(te->shapeId == thisShape && (te->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
                    uint32_t svt;
                    memcpy(&svt, cage + thisOff + sizeof(ChObjectCell) + (size_t)te->slot * 4u, 4);
                    *outRet = ch_unpack_sv_hot(cage, svt);
                    return 1;
                }
                getObj = thisVal;
                getIc = tIc;
                goto do_get_prop_ret;
            }
        }
    }

    switch (kind) {
        case CH_LEAF_RET_IMM:
            *outRet = ch_interp_imm_value(aux);
            return 1;
        case CH_LEAF_RET_INT:
            *outRet = ch_f64_to_u64_nonan((double)SBX_OF(code[0]));
            return 1;
        case CH_LEAF_RET_ARG:
            *outRet = ((uint32_t)aux < argc) ? argSrc[aux] : CH_ETAG_UNDEFINED;
            return 1;
        case CH_LEAF_RET_THIS:
            if (aux == 0u && __builtin_expect(!ch_is_object(thisVal) && !ch_is_closure(thisVal), 0)) {
                if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) {
                    *outRet = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
                    return 1;
                }
                return 0;
            }
            *outRet = thisVal;
            return 1;
        case CH_LEAF_ARG0_GET_PROP:
            getObj = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            getIc = code[1] >> 16;
            goto do_get_prop_ret;
        case CH_LEAF_THIS_SET_PROP_IMM:
            if (mode == 0) return 0;
            setVal = ch_interp_imm_value(aux);
            setIc = code[3] >> 16;
            goto do_set_prop;
        case CH_LEAF_THIS_SET_PROP_ARG0:
            if (mode == 0) return 0;
            setVal = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            setIc = code[2] >> 16;
            goto do_set_prop;
        case CH_LEAF_THIS_SET_PROP_GLOBAL:
            if (mode == 0) return 0;
            if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[2] >> 16], &setVal), 0)) return 0;
            setIc = code[4] >> 16;
            goto do_set_prop;
        case CH_LEAF_ARG_PROP_CMP: {
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            const uint64_t a1 = (argc >= 2u) ? argSrc[1] : CH_ETAG_UNDEFINED;
            uint64_t v0, v1;
            if (__builtin_expect(!ch_pic_get_prop_own4(cage, a0, &cics[code[1] >> 16], &v0), 0)) return 0;
            if (__builtin_expect(!ch_pic_get_prop_own4(cage, a1, &cics[code[3] >> 16], &v1), 0)) return 0;
            if (__builtin_expect(!ch_is_number(v0) || !ch_is_number(v1), 0)) return 0;
            const double d0 = ch_u64_to_f64(v0);
            const double d1 = ch_u64_to_f64(v1);
            int cond;
            if (aux == 0u) cond = (d0 < d1);
            else if (aux == 1u) cond = (d0 <= d1);
            else if (aux == 2u) cond = (d0 > d1);
            else cond = (d0 >= d1);
            *outRet = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        case CH_LEAF_ARG0_TYPEOF_IS: {
            if (mode == 1) return 0;
            const uint32_t strIdx = BX_OF(code[1]);
            if (__builtin_expect(cfm->strPool == NULL || strIdx >= cfm->numStrings, 0)) return 0;
            const uint64_t wantStr = cfm->strPool[strIdx];
            if (__builtin_expect(wantStr == 0u || !ch_is_string(wantStr), 0)) return 0;
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            const uint64_t tv = ch_tc_typeof_inline(vm, cage, a0);
            int eq = (tv == wantStr);
            if (!eq) {
                const uint32_t tp = ch_as_ptr(tv);
                const uint32_t kp = ch_as_ptr(wantStr);
                if (__builtin_expect(tp == 0u || kp == 0u, 0)) return 0;
                ChCellHeader th, kh;
                memcpy(&th, cage + tp, sizeof(th));
                memcpy(&kh, cage + kp, sizeof(kh));
                if (th.extra == kh.extra) {
                    if (th.kind != CH_CELL_STRING_INLINE || kh.kind != CH_CELL_STRING_INLINE ||
                        (th.flags & CH_FLAG_ASCII) == 0u || (kh.flags & CH_FLAG_ASCII) == 0u) {
                        return 0;
                    }
                    const uint8_t *tb = cage + tp + sizeof(ChStringInlineCell);
                    const uint8_t *kb = cage + kp + sizeof(ChStringInlineCell);
                    eq = 1;
                    for (uint32_t i = 0u; i < th.extra; i++) {
                        if (tb[i] != kb[i]) { eq = 0; break; }
                    }
                }
            }
            const int cond = (aux != 0u) ? !eq : eq;
            *outRet = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        case CH_LEAF_ARG0_INSTANCEOF_GLOBAL: {
            if (mode == 1) return 0;
            uint64_t gVal;
            if (__builtin_expect(!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &cics[code[1] >> 16], &gVal), 0)) return 0;
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            const int r = ch_interp_instanceof_fast(vm, cage, a0, gVal);
            if (__builtin_expect(r < 0, 0)) return 0;
            *outRet = r ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        case CH_LEAF_ARG0_TYPEOF: {
            if (mode == 1) return 0;
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            *outRet = ch_tc_typeof_inline(vm, cage, a0);
            return 1;
        }
        case CH_LEAF_ARG0_STRICT_EQ_IMM: {
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            const int eq = (a0 == ch_interp_imm_value(aux & 3u));
            const int cond = ((aux & 4u) != 0u) ? !eq : eq;
            *outRet = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        case CH_LEAF_ARGS_STRICT_EQ: {
            const uint64_t a0 = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            const uint64_t a1 = (argc >= 2u) ? argSrc[1] : CH_ETAG_UNDEFINED;
            int eq;
            if (ch_is_number(a0) && ch_is_number(a1)) {
                eq = (ch_u64_to_f64(a0) == ch_u64_to_f64(a1));
            } else if (a0 == a1) {
                eq = 1;
            } else if (__builtin_expect((ch_is_string(a0) && ch_is_string(a1)) || (ch_is_cell(a0) && ch_is_cell(a1)), 0)) {
                return 0;
            } else {
                eq = 0;
            }
            const int cond = (aux != 0u) ? !eq : eq;
            *outRet = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        case CH_LEAF_ARG0_SET_PROP_ARG1: {
            setObj = (argc >= 1u) ? argSrc[0] : CH_ETAG_UNDEFINED;
            setVal = (argc >= 2u) ? argSrc[1] : CH_ETAG_UNDEFINED;
            setIc = code[1] >> 16;
            goto do_set_prop;
        }
        default:
            return 0;
    }

do_get_prop_ret:
    return ch_pic_get_prop_own4(cage, getObj, &cics[getIc], outRet);

do_set_prop:
    if (__builtin_expect(!ch_interp_set_prop_fast(vm, cage, setObj, setVal, &cics[setIc]), 0)) return 0;
    *outRet = setRet;
    return 1;
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_method(CH_TC_PARAMS);

/* Cold helper: finds the own-inline slot of `extWord`'s property on `oc` (shapeId), checking the
 * callee's PIC first and falling back to ChShapeStore for untaken branches (e.g. ternary). */
static inline uint32_t ch_tc_leaf_own_slot(
    ChVmState *vm,
    const uint8_t *cage,
    uint32_t off,
    ChObjectCell oc,
    const ChFuncMeta *cfm,
    uint32_t extWord
) {
    const uint32_t shapeId = oc.header.extra;
    const ChPic4 *lic = &cfm->ics[extWord >> 16];
    for (int j = 0; j < 4; j++) {
        const uint32_t lke = lic->entries[j].kindEpoch;
        if ((lke & 0xffu) == CH_PIC_EMPTY) break;
        if (lic->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
            return lic->entries[j].slot;
        }
    }
    if ((oc.header.flags & (CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0u) return UINT32_MAX;
    const ChShapeDesc *sd = ch_shape_desc(vm->shapeStore, shapeId);
    if (sd == NULL || sd->special != 0u) return UINT32_MAX;
    const uint32_t gAtom = ch_module_atom(vm, cfm, extWord & 0xffffu);
    if (gAtom == 0u) return UINT32_MAX;
    const ChPropEntry *pe = ch_shape_find(vm->shapeStore, sd, gAtom);
    if (pe == NULL || pe->slot >= oc.header.aux) return UINT32_MAX;
    uint32_t sv;
    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)pe->slot * 4u, 4);
    if (sv == CH_SV_EMPTY || ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && sv != 0u && cage[sv] == CH_CELL_ACCESSOR)) {
        return UINT32_MAX;
    }
    return pe->slot;
}

/* Cold helper: upgrades a matching CH_PIC_PROTO_METHOD entry at the CALL_METHOD site to a direct
 * CH_PIC_PROTO_LEAF_* entry and quickens CH_OP_CALL_METHOD -> CH_XOP_CALL_METHOD_LEAF, then tail-calls
 * ch_tc_call_leaf_method with bit 0 set on cfm so steady-state execution stays 0-frame / 0-bl. */
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_upgrade_leaf_method(CH_TC_PARAMS) {
    const ChFuncMeta *cfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    const uint64_t thisVal = regs[B_OF(w)];
    if (ch_is_object(thisVal) && ics != NULL && vm->jitEnabled == 0u &&
        (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u) {
        const uint32_t off = ch_as_ptr(thisVal);
        if (off != 0u) {
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(oc));
            if (oc.header.kind == CH_CELL_OBJECT) {
                const uint32_t shapeId = oc.header.extra;
                const uint32_t epoch = vm->picEpoch;
                ChPic4 *ic = &ics[ip[0] >> 16];
                ChPicEntry *me = NULL;
                for (int i = 0; i < 4; i++) {
                    const uint32_t kei = ic->entries[i].kindEpoch;
                    const uint32_t ki = kei & 0xffu;
                    if (ki == CH_PIC_EMPTY) break;
                    if (ic->entries[i].shapeId == shapeId &&
                        ic->entries[i].aux == oc.proto &&
                        (kei >> 8) == epoch &&
                        (ki == CH_PIC_PROTO_METHOD || ki == CH_PIC_PROTO_INLINE ||
                         ki == CH_PIC_PROTO_DEEP_INLINE || ki == CH_PIC_PROTO_OVERFLOW)) {
                        me = &ic->entries[i];
                        break;
                    }
                }
                if (me != NULL) {
                    const uint8_t lk = cfm->leafKind;
                    uint32_t newKind = 0u;
                    uint32_t newSlot = 0u;
                    if (lk == CH_LEAF_THIS_GET_PROP || lk == CH_LEAF_THIS_GET_PROP_LEN || lk == CH_LEAF_THIS_GET_PROP_ELEM) {
                        if (cfm->ics != NULL) {
                            const ChPic4 *lic = &cfm->ics[cfm->code[2] >> 16];
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
                                    newSlot = lic->entries[j].slot;
                                    newKind = (lk == CH_LEAF_THIS_GET_PROP) ? CH_PIC_PROTO_LEAF_PROP
                                        : (lk == CH_LEAF_THIS_GET_PROP_LEN ? CH_PIC_PROTO_LEAF_PROP_LEN : CH_PIC_PROTO_LEAF_PROP_ELEM);
                                    break;
                                }
                            }
                        }
                    } else if (lk == CH_LEAF_RET_IMM) {
                        uint32_t sv;
                        if (ch_interp_pack_sv_noalloc(ch_interp_imm_value(cfm->leafAux), &sv)) {
                            newKind = CH_PIC_PROTO_LEAF_CONST;
                            newSlot = sv;
                        }
                    } else if (lk == CH_LEAF_RET_INT) {
                        const int32_t iv = SBX_OF(cfm->code[0]);
                        newKind = CH_PIC_PROTO_LEAF_CONST;
                        newSlot = ((uint32_t)iv << 3) | CH_STAG_SMI;
                    } else if (lk == CH_LEAF_THIS_SET_PROP_IMM && cfm->leafAux <= 3u) {
                        if (cfm->ics != NULL) {
                            const ChPic4 *lic = &cfm->ics[cfm->code[3] >> 16];
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE &&
                                    lic->entries[j].slot < 0x10000u) {
                                    newKind = CH_PIC_PROTO_LEAF_SET_IMM;
                                    newSlot = ((uint32_t)cfm->leafAux << 16) | lic->entries[j].slot;
                                    break;
                                }
                            }
                        }
                    } else if (lk == CH_LEAF_THIS_SET_PROP_ARG0) {
                        if (cfm->ics != NULL) {
                            const ChPic4 *lic = &cfm->ics[cfm->code[2] >> 16];
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE &&
                                    lic->entries[j].slot < 0x10000u) {
                                    newKind = CH_PIC_PROTO_LEAF_SET_ARG0;
                                    newSlot = lic->entries[j].slot;
                                    break;
                                }
                            }
                        }
                    } else if (lk == CH_LEAF_THIS_INC_PROP) {
                        if (cfm->ics != NULL) {
                            const ChPic4 *lic0 = &cfm->ics[cfm->code[2] >> 16];
                            const ChPic4 *lic1 = &cfm->ics[cfm->code[5] >> 16];
                            uint32_t s0 = UINT32_MAX, s1 = UINT32_MAX;
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic0->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic0->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
                                    s0 = lic0->entries[j].slot; break;
                                }
                            }
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic1->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic1->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
                                    s1 = lic1->entries[j].slot; break;
                                }
                            }
                            if (s0 != UINT32_MAX && s0 == s1 && s0 < 0x10000u) {
                                newKind = CH_PIC_PROTO_LEAF_INC_PROP;
                                newSlot = s0;
                            }
                        }
                    } else if (cfm->aotFn == NULL && cfm->pad1 == (uint16_t)vm->padFast &&
                               cfm >= vm->funcs && (uint32_t)(cfm - vm->funcs) < vm->numFuncs) {
                        const uint32_t cfnId = (uint32_t)(cfm - vm->funcs);
                        if (lk == CH_LEAF_THIS_TERNARY_PROP && cfnId < (1u << 17) && cfm->ics != NULL) {
                            const uint32_t sCond = ch_tc_leaf_own_slot(vm, cage, off, oc, cfm, cfm->code[2]);
                            const uint32_t sTrue = ch_tc_leaf_own_slot(vm, cage, off, oc, cfm, cfm->code[10]);
                            const uint32_t sFalse = ch_tc_leaf_own_slot(vm, cage, off, oc, cfm, cfm->code[13]);
                            if (sCond < 32u && sTrue < 32u && sFalse < 32u) {
                                newKind = CH_PIC_PROTO_LEAF_TERNARY;
                                newSlot = (sCond << 27) | (sTrue << 22) | (sFalse << 17) | cfnId;
                            } else {
                                newKind = CH_PIC_PROTO_LEAF_FN;
                                newSlot = cfnId;
                            }
                        } else if (lk == CH_LEAF_THIS_PROP_CMP_GLOB_PROP && cfnId < (1u << 20) && cfm->ics != NULL) {
                            const uint32_t sCond = ch_tc_leaf_own_slot(vm, cage, off, oc, cfm, cfm->code[2]);
                            if (sCond < 4096u) {
                                newKind = CH_PIC_PROTO_LEAF_CMP_GLOB_PROP;
                                newSlot = (sCond << 20) | cfnId;
                            } else {
                                newKind = CH_PIC_PROTO_LEAF_FN;
                                newSlot = cfnId;
                            }
                        } else if ((lk == CH_LEAF_THIS_DELEGATE_0 || lk == CH_LEAF_THIS_DELEGATE_1) &&
                                   cfnId < (1u << 20) && cfm->ics != NULL) {
                            const uint32_t innerIcIdx = (lk == CH_LEAF_THIS_DELEGATE_0)
                                ? (cfm->code[4] >> 16) : (cfm->code[5] >> 16);
                            const uint32_t ike = cfm->ics[innerIcIdx].entries[0].kindEpoch;
                            const uint32_t ikind = ike & 0xffu;
                            if ((ike >> 8) == epoch &&
                                (ikind == CH_PIC_PROTO_LEAF_PROP_LEN || ikind == CH_PIC_PROTO_LEAF_PROP_ELEM ||
                                 ikind == CH_PIC_PROTO_LEAF_PROP || ikind == CH_PIC_PROTO_LEAF_CONST)) {
                                const uint32_t s0 = ch_tc_leaf_own_slot(vm, cage, off, oc, cfm, cfm->code[2]);
                                if (s0 < 4096u) {
                                    newKind = CH_PIC_PROTO_LEAF_DELEGATE;
                                    newSlot = (s0 << 20) | cfnId;
                                } else {
                                    ((ChFuncMeta *)cfm)->leafKind = CH_LEAF_NONE;
                                }
                            } else if (ikind == CH_PIC_EMPTY) {
                                /* Inner function has not run yet; let this call warm its ICs. */
                            } else if ((ike >> 8) == epoch &&
                                       (ikind == CH_PIC_PROTO_INLINE || ikind == CH_PIC_PROTO_DEEP_INLINE ||
                                        ikind == CH_PIC_PROTO_OVERFLOW)) {
                                /* Inner call has not upgraded to CH_PIC_PROTO_METHOD/LEAF yet; wait 1 call. */
                            } else if ((ike >> 8) == epoch && ikind == CH_PIC_PROTO_METHOD) {
                                const uint32_t icl = cfm->ics[innerIcIdx].entries[0].slot;
                                int willUpgrade = 0;
                                if (icl != 0u) {
                                    ChCellHeader ihdr;
                                    memcpy(&ihdr, cage + icl, sizeof(ihdr));
                                    if (ihdr.kind == CH_CELL_CLOSURE && (ihdr.extra & CH_UNMAT_FN_BIT) == 0u &&
                                        ihdr.extra < vm->numFuncs) {
                                        const uint8_t ilk = vm->funcs[ihdr.extra].leafKind;
                                        if (ilk == CH_LEAF_THIS_GET_PROP || ilk == CH_LEAF_THIS_GET_PROP_LEN ||
                                            ilk == CH_LEAF_THIS_GET_PROP_ELEM || ilk == CH_LEAF_RET_IMM ||
                                            ilk == CH_LEAF_RET_INT) {
                                            willUpgrade = 1;
                                        }
                                    }
                                }
                                if (!willUpgrade) {
                                    ((ChFuncMeta *)cfm)->leafKind = CH_LEAF_NONE;
                                }
                            } else {
                                ((ChFuncMeta *)cfm)->leafKind = CH_LEAF_NONE;
                            }
                        } else if (cfnId < (1u << 20) && cfm->ics != NULL &&
                                   (lk == CH_LEAF_THIS_BITOP_GLOBAL_SET ||
                                    (lk == CH_LEAF_THIS_MASK_OR_EQ && cfm->leafAux == 1u) ||
                                    lk == CH_LEAF_THIS_SET_PROP_GLOBAL)) {
                            const uint32_t rIc = (lk == CH_LEAF_THIS_SET_PROP_GLOBAL)
                                ? (cfm->code[4] >> 16) : (cfm->code[2] >> 16);
                            const ChPic4 *lic0 = &cfm->ics[rIc];
                            uint32_t s0 = UINT32_MAX;
                            for (int j = 0; j < 4; j++) {
                                const uint32_t lke = lic0->entries[j].kindEpoch;
                                if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                if (lic0->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
                                    s0 = lic0->entries[j].slot; break;
                                }
                            }
                            if (s0 < 4096u && lk == CH_LEAF_THIS_BITOP_GLOBAL_SET) {
                                const ChPic4 *lic1 = &cfm->ics[cfm->code[7] >> 16];
                                uint32_t s1 = UINT32_MAX;
                                for (int j = 0; j < 4; j++) {
                                    const uint32_t lke = lic1->entries[j].kindEpoch;
                                    if ((lke & 0xffu) == CH_PIC_EMPTY) break;
                                    if (lic1->entries[j].shapeId == shapeId && (lke & 0xffu) == CH_PIC_OWN_INLINE) {
                                        s1 = lic1->entries[j].slot; break;
                                    }
                                }
                                if (s1 != s0) s0 = UINT32_MAX;
                            }
                            if (s0 < 4096u) {
                                newKind = (lk == CH_LEAF_THIS_BITOP_GLOBAL_SET) ? CH_PIC_PROTO_LEAF_BITOP_GLOB
                                    : (lk == CH_LEAF_THIS_MASK_OR_EQ ? CH_PIC_PROTO_LEAF_MASK_OR_EQ : CH_PIC_PROTO_LEAF_SET_GLOB);
                                newSlot = (s0 << 20) | cfnId;
                            } else {
                                newKind = CH_PIC_PROTO_LEAF_FN;
                                newSlot = cfnId;
                            }
                        } else if (lk != CH_LEAF_THIS_DELEGATE_0 && lk != CH_LEAF_THIS_DELEGATE_1) {
                            newKind = CH_PIC_PROTO_LEAF_FN;
                            newSlot = cfnId;
                        }
                    }
                    if (newKind != 0u) {
                        me->slot = newSlot;
                        me->kindEpoch = (epoch << 8) | newKind;
                        const uint32_t curOp = OP_OF(ip[-1]);
                        if (newKind == CH_PIC_PROTO_LEAF_PROP && curOp == CH_OP_CALL_METHOD &&
                            me == &ic->entries[0] && (ic->entries[1].kindEpoch & 0xffu) == CH_PIC_EMPTY) {
                            ch_interp_quicken(fm, ip - 1, CH_XOP_CALL_METHOD_LEAF_PROP);
                        } else if (curOp == CH_OP_CALL_METHOD || curOp == CH_XOP_CALL_METHOD_POLY ||
                                   curOp == CH_XOP_CALL_METHOD_LEAF_PROP) {
                            ch_interp_quicken(fm, ip - 1, CH_XOP_CALL_METHOD_LEAF);
                        }
                    }
                }
            }
        }
    }
    fp = (ChCallFrame *)((uintptr_t)cfm | (uintptr_t)1u);
    CH_TC_TAIL(ch_tc_call_leaf_method);
}

/* Tail-called with cfm packed in the `fp` parameter slot (caller's fp is always vm->fp).
 * Bit 0 of `fp` is set when invoked from CH_XOP_CALL_METHOD_LEAF / ch_tc_upgrade_leaf_method. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_method(CH_TC_PARAMS) {
    const uintptr_t raw = (uintptr_t)fp;
    const ChFuncMeta *cfm = (const ChFuncMeta *)(raw & ~(uintptr_t)1u);
    if (__builtin_expect((raw & (uintptr_t)1u) == 0u && vm->jitEnabled == 0u &&
            ics != NULL && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
            (OP_OF(ip[-1]) == CH_OP_CALL_METHOD || OP_OF(ip[-1]) == CH_XOP_CALL_METHOD_LEAF ||
             OP_OF(ip[-1]) == CH_XOP_CALL_METHOD_LEAF_PROP || OP_OF(ip[-1]) == CH_XOP_CALL_METHOD_POLY), 0)) {
        CH_TC_TAIL(ch_tc_upgrade_leaf_method);
    }
    fp = vm->fp;
    if (__builtin_expect(fp + 1 >= vm->frameEnd, 0)) CH_TC_TAIL(ch_tc_stack_overflow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    uint64_t out;
    if (__builtin_expect(ch_interp_eval_leaf(vm, cage, cfm, regs[reg], &regs[(uint8_t)(reg + 1u)], argc, &out, 1), 1)) {
        regs[dst] = out;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_call(CH_TC_PARAMS) {
    const ChFuncMeta *cfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    if (__builtin_expect(fp + 1 >= vm->frameEnd, 0)) CH_TC_TAIL(ch_tc_stack_overflow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    if (__builtin_expect(cfm->leafKind == CH_LEAF_NEW_GLOBAL_CTOR_2, 0)) {
        if (__builtin_expect(vm->gcStress == 0u && (vm->allocFlags == 0u || vm->barrierLimit <= 8u) && cfm->ics != NULL, 1)) {
            uint64_t gVal;
            const uint32_t epoch = vm->picEpoch;
            if (__builtin_expect(ch_tc_get_global_inline(cage, epoch, vm->globalObj, vm->globalLexEnv, &cfm->ics[cfm->code[1] >> 16], &gVal) && ch_is_closure(gVal), 1)) {
                const uint32_t clOff = ch_as_ptr(gVal);
                if (__builtin_expect(clOff != 0u, 1)) {
                    ChClosureCell cl;
                    memcpy(&cl, cage + clOff, sizeof(cl));
                    const uint32_t ctorFnId = cl.header.extra;
                    if (__builtin_expect(((cl.header.flags & CH_FLAG_NON_CTOR) | (ctorFnId & CH_UNMAT_FN_BIT)) == 0u && cl.env != 0u, 1)) {
                        const ChFuncMeta *ctorFm = &vm->funcs[ctorFnId];
                        if (__builtin_expect(ctorFm->leafKind == CH_LEAF_CTOR_SET_PROPS && ctorFm->leafAux == 2u &&
                                             ctorFm->ics != NULL &&
                                             (((uint64_t)(ctorFm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)ctorFm->aotFn) == 0u, 1)) {
                            const uint32_t *ccode = ctorFm->code;
                            if (__builtin_expect(OP_OF(ccode[1]) == CH_OP_SET_PROP && OP_OF(ccode[3]) == CH_OP_SET_PROP, 1)) {
                                const ChPic4 *cics = ctorFm->ics;
                                const uint32_t addProtoKE = (epoch << 8) | CH_PIC_ADD_INLINE_PROTO;
                                const uint32_t addKE = (epoch << 8) | CH_PIC_ADD_INLINE;
                                const ChPicEntry *e0 = &cics[ccode[2] >> 16].entries[0];
                                const ChPicEntry *e1 = &cics[ccode[4] >> 16].entries[0];
                                uint32_t s0, sh1, s1, sh2;
                                int ok = 0;
                                if (e0->shapeId == 0u) {
                                    if (e0->kindEpoch == addProtoKE && e0->aux == cl.env) {
                                        s0 = CH_PIC_ADD_PROTO_SLOT(e0->slot);
                                        sh1 = CH_PIC_ADD_PROTO_SHAPE(e0->slot);
                                        ok = 1;
                                    } else if (e0->kindEpoch == addKE) {
                                        s0 = e0->slot;
                                        sh1 = e0->aux;
                                        ok = 1;
                                    }
                                }
                                if (ok && e1->shapeId == sh1) {
                                    if (e1->kindEpoch == addProtoKE && e1->aux == cl.env) {
                                        s1 = CH_PIC_ADD_PROTO_SLOT(e1->slot);
                                        sh2 = CH_PIC_ADD_PROTO_SHAPE(e1->slot);
                                    } else if (e1->kindEpoch == addKE) {
                                        s1 = e1->slot;
                                        sh2 = e1->aux;
                                    } else {
                                        ok = 0;
                                    }
                                } else {
                                    ok = 0;
                                }
                                const uint32_t cap = ctorFm->ctorInlineCap; /* 0 before the first `new` */
                                if (__builtin_expect(ok && s0 < cap && s1 < cap, 1)) {
                                    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
                                    const uint32_t savedNursery = vm->nurseryPtr;
                                    if (__builtin_expect(savedNursery + objSize <= vm->nurseryEnd, 1)) {
                                        vm->nurseryPtr = savedNursery + objSize;
                                        const uint64_t *argSrc = &regs[(uint8_t)(reg + 1u)];
                                        const uint32_t ctorArgc = argc < 2u ? argc : 2u;
                                        const uint8_t p0 = B_OF(ccode[1]);
                                        const uint8_t p1 = B_OF(ccode[3]);
                                        const uint64_t v0 = (p0 < ctorArgc) ? argSrc[p0] : CH_ETAG_UNDEFINED;
                                        const uint64_t v1 = (p1 < ctorArgc) ? argSrc[p1] : CH_ETAG_UNDEFINED;
                                        uint32_t sv0, sv1;
                                        if (__builtin_expect(ch_tc_pack_sv_owned_inline(vm, cage, v0, &sv0) &&
                                                             ch_tc_pack_sv_owned_inline(vm, cage, v1, &sv1), 1)) {
                                            uint8_t *objDst = cage + savedNursery;
                                            ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, sh2 }, 0, cl.env };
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
                                            memcpy(slots + (size_t)s0 * 4u, &sv0, 4);
                                            memcpy(slots + (size_t)s1 * 4u, &sv1, 4);
                                            regs[dst] = CH_PTAG_OBJECT | (uint64_t)savedNursery;
                                            CH_TC_DISPATCH();
                                        }
                                        vm->nurseryPtr = savedNursery;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        CH_TC_TAIL(ch_tc_call_slow);
    }
    uint64_t out;
    if (__builtin_expect(ch_interp_eval_leaf(vm, cage, cfm, CH_ETAG_UNDEFINED, &regs[(uint8_t)(reg + 1u)], argc, &out, 0), 1)) {
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_leaf_this(CH_TC_PARAMS) {
    const ChFuncMeta *cfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    if (__builtin_expect(fp + 1 >= vm->frameEnd, 0)) CH_TC_TAIL(ch_tc_stack_overflow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    uint64_t out;
    if (__builtin_expect(ch_interp_eval_leaf(vm, cage, cfm, regs[(uint8_t)(reg + 1u)], &regs[(uint8_t)(reg + 2u)], argc, &out, 2), 1)) {
        regs[dst] = out;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_call_this_slow);
}

/* Not 0 when a call of `cfm` needs the slow path: another realm, AOT code, a fuel limit, or a debugger. */
static inline __attribute__((always_inline)) uint64_t ch_tc_callee_special(const ChVmState *vm, const ChFuncMeta *cfm) {
    uint64_t limits;
    _Static_assert(offsetof(ChVmState, debugFlags) == offsetof(ChVmState, hasFuelLimit) + 4u, "hasFuelLimit and debugFlags are read together");
    memcpy(&limits, &vm->hasFuelLimit, 8);
    return (uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast) | (uintptr_t)cfm->aotFn | limits;
}

#define CH_TC_PUSH_CLOSURE_OFF_FAST_EX(CL_OFF, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN, LEAF_FN, LEAF_TAG) do { \
    const uint32_t _clOff = (CL_OFF); \
    ChCellHeader _hdr; \
    memcpy(&_hdr, cage + _clOff, sizeof(_hdr)); \
    const uint32_t _calleeFnId = _hdr.extra; \
    if (__builtin_expect(((_hdr.flags & CH_FLAG_CLASS_CTOR) | (_calleeFnId & CH_UNMAT_FN_BIT)) != 0u, 0)) CH_TC_TAIL(SLOW_FN); \
    ChFuncMeta *_cfm = &vm->funcs[_calleeFnId]; \
    const uint64_t _special = ch_tc_callee_special(vm, _cfm); \
    if (__builtin_expect((_special | _cfm->leafKind) != 0u, 0)) { \
        if (_special != 0u) CH_TC_TAIL(SLOW_FN); \
        if (_cfm->leafKind < CH_LEAF_CTOR_SET_PROPS) { \
            CH_MUSTTAIL return (LEAF_FN)(vm, (ChCallFrame *)((uintptr_t)_cfm | (uintptr_t)(LEAF_TAG)), fm, ip, regs, ics, cage, tbl, w); \
        } \
    } \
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
    _nxt->savedIcs = ics; \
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

#define CH_TC_PUSH_CLOSURE_OFF_FAST(CL_OFF, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN, LEAF_FN) \
    CH_TC_PUSH_CLOSURE_OFF_FAST_EX(CL_OFF, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN, LEAF_FN, 0u)

#define CH_TC_PUSH_CLOSURE_OFF_FAST_NOLEAF(CL_OFF, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN) do { \
    const uint32_t _clOff = (CL_OFF); \
    ChCellHeader _hdr; \
    memcpy(&_hdr, cage + _clOff, sizeof(_hdr)); \
    const uint32_t _calleeFnId = _hdr.extra; \
    if (__builtin_expect(((_hdr.flags & CH_FLAG_CLASS_CTOR) | (_calleeFnId & CH_UNMAT_FN_BIT)) != 0u, 0)) CH_TC_TAIL(SLOW_FN); \
    ChFuncMeta *_cfm = &vm->funcs[_calleeFnId]; \
    if (__builtin_expect(ch_tc_callee_special(vm, _cfm) != 0u, 0)) CH_TC_TAIL(SLOW_FN); \
    ChCallFrame *_nxt = fp + 1; \
    uint64_t *_newRegs = regs + fm->numRegs; \
    const uint32_t _calleeRegs = _cfm->numRegs; \
    if (__builtin_expect(_nxt >= vm->frameEnd || _newRegs + _calleeRegs > vm->regEnd, 0)) { \
        ip = (SAVED_IP); \
        CH_TC_TAIL(ch_tc_stack_overflow); \
    } \
    const uint32_t _copyCount = (ARGC) < _calleeRegs ? (ARGC) : _calleeRegs; \
    const uint64_t *_argSrc = &regs[(ARG_START)]; \
    ch_tc_init_call_regs(_newRegs, _argSrc, _copyCount, _calleeRegs); \
    _nxt->savedIp = (SAVED_IP); \
    _nxt->savedIcs = ics; \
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

#define CH_TC_PUSH_CLOSURE_FAST(CALLEE, THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN, LEAF_FN) do { \
    if (__builtin_expect(!ch_is_closure(CALLEE), 0)) CH_TC_TAIL(SLOW_FN); \
    CH_TC_PUSH_CLOSURE_OFF_FAST(ch_as_ptr(CALLEE), THIS_VAL, DST, ARG_START, ARGC, SAVED_IP, SLOW_FN, LEAF_FN); \
} while (0)

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    CH_TC_PUSH_CLOSURE_FAST(callee, CH_ETAG_UNDEFINED, dst, reg + 1u, argc, ip, ch_tc_call_slow, ch_tc_call_leaf_call);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call_this(CH_TC_PARAMS) {
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[reg];
    const uint64_t thisVal = regs[reg + 1u];
    CH_TC_PUSH_CLOSURE_FAST(callee, thisVal, dst, reg + 2u, argc, ip, ch_tc_call_this_slow, ch_tc_call_leaf_this);
}

/* All tail calls of closures that ch_tc_tail_call does not do itself. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_tail_call_general(CH_TC_PARAMS) {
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

/* A tail call uses the frame of the caller again (the same steps as ch_interp_tail_call_frame). A native
 * function and a call from the first frame of the run get a normal call: a RET follows the instruction. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_tail_call(CH_TC_PARAMS) {
    const uint64_t *const src = &regs[B_OF(w)];
    const uint64_t callee = src[0];
    if (!ch_is_closure(callee)) CH_TC_TAIL(ch_tc_x_call_this_builtin);
    if (__builtin_expect(fp == vm->entryFp || (fp->newTarget & CH_CONSTRUCT_FRAME_BIT) != 0u, 0)) CH_TC_TAIL(ch_tc_call_this);
    const uint32_t clOff = ch_as_ptr(callee), argc = C_OF(w);
    ChCellHeader hdr;
    memcpy(&hdr, cage + clOff, sizeof(hdr));
    if (__builtin_expect(((hdr.flags & CH_FLAG_CLASS_CTOR) | (hdr.extra & CH_UNMAT_FN_BIT)) != 0u, 0)) CH_TC_TAIL(ch_tc_tail_call_general);
    ChFuncMeta *const cfm = &vm->funcs[hdr.extra];
    const ChCallFrame *const prev = fp - 1;
    uint64_t *const frameBase = prev->regs + vm->funcs[prev->fnId].numRegs;
    uint64_t *const newRegs = frameBase + argc;
    const uint32_t calleeRegs = cfm->numRegs;
    if (__builtin_expect(ch_tc_callee_special(vm, cfm) != 0u || newRegs + calleeRegs > vm->regEnd, 0)) CH_TC_TAIL(ch_tc_tail_call_general);
    fp->thisVal = src[1];
    /* The arguments go to the start of the frame, which is below their old place. */
    for (uint32_t i = 0; i < argc; i++) {
        __asm__("" : "+r"(i));
        frameBase[i] = src[2u + i];
    }
    ch_tc_init_call_regs(newRegs, frameBase, argc < calleeRegs ? argc : calleeRegs, calleeRegs);
    fp->regs = newRegs;
    fp->argPtr = frameBase;
    ch_frame_store_ids(fp, hdr.extra, clOff);
    fp->argc = (uint16_t)argc;
    fp->tryDepth = 0u;
    fp->pad = 0u;
    fm = cfm;
    ip = cfm->code;
    regs = newRegs;
    ics = cfm->ics;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_call_method_general(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    uint32_t clOff;
    ChPic4 *const ic = &ics[ip[0] >> 16];
    const int mres = ch_interp_get_method_closure_off(vm, cage, vm->picEpoch, thisVal, ic, &clOff);
    if (__builtin_expect(mres == 0, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (mres == 1 && vm->jitEnabled == 0u && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
        OP_OF(ip[-1]) == CH_OP_CALL_METHOD &&
        ic->entries[1].kindEpoch == ((vm->picEpoch << 8) | CH_PIC_PROTO_METHOD)) {
        ch_interp_quicken(fm, ip - 1, CH_XOP_CALL_METHOD_POLY);
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST_EX(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method, (uint32_t)(mres == 2));
}

/* Tail-called from ch_tc_x_call_method_leaf with clOff packed into `fp` (caller's fp is vm->fp)
 * when a polymorphic site mixes CH_PIC_PROTO_LEAF_* and CH_PIC_PROTO_METHOD entries. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_push_method_cl(CH_TC_PARAMS) {
    const uint32_t clOff = (uint32_t)(uintptr_t)fp;
    fp = vm->fp;
    const uint32_t reg = B_OF(w);
    CH_TC_PUSH_CLOSURE_OFF_FAST_EX(clOff, regs[reg], A_OF(w), reg + 1u, C_OF(w), ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method, 0u);
}

/* Quickened 2..4-way polymorphic prototype method dispatch (CH_PIC_PROTO_METHOD across entries 0..3):
 * probes all 4 (shapeId, protoOff) entries inline without bouncing through ch_tc_call_method_general. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_poly(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint32_t reg = B_OF(w);
    const uint64_t thisVal = regs[reg];
    CH_TC_OBJECT_OFF(off, thisVal, CH_TC_TAIL(ch_tc_call_method_slow))
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t wantKey = (uint64_t)oc.header.extra | ((uint64_t)oc.proto << 32);
    const uint32_t wantKe = (vm->picEpoch << 8) | CH_PIC_PROTO_METHOD;
    const ChPic4 *const ic = &ics[ip[0] >> 16];
    const ChPicEntry *e = &ic->entries[0];
    uint64_t ek;
    memcpy(&ek, e, 8);
    if (ek != wantKey) {
        memcpy(&ek, &ic->entries[1], 8);
        if (ek == wantKey) {
            e = &ic->entries[1];
        } else {
            memcpy(&ek, &ic->entries[2], 8);
            if (ek == wantKey) {
                e = &ic->entries[2];
            } else {
                memcpy(&ek, &ic->entries[3], 8);
                if (ek == wantKey) {
                    e = &ic->entries[3];
                } else {
                    CH_TC_TAIL(ch_tc_call_method_general);
                }
            }
        }
    }
    if (__builtin_expect(e->kindEpoch != wantKe, 0)) CH_TC_TAIL(ch_tc_call_method_general);
    CH_TC_PUSH_CLOSURE_OFF_FAST_EX(e->slot, thisVal, A_OF(w), reg + 1u, C_OF(w), ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method, 0u);
}

/* GET_PROP of a property with a getter that the cache of the site has: `return this.x` needs no frame, and all
 * other getters of script code get one here.
 * @ref LLP 0003#getters -- which getters run without a frame, and where */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_get_prop_getter(CH_TC_PARAMS) {
    const uint64_t obj = regs[B_OF(w)];
    CH_TC_OBJECT_OFF(off, obj, CH_TC_TAIL(ch_tc_get_prop_slow))
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
    const ChPicEntry *e = &ics[ip[0] >> 16].entries[0];
    const ChPicEntry *const last = e + 3;
    while (e->shapeId != oc.header.extra || (e->aux != oc.proto && (e->kindEpoch & 0xffu) != CH_PIC_OWN_ACCESSOR)) {
        if (e == last) CH_TC_TAIL(ch_tc_get_prop_slow);
        e++;
    }
    const uint32_t kind = e->kindEpoch & 0xffu;
    uint32_t holder = oc.proto;
    if (kind != CH_PIC_PROTO_SLOT_ACCESSOR) {
        if (kind != CH_PIC_OWN_ACCESSOR || e->slot >= oc.header.aux) CH_TC_TAIL(ch_tc_get_prop_slow);
        holder = (uint32_t)off;
    }
    if (__builtin_expect((e->kindEpoch >> 8) != vm->picEpoch || holder == 0u, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
    uint32_t sv;
    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == 0u, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
    ChAccessorCell acc;
    memcpy(&acc, cage + sv, sizeof(acc));
    if (__builtin_expect(acc.header.kind != CH_CELL_ACCESSOR || (acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u ||
                         (acc.getterFnId & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) {
        CH_TC_TAIL(ch_tc_get_prop_slow);
    }
    const uint32_t clOff = acc.getterFnId & ~7u;
    ChCellHeader hdr;
    memcpy(&hdr, cage + clOff, sizeof(hdr));
    if (__builtin_expect((hdr.extra & CH_UNMAT_FN_BIT) != 0u, 0)) CH_TC_TAIL(ch_tc_get_prop_slow);
    const ChFuncMeta *const gfm = &vm->funcs[hdr.extra];
    if (gfm->leafKind == CH_LEAF_THIS_GET_PROP) {
        uint64_t value;
        if (__builtin_expect(ch_tc_callee_special(vm, gfm) == 0u && ch_pic_get_prop_own4(cage, obj, &gfm->ics[gfm->code[2] >> 16], &value), 1)) {
            regs[A_OF(w)] = value;
            ip++;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST_NOLEAF(clOff, obj, A_OF(w), 0u, 0u, ip + 1, ch_tc_get_prop_slow);
}

/* A call of a prototype method that the first entry of the cache has (CH_PIC_PROTO_METHOD: an old
 * closure that is not a class). ch_tc_call_method_general does all other cases. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_call_method(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint32_t reg = B_OF(w);
    const uint64_t thisVal = regs[reg];
    CH_TC_OBJECT_OFF(off, thisVal, CH_TC_TAIL(ch_tc_call_method_slow))
    const ChPicEntry *const e = &ics[ip[0] >> 16].entries[0];
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(!((oc.header.kind == CH_CELL_OBJECT) & (e->shapeId == oc.header.extra) & (e->aux == oc.proto) &
                           (e->kindEpoch == ((vm->picEpoch << 8) | CH_PIC_PROTO_METHOD))), 0)) {
        CH_TC_TAIL(ch_tc_call_method_general);
    }
    CH_TC_PUSH_CLOSURE_OFF_FAST_EX(e->slot, thisVal, A_OF(w), reg + 1u, C_OF(w), ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method, 0u);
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
    CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method);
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

#include "DispatchTailBuiltins.h"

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
                    ch_coll_note_store(vm, t, s - 1u, 0u, val);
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
                    ch_coll_note_store(vm, t, s - 1u, 0u, val);
                    ip++;
                    regs[dst] = thisVal;
                    CH_TC_DISPATCH();
                }
                if (e->hash == hash && ch_is_string(e->key)) {
                    const int eq = ch_interp_coll_str_eq_inline(cage, e->key, raw);
                    if (eq > 0) {
                        e->value = val;
                        ch_coll_note_store(vm, t, s - 1u, 0u, val);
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
                    ch_coll_note_store(vm, t, s - 1u, 0u, val);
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
    ch_coll_note_store(vm, t, pos, key, val);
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

// @ref LLP 0003#pic-invalidation-and-epochs -- Spill-free quickened WeakMap.prototype.get
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_weakmap_get(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    ChCollTable *t = ch_interp_coll_method_table(vm, cage, regs[reg], &ics[ip[0] >> 16], CH_NATIVE_FAST_WEAKMAP_GET, CH_COLL_KIND_WEAKMAP);
    if (__builtin_expect(t == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t raw = argc > 0u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    const uint64_t ptag = raw & CH_PTAG_MASK;
    if (__builtin_expect(ptag != CH_PTAG_OBJECT && ptag != CH_PTAG_CLOSURE, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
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

// @ref LLP 0003#pic-invalidation-and-epochs -- Spill-free quickened WeakMap.prototype.has
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_weakmap_has(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    ChCollTable *t = ch_interp_coll_method_table(vm, cage, regs[reg], &ics[ip[0] >> 16], CH_NATIVE_FAST_WEAKMAP_HAS, CH_COLL_KIND_WEAKMAP);
    if (__builtin_expect(t == NULL, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t raw = argc > 0u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    const uint64_t ptag = raw & CH_PTAG_MASK;
    if (__builtin_expect(ptag != CH_PTAG_OBJECT && ptag != CH_PTAG_CLOSURE, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(ch_as_ptr(raw) == 0u || (t->addressKeys != 0u && t->validEpoch != vm->gcEpoch), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    if (__builtin_expect(t->slotCount == 0u, 0)) {
        ip++;
        regs[dst] = CH_ETAG_FALSE;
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
            regs[dst] = CH_ETAG_FALSE;
            CH_TC_DISPATCH();
        }
        if (s != CH_COLL_DELETED_SLOT) {
            const ChCollEntry *e = &entries[s - 1u];
            if (e->key == raw) {
                ip++;
                regs[dst] = CH_ETAG_TRUE;
                CH_TC_DISPATCH();
            }
        }
        i = (i + 1u) & mask;
    }
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Spill-free quickened WeakMap.prototype.set
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_weakmap_set(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t thisVal = regs[reg];
    ChCollTable *t = ch_interp_coll_method_table(vm, cage, thisVal, &ics[ip[0] >> 16], CH_NATIVE_FAST_WEAKMAP_SET, CH_COLL_KIND_WEAKMAP);
    if (__builtin_expect(t == NULL || t->slotCount == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t raw = argc > 0u ? regs[reg + 1u] : CH_ETAG_UNDEFINED;
    const uint64_t val = argc > 1u ? regs[reg + 2u] : CH_ETAG_UNDEFINED;
    const uint64_t ptag = raw & CH_PTAG_MASK;
    if (__builtin_expect((ptag != CH_PTAG_OBJECT && ptag != CH_PTAG_CLOSURE) ||
                         ch_as_ptr(raw) == 0u ||
                         (t->addressKeys != 0u && t->validEpoch != vm->gcEpoch), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint32_t hash = ch_coll_mix(raw);
    const uint32_t mask = t->slotCount - 1u;
    const uint32_t *slots = t->slots;
    ChCollEntry *entries = t->entries;
    uint32_t i = hash & mask;
    uint32_t firstDeleted = UINT32_MAX;
    uint32_t insertSlot;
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
                ch_coll_note_store(vm, t, s - 1u, 0u, val);
                ip++;
                regs[dst] = thisVal;
                CH_TC_DISPATCH();
            }
        } else if (firstDeleted == UINT32_MAX) {
            firstDeleted = i;
        }
        i = (i + 1u) & mask;
    }
    const uint32_t pos = t->count;
    if (__builtin_expect(pos >= t->cap || ((uint64_t)t->used + 1u) * 2u > (uint64_t)t->slotCount, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const ChCollEntry ne = { raw, val, hash, 1u, 1u, 0u };
    t->entries[pos] = ne;
    ch_coll_note_store(vm, t, pos, raw, val);
    t->count = pos + 1u;
    t->liveCount++;
    if (t->addressKeys == 0u) {
        t->minorGCs = vm->minorGCs;
        t->majorGCs = vm->majorGCs;
        t->youngAddressKeys = 0u;
        t->validEpoch = vm->gcEpoch;
    }
    t->addressKeys++;
    const uint32_t koff = (uint32_t)raw;
    if (koff >= vm->nurseryStart && koff < vm->nurseryEnd) {
        if (t->youngAddressKeys == 0u) t->minorGCs = vm->minorGCs;
        t->youngAddressKeys = 1u;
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
    CH_TC_PUSH_CLOSURE_OFF_FAST(clOff, thisVal, dst, (uint8_t)(reg + 1u), argc, ip + 1, ch_tc_call_method_slow, ch_tc_call_leaf_method);
}

/* Quickened direct inline leaf prototype method dispatch (CH_PIC_PROTO_LEAF_*): skips ChClosureCell
 * load, ChFuncMeta lookup, and ch_tc_call_leaf_method bounce for own-prop/const/set-imm/len/elem
 * methods across up to 4 polymorphic (shapeId, protoOff) entries. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_leaf(CH_TC_PARAMS) {
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u || ics == NULL, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint64_t thisVal = regs[reg];
    CH_TC_OBJECT_OFF(off, thisVal, CH_TC_TAIL(ch_tc_call_method_slow))
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t wantKey = (uint64_t)oc.header.extra | ((uint64_t)oc.proto << 32);
    const ChPic4 *ic = &ics[ip[0] >> 16];
    const ChPicEntry *e = &ic->entries[0];
    uint64_t ek;
    memcpy(&ek, e, 8);
    if (__builtin_expect(ek != wantKey, 0)) {
        memcpy(&ek, &ic->entries[1], 8);
        if (ek == wantKey) {
            e = &ic->entries[1];
        } else if ((ic->entries[1].kindEpoch & 0xffu) == CH_PIC_EMPTY) {
            CH_TC_TAIL(ch_tc_call_method_slow);
        } else {
            memcpy(&ek, &ic->entries[2], 8);
            if (ek == wantKey) {
                e = &ic->entries[2];
            } else if ((ic->entries[2].kindEpoch & 0xffu) == CH_PIC_EMPTY) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            } else {
                memcpy(&ek, &ic->entries[3], 8);
                if (ek == wantKey) {
                    e = &ic->entries[3];
                } else {
                    CH_TC_TAIL(ch_tc_call_method_slow);
                }
            }
        }
    }
    const uint32_t ke = e->kindEpoch;
    if (__builtin_expect((ke >> 8) != vm->picEpoch, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint32_t kind = ke & 0xffu;
    const uint32_t slot = e->slot;
    switch (kind) {
        case CH_PIC_PROTO_LEAF_PROP: {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            regs[dst] = ch_unpack_sv_hot(cage, sv);
            ip++;
            CH_TC_DISPATCH();
        }
        case CH_PIC_PROTO_LEAF_CONST:
            regs[dst] = ch_unpack_sv_hot(cage, slot);
            ip++;
            CH_TC_DISPATCH();
        case CH_PIC_PROTO_LEAF_SET_IMM: {
            if (__builtin_expect((oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            const uint32_t immSv = CH_SV_UNDEFINED + ((slot >> 16) << 3);
            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)(slot & 0xffffu) * 4u, &immSv, 4);
            regs[dst] = CH_ETAG_UNDEFINED;
            ip++;
            CH_TC_DISPATCH();
        }
        case CH_PIC_PROTO_LEAF_PROP_LEN: {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_OBJECT && sv != 0u, 1)) {
                ChCellHeader ah;
                memcpy(&ah, cage + sv, sizeof(ah));
                if (__builtin_expect(ah.kind == CH_CELL_ARRAY, 1)) {
                    regs[dst] = ch_f64_to_u64_nonan((double)ah.extra);
                    ip++;
                    CH_TC_DISPATCH();
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_PROP_ELEM: {
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_OBJECT && sv != 0u, 1)) {
                const uint64_t idxVal = (C_OF(w) >= 1u) ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                uint64_t out;
                if (__builtin_expect(ch_get_elem_sv_array_fast(cage, CH_PTAG_OBJECT | (uint64_t)sv, idxVal, &out), 1)) {
                    regs[dst] = out;
                    ip++;
                    CH_TC_DISPATCH();
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_FN: {
            ChFuncMeta *cfm = &vm->funcs[slot];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            fp = (ChCallFrame *)((uintptr_t)cfm | (uintptr_t)1u);
            CH_TC_TAIL(ch_tc_call_leaf_method);
        }
        case CH_PIC_PROTO_LEAF_SET_ARG0: {
            if (__builtin_expect((oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            const uint64_t av = (C_OF(w) >= 1u) ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
            uint32_t nsv;
            if (__builtin_expect(ch_interp_pack_sv_noalloc(av, &nsv) &&
                                 !((oc.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
                                   ch_sv_is_barrier_ptr(vm->barrierLimit, nsv)), 1)) {
                memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &nsv, 4);
                regs[dst] = CH_ETAG_UNDEFINED;
                ip++;
                CH_TC_DISPATCH();
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_INC_PROP: {
            if (__builtin_expect((oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                const int32_t nv = ((int32_t)sv >> 3) + 1;
                if (__builtin_expect(((int32_t)((uint32_t)nv << 3) >> 3) == nv, 1)) {
                    const uint32_t nsv = ((uint32_t)nv << 3) | CH_STAG_SMI;
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &nsv, 4);
                    regs[dst] = ch_f64_to_u64_nonan((double)nv);
                    ip++;
                    CH_TC_DISPATCH();
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_BITOP_GLOB: {
            if (__builtin_expect((oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            const uint32_t pSlot = slot >> 20;
            const ChFuncMeta *cfm = &vm->funcs[slot & 0xfffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t sv, gSv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_SMI &&
                                 ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                            &cfm->ics[cfm->code[4] >> 16], &gSv) &&
                                 (gSv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                const int32_t li = (int32_t)sv >> 3;
                const int32_t gi = (int32_t)gSv >> 3;
                const int32_t res = (cfm->leafAux != 0u) ? (li & gi) : (li | gi);
                if (__builtin_expect(((int32_t)((uint32_t)res << 3) >> 3) == res, 1)) {
                    const uint32_t nsv = ((uint32_t)res << 3) | CH_STAG_SMI;
                    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, &nsv, 4);
                    regs[dst] = CH_ETAG_UNDEFINED;
                    ip++;
                    CH_TC_DISPATCH();
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_MASK_OR_EQ: {
            const uint32_t pSlot = slot >> 20;
            const ChFuncMeta *cfm = &vm->funcs[slot & 0xfffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t sv, g1Sv, g2Sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_SMI &&
                                 ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                            &cfm->ics[cfm->code[4] >> 16], &g1Sv) &&
                                 (g1Sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                if ((((int32_t)sv >> 3) & ((int32_t)g1Sv >> 3)) != 0) {
                    regs[dst] = CH_ETAG_TRUE;
                    ip++;
                    CH_TC_DISPATCH();
                }
                if (__builtin_expect(ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                                &cfm->ics[cfm->code[12] >> 16], &g2Sv) &&
                                     (g2Sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                    regs[dst] = (sv == g2Sv) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
                    ip++;
                    CH_TC_DISPATCH();
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_SET_GLOB: {
            if (__builtin_expect((oc.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            const uint32_t pSlot = slot >> 20;
            const ChFuncMeta *cfm = &vm->funcs[slot & 0xfffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t gSv;
            if (__builtin_expect(ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                            &cfm->ics[cfm->code[2] >> 16], &gSv) &&
                                 gSv != CH_SV_EMPTY && (gSv & CH_STAG_MASK) != CH_STAG_BOXED_DOUBLE &&
                                 !((oc.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
                                   ch_sv_is_barrier_ptr(vm->barrierLimit, gSv)), 1)) {
                memcpy(cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, &gSv, 4);
                regs[dst] = CH_ETAG_UNDEFINED;
                ip++;
                CH_TC_DISPATCH();
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_TERNARY: {
            const ChFuncMeta *cfm = &vm->funcs[slot & 0x1ffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t svCond, gSv;
            memcpy(&svCond, cage + off + sizeof(ChObjectCell) + (size_t)(slot >> 27) * 4u, 4);
            if (__builtin_expect((svCond & CH_STAG_MASK) == CH_STAG_SMI &&
                                 ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                            &cfm->ics[cfm->code[4] >> 16], &gSv) &&
                                 (gSv & CH_STAG_MASK) == CH_STAG_OBJECT && gSv != 0u, 1)) {
                ChCellHeader gh;
                memcpy(&gh, cage + gSv, sizeof(gh));
                const ChPicEntry *ge = &cfm->ics[cfm->code[6] >> 16].entries[0];
                if (__builtin_expect(gh.kind == CH_CELL_OBJECT && ge->shapeId == gh.extra &&
                                     (ge->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
                    uint32_t svGp;
                    memcpy(&svGp, cage + gSv + sizeof(ChObjectCell) + (size_t)ge->slot * 4u, 4);
                    if (__builtin_expect((svGp & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                        const int takeTrue = (svCond == svGp) ^ (int)cfm->leafAux;
                        const uint32_t resSlot = takeTrue ? ((slot >> 22) & 31u) : ((slot >> 17) & 31u);
                        uint32_t svRes;
                        memcpy(&svRes, cage + off + sizeof(ChObjectCell) + (size_t)resSlot * 4u, 4);
                        regs[dst] = ch_unpack_sv_hot(cage, svRes);
                        ip++;
                        CH_TC_DISPATCH();
                    }
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_CMP_GLOB_PROP: {
            const uint32_t pSlot = slot >> 20;
            const ChFuncMeta *cfm = &vm->funcs[slot & 0xfffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t svCond, gSv;
            memcpy(&svCond, cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, 4);
            if (__builtin_expect((svCond & CH_STAG_MASK) == CH_STAG_SMI &&
                                 ch_tc_get_global_sv_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv,
                                                            &cfm->ics[cfm->code[4] >> 16], &gSv) &&
                                 (gSv & CH_STAG_MASK) == CH_STAG_OBJECT && gSv != 0u, 1)) {
                ChCellHeader gh;
                memcpy(&gh, cage + gSv, sizeof(gh));
                const ChPicEntry *ge = &cfm->ics[cfm->code[6] >> 16].entries[0];
                if (__builtin_expect(gh.kind == CH_CELL_OBJECT && ge->shapeId == gh.extra &&
                                     (ge->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
                    uint32_t svGp;
                    memcpy(&svGp, cage + gSv + sizeof(ChObjectCell) + (size_t)ge->slot * 4u, 4);
                    if (__builtin_expect((svGp & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
                        const int cond = (svCond == svGp) ^ (int)(cfm->leafAux & 1u);
                        regs[dst] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
                        ip++;
                        CH_TC_DISPATCH();
                    }
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_LEAF_DELEGATE: {
            const uint32_t pSlot = slot >> 20;
            const ChFuncMeta *cfm = &vm->funcs[slot & 0xfffffu];
            if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u || cfm->ics == NULL, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            uint32_t svInner;
            memcpy(&svInner, cage + off + sizeof(ChObjectCell) + (size_t)pSlot * 4u, 4);
            if (__builtin_expect((svInner & CH_STAG_MASK) == CH_STAG_OBJECT && svInner != 0u, 1)) {
                ChObjectCell ioc;
                memcpy(&ioc, cage + svInner, sizeof(ioc));
                if (__builtin_expect(ioc.header.kind == CH_CELL_OBJECT, 1)) {
                    const int isArg1 = (cfm->leafKind == CH_LEAF_THIS_DELEGATE_1);
                    const uint32_t innerIcIdx = isArg1 ? (cfm->code[5] >> 16) : (cfm->code[4] >> 16);
                    const ChPicEntry *ie = &cfm->ics[innerIcIdx].entries[0];
                    uint64_t iek;
                    memcpy(&iek, ie, 8);
                    const uint64_t iWantKey = (uint64_t)ioc.header.extra | ((uint64_t)ioc.proto << 32);
                    const uint32_t ike = ie->kindEpoch;
                    if (__builtin_expect(iek == iWantKey && (ike >> 8) == vm->picEpoch, 1)) {
                        const uint32_t ikind = ike & 0xffu;
                        const uint32_t islot = ie->slot;
                        if (ikind == CH_PIC_PROTO_LEAF_PROP_LEN) {
                            uint32_t svArr;
                            memcpy(&svArr, cage + svInner + sizeof(ChObjectCell) + (size_t)islot * 4u, 4);
                            if (__builtin_expect((svArr & CH_STAG_MASK) == CH_STAG_OBJECT && svArr != 0u, 1)) {
                                ChCellHeader ah;
                                memcpy(&ah, cage + svArr, sizeof(ah));
                                if (__builtin_expect(ah.kind == CH_CELL_ARRAY, 1)) {
                                    regs[dst] = ch_f64_to_u64_nonan((double)ah.extra);
                                    ip++;
                                    CH_TC_DISPATCH();
                                }
                            }
                        } else if (ikind == CH_PIC_PROTO_LEAF_PROP_ELEM) {
                            uint32_t svArr;
                            memcpy(&svArr, cage + svInner + sizeof(ChObjectCell) + (size_t)islot * 4u, 4);
                            if (__builtin_expect((svArr & CH_STAG_MASK) == CH_STAG_OBJECT && svArr != 0u, 1)) {
                                const uint64_t idxVal = (isArg1 && C_OF(w) >= 1u)
                                    ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                                uint64_t out;
                                if (__builtin_expect(ch_get_elem_sv_array_fast(cage, CH_PTAG_OBJECT | (uint64_t)svArr, idxVal, &out), 1)) {
                                    regs[dst] = out;
                                    ip++;
                                    CH_TC_DISPATCH();
                                }
                            }
                        } else if (ikind == CH_PIC_PROTO_LEAF_PROP) {
                            uint32_t svRes;
                            memcpy(&svRes, cage + svInner + sizeof(ChObjectCell) + (size_t)islot * 4u, 4);
                            regs[dst] = ch_unpack_sv_hot(cage, svRes);
                            ip++;
                            CH_TC_DISPATCH();
                        } else if (ikind == CH_PIC_PROTO_LEAF_CONST) {
                            regs[dst] = ch_unpack_sv_hot(cage, islot);
                            ip++;
                            CH_TC_DISPATCH();
                        }
                    }
                }
            }
            CH_TC_TAIL(ch_tc_call_method_slow);
        }
        case CH_PIC_PROTO_METHOD:
            fp = (ChCallFrame *)(uintptr_t)slot;
            CH_TC_TAIL(ch_tc_push_method_cl);
        case CH_PIC_PROTO_INLINE:
        case CH_PIC_PROTO_DEEP_INLINE:
        case CH_PIC_PROTO_OVERFLOW:
            CH_TC_TAIL(ch_tc_call_method_general);
        default:
            CH_TC_TAIL(ch_tc_call_method_slow);
    }
}

/* Monomorphic direct leaf getter (`return this.x`) without the 15-way switch in ch_tc_x_call_method_leaf. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_leaf_prop(CH_TC_PARAMS) {
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u || ics == NULL, 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    const uint64_t thisVal = regs[B_OF(w)];
    CH_TC_OBJECT_OFF(off, thisVal, CH_TC_TAIL(ch_tc_call_method_slow))
    const ChPicEntry *const e = &ics[ip[0] >> 16].entries[0];
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(!((oc.header.kind == CH_CELL_OBJECT) & (e->shapeId == oc.header.extra) &
                           (e->aux == oc.proto) &
                           (e->kindEpoch == ((vm->picEpoch << 8) | CH_PIC_PROTO_LEAF_PROP))), 0)) {
        CH_TC_TAIL(ch_tc_x_call_method_leaf);
    }
    uint32_t sv;
    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
    CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 1);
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

#undef CH_TC_PUSH_CLOSURE_FAST
#undef CH_TC_PUSH_CLOSURE_OFF_FAST
#undef CH_TC_PUSH_CLOSURE_OFF_FAST_EX
#undef CH_TC_PUSH_CLOSURE_OFF_FAST_NOLEAF

/* Shared inline executor for a resolved ChCtorPlanEntry: allocates a fresh CH_CELL_OBJECT with
 * its final shape already stamped and fills 1..6 inline slots with atomic nursery rollback. */
static inline __attribute__((always_inline)) int ch_tc_exec_ctor_plan_inline(
    ChVmState *vm,
    uint8_t *cage,
    const ChCtorPlanEntry *plan,
    uint32_t protoOff,
    uint32_t cap,
    const uint64_t *argSrc,
    uint32_t argc,
    uint64_t *outObj
) {
    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
    const uint32_t savedNursery = vm->nurseryPtr;
    if (__builtin_expect(savedNursery + objSize > vm->nurseryEnd, 0)) return 0;
    vm->nurseryPtr = savedNursery + objSize;
    uint8_t *const objDst = cage + savedNursery;
    uint8_t *const slots = objDst + sizeof(ChObjectCell);
    const uint32_t count = plan->count;
    if (!plan->contiguous) {
        const uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
        if (__builtin_expect(cap == 8u, 1)) {
            memcpy(slots, &undef2, 8);
            memcpy(slots + 8u, &undef2, 8);
            memcpy(slots + 16u, &undef2, 8);
            memcpy(slots + 24u, &undef2, 8);
        } else {
            for (uint32_t i = 0; i < cap; i += 2u) {
                memcpy(slots + (size_t)i * 4u, &undef2, 8);
            }
        }
    }
    for (uint32_t k = 0u; k < count; k++) {
        const uint8_t sk = plan->srcKind[k];
        uint32_t sv;
        if (__builtin_expect(sk <= 1u, 1)) {
            const uint32_t pIdx = (uint32_t)(uint16_t)plan->srcVal[k];
            uint64_t val = (pIdx < argc) ? argSrc[pIdx] : CH_ETAG_UNDEFINED;
            if (sk == 1u) {
                if (ch_is_number(val)) {
                    const double d = ch_u64_to_f64(val);
                    if (d == 0.0 || d != d) val = 0u; /* +0.0 bits for the falsy +0, -0, and NaN */
                } else if (val == CH_ETAG_UNDEFINED || val == CH_ETAG_NULL || val == CH_ETAG_FALSE) {
                    val = 0u;
                } else if (val != CH_ETAG_TRUE && !ch_is_object(val) && !ch_is_closure(val)) {
                    vm->nurseryPtr = savedNursery;
                    return 0;
                }
            }
            if (__builtin_expect(!ch_tc_pack_sv_owned_inline(vm, cage, val, &sv), 0)) {
                vm->nurseryPtr = savedNursery;
                return 0;
            }
        } else if (sk == 2u) {
            sv = ((uint32_t)(int32_t)plan->srcVal[k] << 3) | CH_STAG_SMI;
        } else {
            sv = CH_SV_UNDEFINED + ((uint32_t)(uint16_t)plan->srcVal[k] << 3);
        }
        memcpy(slots + (size_t)plan->slots[k] * 4u, &sv, 4);
    }
    if (plan->contiguous) {
        const uint32_t uSv = CH_SV_UNDEFINED;
        for (uint32_t i = count; i < cap; i++) {
            memcpy(slots + (size_t)i * 4u, &uSv, 4);
        }
    }
    ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, plan->finalShape }, 0, protoOff };
    memcpy(objDst, &oc, sizeof(oc));
    *outObj = CH_PTAG_OBJECT | (uint64_t)savedNursery;
    return 1;
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_construct_leaf_miss(CH_TC_PARAMS) {
    const ChFuncMeta *cfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    const uint8_t calleeReg = B_OF(w);
    const uint32_t clOff = ch_as_ptr(regs[calleeReg]);
    uint32_t protoOff;
    memcpy(&protoOff, cage + clOff + offsetof(ChClosureCell, env), 4);
    const uint32_t fnId = (uint32_t)(cfm - vm->funcs);
    const uint32_t cap = ch_ctor_inline_cap(vm, cfm, clOff);
    const ChCtorPlanEntry *plan = ch_interp_build_ctor_plan(vm, cage, cfm, fnId, protoOff, cap);
    if (__builtin_expect(plan != NULL, 1)) {
        uint64_t outObj;
        if (__builtin_expect(ch_tc_exec_ctor_plan_inline(vm, cage, plan, protoOff, cap,
                                                         &regs[(uint8_t)(calleeReg + 1u)], C_OF(w), &outObj), 1)) {
            regs[A_OF(w)] = outObj;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_construct_slow);
}

/* Zero-frame constructor leaf execution for plain base constructors that assign 1..6 own
 * properties (`this.p = arg / (arg?arg:0) / int / imm`) and return `this`. Uses cached
 * ChCtorPlanEntry + atomic nursery watermark rollback on any miss or overflow.
 * Tail-called from ch_tc_construct with cfm packed in the `fp` parameter slot. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_leaf(CH_TC_PARAMS) {
    const ChFuncMeta *cfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    if (__builtin_expect(fp + 1 >= vm->frameEnd || (vm->allocFlags != 0u && vm->barrierLimit > 8u), 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    const uint8_t calleeReg = B_OF(w);
    const uint32_t clOff = ch_as_ptr(regs[calleeReg]);
    uint32_t protoOff;
    memcpy(&protoOff, cage + clOff + offsetof(ChClosureCell, env), 4);
    const uint32_t fnId = (uint32_t)(cfm - vm->funcs);
    const uint32_t cap = cfm->ctorInlineCap; /* 0 before the first `new`: no plan has it */
    const uint32_t cidx = ((protoOff >> 3) ^ fnId) & (CH_CTOR_PLAN_CACHE_SIZE - 1u);
    const ChCtorPlanEntry *plan = &vm->ctorPlanCache[cidx];
    if (__builtin_expect(plan->fnId != fnId || plan->protoOff != protoOff ||
                         plan->epoch != vm->picEpoch || plan->cap != cap, 0)) {
        fp = (ChCallFrame *)cfm;
        CH_TC_TAIL(ch_tc_construct_leaf_miss);
    }
    uint64_t outObj;
    if (__builtin_expect(ch_tc_exec_ctor_plan_inline(vm, cage, plan, protoOff, cap,
                                                     &regs[(uint8_t)(calleeReg + 1u)], C_OF(w), &outObj), 1)) {
        regs[A_OF(w)] = outObj;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_construct_slow);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_construct_apply_init_miss(CH_TC_PARAMS) {
    const ChFuncMeta *wfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    const uint8_t dst = A_OF(w);
    const uint8_t calleeReg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint32_t clOff = ch_as_ptr(regs[calleeReg]);
    uint32_t protoOff;
    memcpy(&protoOff, cage + clOff + offsetof(ChClosureCell, env), 4);
    const uint32_t wFnId = (uint32_t)(wfm - vm->funcs);
    const uint32_t initIc = (uint32_t)(wfm->leafAux & 0xfu);
    const uint32_t applyIc = (uint32_t)(wfm->leafAux >> 4);
    uint32_t initClOff = 0u, initFnId = 0u;
    if (__builtin_expect(!ch_aot_lookup_ctor_init_wrapper(vm, cage, vm->picEpoch, protoOff,
                                                          wFnId, wfm, initIc, applyIc,
                                                          &initClOff, &initFnId), 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    ChFuncMeta *initFm = &vm->funcs[initFnId];
    if (__builtin_expect((((uint64_t)(initFm->pad1 ^ (uint16_t)vm->padFast)) |
                          (uintptr_t)initFm->aotFn) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    const uint32_t cap = ch_ctor_inline_cap(vm, wfm, clOff);
    const uint8_t ilk = initFm->leafKind;
    if (ilk == CH_LEAF_CTOR_SET_PROPS || ilk == CH_LEAF_THIS_SET_PROP_ARG0 || ilk == CH_LEAF_THIS_SET_PROP_IMM) {
        const ChCtorPlanEntry *plan = ch_interp_build_ctor_plan(vm, cage, initFm, initFnId, protoOff, cap);
        if (__builtin_expect(plan != NULL, 1)) {
            uint64_t outObj;
            if (__builtin_expect(ch_tc_exec_ctor_plan_inline(vm, cage, plan, protoOff, cap,
                                                             &regs[(uint8_t)(calleeReg + 1u)], argc, &outObj), 1)) {
                regs[dst] = outObj;
                CH_TC_DISPATCH();
            }
        }
    }
    CH_TC_TAIL(ch_tc_construct_slow);
}

/* Forwarding `function() { [return] this.<init>.apply(this, arguments); }` constructor bypass:
 * resolves `<init>` via vm->ctorInitCache and either executes a CH_LEAF_CTOR_SET_PROPS initializer
 * in zero frames via vm->ctorPlanCache or pushes a single construct frame directly for a
 * CH_LEAF_CTOR_INIT_VOID initializer (skipping the wrapper frame and Function.prototype.apply). */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_construct_apply_init(CH_TC_PARAMS) {
    const ChFuncMeta *wfm = (const ChFuncMeta *)fp;
    fp = vm->fp;
    if (__builtin_expect(fp + 1 >= vm->frameEnd || (vm->allocFlags != 0u && vm->barrierLimit > 8u), 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t calleeReg = B_OF(w);
    const uint8_t argc = C_OF(w);
    const uint64_t callee = regs[calleeReg];
    const uint32_t clOff = ch_as_ptr(callee);
    uint32_t protoOff;
    memcpy(&protoOff, cage + clOff + offsetof(ChClosureCell, env), 4);
    const uint32_t wFnId = (uint32_t)(wfm - vm->funcs);
    const uint32_t epoch = vm->picEpoch;
    const uint32_t icidx = ((protoOff >> 3) ^ wFnId) & (CH_CTOR_INIT_CACHE_SIZE - 1u);
    const ChCtorInitCacheEntry *ce = &vm->ctorInitCache[icidx];
    if (__builtin_expect(ce->protoOff != protoOff || ce->wFnId != wFnId ||
                         ce->epoch != epoch || ce->padFast != vm->padFast, 0)) {
        fp = (ChCallFrame *)wfm;
        CH_TC_TAIL(ch_tc_construct_apply_init_miss);
    }
    const uint32_t initClOff = ce->initClOff;
    uint32_t iclPad;
    memcpy(&iclPad, cage + initClOff + offsetof(ChClosureCell, pad), 4);
    if (__builtin_expect(iclPad != 0u, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    const uint32_t initFnId = ce->initFnId;
    ChFuncMeta *initFm = &vm->funcs[initFnId];
    if (__builtin_expect((((uint64_t)(initFm->pad1 ^ (uint16_t)vm->padFast)) |
                          (uintptr_t)initFm->aotFn) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    const uint32_t cap = wfm->ctorInlineCap;
    if (__builtin_expect(cap == 0u, 0)) {
        /* The first `new`. */
        fp = (ChCallFrame *)wfm;
        CH_TC_TAIL(ch_tc_construct_apply_init_miss);
    }
    const uint8_t ilk = initFm->leafKind;
    if (__builtin_expect(ilk == CH_LEAF_CTOR_SET_PROPS ||
                         ilk == CH_LEAF_THIS_SET_PROP_ARG0 ||
                         ilk == CH_LEAF_THIS_SET_PROP_IMM, 1)) {
        const uint32_t cidx = ((protoOff >> 3) ^ initFnId) & (CH_CTOR_PLAN_CACHE_SIZE - 1u);
        const ChCtorPlanEntry *plan = &vm->ctorPlanCache[cidx];
        if (__builtin_expect(plan->fnId != initFnId || plan->protoOff != protoOff ||
                             plan->epoch != epoch || plan->cap != cap, 0)) {
            fp = (ChCallFrame *)wfm;
            CH_TC_TAIL(ch_tc_construct_apply_init_miss);
        }
        uint64_t outObj;
        if (__builtin_expect(ch_tc_exec_ctor_plan_inline(vm, cage, plan, protoOff, cap,
                                                         &regs[(uint8_t)(calleeReg + 1u)], argc, &outObj), 1)) {
            regs[dst] = outObj;
            CH_TC_DISPATCH();
        }
        CH_TC_TAIL(ch_tc_construct_slow);
    }
    if (__builtin_expect(ilk == CH_LEAF_CTOR_INIT_VOID, 1)) {
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        const uint32_t calleeRegs = initFm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd, 0)) {
            CH_TC_TAIL(ch_tc_construct_slow);
        }
        const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
        const uint32_t objOff = vm->nurseryPtr;
        if (__builtin_expect(objOff + objSize > vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_construct_slow);
        }
        vm->nurseryPtr = objOff + objSize;
        uint8_t *objDst = cage + objOff;
        ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, protoOff };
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
                memcpy(slots + (size_t)i * 4u, &undef2, 8);
            }
        }
        const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
        const uint64_t *argSrc = &regs[(uint8_t)(calleeReg + 1u)];
        ch_tc_init_call_regs(newRegs, argSrc, copyCount, calleeRegs);
        nxt->savedIp = ip;
        nxt->savedIcs = ics;
        nxt->regs = newRegs;
        nxt->argPtr = argSrc;
        nxt->thisVal = CH_PTAG_OBJECT | (uint64_t)objOff;
        nxt->newTarget = callee;
        ch_frame_store_ids(nxt, initFnId, initClOff);
        ch_frame_store_argc_dst(nxt, argc, dst);
        fp = nxt;
        vm->fp = fp;
        fm = initFm;
        ip = initFm->code;
        regs = newRegs;
        ics = initFm->ics;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_construct_slow);
}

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
    CH_TC_HANDLE_STATUS(chamois_construct_value(vm, fp, fm->numRegs, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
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
    if (__builtin_expect(cfm->leafKind == CH_LEAF_CTOR_APPLY_INIT, 0)) {
        CH_MUSTTAIL return ch_tc_construct_apply_init(vm, (ChCallFrame *)cfm, fm, ip, regs, ics, cage, tbl, w);
    }
    if (__builtin_expect(cfm->leafKind == CH_LEAF_CTOR_SET_PROPS ||
                         cfm->leafKind == CH_LEAF_THIS_SET_PROP_ARG0 ||
                         cfm->leafKind == CH_LEAF_THIS_SET_PROP_IMM, 0)) {
        CH_MUSTTAIL return ch_tc_construct_leaf(vm, (ChCallFrame *)cfm, fm, ip, regs, ics, cage, tbl, w);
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
        const uint32_t cap = cfm->ctorInlineCap;
        const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
        const uint32_t objOff = vm->nurseryPtr;
        /* The slow path computes the capacity for the first `new`. */
        if (__builtin_expect(cap == 0u || objOff + objSize > vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_construct_slow);
        }
        vm->nurseryPtr = objOff + objSize;
        uint8_t *objDst = cage + objOff;
        ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, cl.env };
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
    nxt->savedIcs = ics;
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
    regs[A_OF(w)] = ch_tc_typeof_inline(vm, cage, regs[B_OF(w)]);
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_ret_construct_err(CH_TC_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.derivedCtorReturn(vm, retVal));
    cage = vm->cageBase;
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_ret_construct(CH_TC_PARAMS) {
    uint64_t retVal = regs[A_OF(w)];
    if (ch_is_object(fp->newTarget)) CH_TC_TAIL(ch_tc_ret_gen);
    if (!ch_is_object(retVal) && !ch_is_closure(retVal)) {
        if (__builtin_expect(!ch_is_object(fp->thisVal), 0)) {
            CH_TC_TAIL(ch_tc_ret_construct_err);
        }
        retVal = fp->thisVal;
    }
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = retVal;
    CH_TC_DISPATCH();
}

/* ch_tc_microtask_next leaves a queue with this head position to ch_tc_microtask_next_slow, which
 * must then move the queue to the start of the buffer. Else the two call each other forever. */
#define CH_MICROTASK_COMPACT_HEAD 255u

/* The function of a microtask that the interpreter can run now in a frame with its registers at `base`,
 * or NULL: the C loop (chamois_drain_c_microtasks) then does the microtask. */
static inline __attribute__((always_inline)) ChFuncMeta *ch_tc_microtask_target(ChVmState *vm, const uint64_t *base, uint64_t callback, uint32_t argc) {
    if (__builtin_expect(!ch_is_closure(callback) || ch_as_ptr(callback) == 0u, 0)) return NULL;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + ch_as_ptr(callback), sizeof(hdr));
    const uint32_t fnId = hdr.extra;
    if (__builtin_expect(hdr.kind != CH_CELL_CLOSURE ||
            ((hdr.flags & CH_FLAG_CLASS_CTOR) | (fnId & CH_UNMAT_FN_BIT)) != 0u ||
            fnId >= vm->numFuncs, 0)) {
        return NULL;
    }
    ChFuncMeta *cfm = &vm->funcs[fnId];
    if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) != 0u, 0)) return NULL;
    if (__builtin_expect(argc > cfm->numRegs || base + cfm->numRegs > vm->regEnd, 0)) return NULL;
    return cfm;
}

/* When the first microtask is a reaction with a handler that the interpreter can run now, turns it into
 * a call of the handler, and keeps the derived promise for ch_tc_reaction_finish. */
// @ref LLP 0007#promise-jobs -- check all conditions of ch_tc_microtask_next first: nobody else knows this entry
static int ch_tc_reaction_begin(ChVmState *vm, const uint64_t *base) {
    ChMicrotaskEntry *e = &vm->microtasks[vm->microtaskHead];
    uint64_t handler, child;
    if ((e->pad & CH_MICROTASK_FLAG_REACTION) == 0u || !ch_interp_reaction_parts(vm, e, &handler, &child) ||
        ch_tc_microtask_target(vm, base, handler, 1u) == NULL) {
        return 0;
    }
    vm->microtaskReactionRoots[0] = child;
    e->callback = handler;
    e->swallowJSException = CH_MICROTASK_CUR_REACTION;
    e->pad = 0u;
    return 1;
}

/* Settles the derived promise of the reaction that ran. 0 = Swift must do it (CH_DISPATCH_MICROTASK_REST). */
static CH_NOINLINE int ch_tc_reaction_finish(ChVmState *vm, uint32_t state, uint64_t result) {
    if (__builtin_expect(ch_interp_settle_promise(vm, vm->microtaskReactionRoots[0], state, result), 1)) return 1;
    vm->microtaskReactionRoots[1] = result;
    vm->microtaskDrainPad = state;
    return 0;
}

/* The end of a handler (ch_tc_ret with CH_MICROTASK_CUR_REACTION). */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_reaction_ret(CH_TC_PARAMS) {
    if (__builtin_expect(!ch_tc_reaction_finish(vm, 1u, regs[A_OF(w)]), 0)) return CH_DISPATCH_MICROTASK_REST;
    CH_TC_TAIL(ch_tc_microtask_next);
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
        if ((headEntry.pad & CH_MICROTASK_PROMISE_JOB) != 0u && !ch_tc_reaction_begin(vm, fp->regs)) {
            if (!ch_interp_promise_job_no_call(vm, &headEntry)) {
                return CH_DISPATCH_OK;
            }
            ch_interp_microtask_pop(vm);
            vm->microtaskDrainCount++;
            continue;
        }
        if (vm->microtaskHead >= CH_MICROTASK_COMPACT_HEAD) {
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
    if (__builtin_expect((entry.pad & CH_MICROTASK_PROMISE_JOB) != 0u || vm->microtaskHead >= CH_MICROTASK_COMPACT_HEAD, 0)) {
        CH_TC_TAIL(ch_tc_microtask_next_slow);
    }
    const uint32_t argc = (entry.arg0 == CH_ETAG_EMPTY)
        ? 0u
        : (((entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u) ? 2u : 1u);
    uint64_t *base = fp->regs;
    ChFuncMeta *cfm = ch_tc_microtask_target(vm, base, entry.callback, argc);
    if (__builtin_expect(cfm == NULL, 0)) {
        return CH_DISPATCH_OK;
    }
    cage = vm->cageBase;
    const uint32_t clOff = ch_as_ptr(entry.callback);
    const uint32_t fnId = (uint32_t)(cfm - vm->funcs);
    const uint32_t numRegs = cfm->numRegs;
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
    fp->pad = 0u;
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
        if (__builtin_expect(vm->microtaskCurSwallow == CH_MICROTASK_CUR_REACTION, 0)) {
            CH_TC_TAIL(ch_tc_reaction_ret);
        }
        CH_TC_TAIL(ch_tc_microtask_next);
    }
    if (__builtin_expect((fp->newTarget & CH_CONSTRUCT_FRAME_BIT) != 0, 0)) {
        CH_TC_TAIL(ch_tc_ret_construct);
    }
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = retVal;
    CH_TC_DISPATCH();
}

/* ENTER_TRY in a frame that runs raw code after its function became warm (see ch_ip_in_code):
 * catchPc is an index in the code of the function, so Swift finds it from the raw code. */
static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_enter_try_raw(CH_TC_PARAMS) {
    ChTryHandler *h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];
    h->excReg = A_OF(w);
    h->catchPc = vm->ops.rawCodePc(vm, fp->fnId, ip) + (uint32_t)(int32_t)SBX_OF(w);
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_enter_try(CH_TC_PARAMS) {
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        if (__builtin_expect(!ch_ip_in_code(fm, ip), 0)) {
            CH_TC_TAIL(ch_tc_enter_try_raw);
        }
        ChTryHandler *h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];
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

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_leave_try_jmp(CH_TC_PARAMS) {
    if (fp->tryDepth > 0) {
        fp->tryDepth--;
    }
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_JMP, 0)) {
        const ChTcHandler *_t = (const ChTcHandler *)tbl;
        CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS);
    }
    CH_TC_TAIL(ch_tc_jmp);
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
    if (CH_KEEPS_OLD(w)) {
        uint64_t old = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(ch_slow_to_numeric(vm, v, &old));
        CH_TC_RELOAD_SLOW();
        regs[B_OF(w)] = old;
        v = old;
    }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        if (ch_is_cell(v) && ch_bigint_op_fast(vm, CH_OP_INC_REG, v, CH_ETAG_UNDEFINED, &out)) {
            regs[a] = out;
            CH_TC_DISPATCH();
        }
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
    if (CH_KEEPS_OLD(w)) {
        uint64_t old = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(ch_slow_to_numeric(vm, v, &old));
        CH_TC_RELOAD_SLOW();
        regs[B_OF(w)] = old;
        v = old;
    }
    if (__builtin_expect(ch_may_be_bigint(v), 0)) {
        uint64_t out = CH_ETAG_UNDEFINED;
        if (ch_is_cell(v) && ch_bigint_op_fast(vm, CH_OP_DEC_REG, v, CH_ETAG_UNDEFINED, &out)) {
            regs[a] = out;
            CH_TC_DISPATCH();
        }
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
    const int r2 = ch_instanceof_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)]);
    if (r2 >= 0) {
        regs[A_OF(w)] = r2 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        CH_TC_DISPATCH();
    }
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

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_super_init(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    CH_TC_DISPATCH();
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

/* ---- Lazy non-escaping `arguments` superinstructions ---- */

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_load_lazy_args(CH_TC_PARAMS) {
    if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u ||
            fp->argPtr == NULL || fp->argPtr == regs, 0)) {
        CH_TC_TAIL(ch_tc_load_arguments);
    }
    regs[A_OF(w)] = CH_ETAG_EMPTY;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_length_args(CH_TC_PARAMS) {
    if (__builtin_expect(regs[B_OF(w)] != CH_ETAG_EMPTY, 0)) {
        CH_TC_TAIL(ch_tc_get_length);
    }
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)fp->argc);
    CH_TC_DISPATCH();
}

static CH_NOINLINE CH_COLD CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_args_slow(CH_TC_PARAMS) {
    if (regs[B_OF(w)] != CH_ETAG_EMPTY) CH_TC_TAIL(ch_tc_get_elem);
    uint64_t argsObj = CH_ETAG_UNDEFINED;
    if (!ch_interp_new_arguments(vm, fp, &argsObj)) {
        ch_sync_before_slow(vm, fp, ip);
        CH_TC_HANDLE_STATUS(vm->ops.newArguments(vm, fp, 0xFFFFu, &argsObj));
        CH_TC_RELOAD_SLOW();
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    CH_TC_HANDLE_STATUS(vm->ops.getElem(vm, argsObj, regs[C_OF(w)], &out));
    CH_TC_RELOAD_SLOW();
    regs[A_OF(w)] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_args(CH_TC_PARAMS) {
    if (__builtin_expect(regs[B_OF(w)] != CH_ETAG_EMPTY, 0)) {
        CH_TC_TAIL(ch_tc_get_elem);
    }
    const uint64_t kv = regs[C_OF(w)];
    uint32_t idx;
    if (__builtin_expect(ch_is_number(kv) && ch_interp_array_index(ch_u64_to_f64(kv), &idx) && idx < fp->argc, 1)) {
        regs[A_OF(w)] = fp->argPtr[idx];
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_x_get_elem_args_slow);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_call_apply_lazy_args_slow(CH_TC_PARAMS) {
    const uint8_t reg = B_OF(w);
    if (regs[(uint8_t)(reg + 2u)] == CH_ETAG_EMPTY) {
        uint64_t argsObj = CH_ETAG_UNDEFINED;
        if (!ch_interp_new_arguments(vm, fp, &argsObj)) {
            ch_sync_before_slow(vm, fp, ip);
            CH_TC_HANDLE_STATUS(vm->ops.newArguments(vm, fp, 0xFFFFu, &argsObj));
            CH_TC_RELOAD_SLOW();
        }
        regs[(uint8_t)(reg + 2u)] = argsObj;
    }
    CH_TC_TAIL(ch_tc_call_method_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_apply_lazy_args(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || (vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    const uint8_t dst = A_OF(w);
    const uint8_t reg = B_OF(w);
    const uint64_t targetVal = regs[reg];
    if (__builtin_expect(!ch_is_closure(targetVal) || regs[(uint8_t)(reg + 2u)] != CH_ETAG_EMPTY, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    uint32_t fnOff;
    if (__builtin_expect(!ch_interp_get_builtin_method_off(vm, cage, vm->picEpoch, targetVal, &ics[ip[0] >> 16], &fnOff), 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + fnOff, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux != CH_NATIVE_FAST_FN_APPLY, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    const uint32_t clOff = ch_as_ptr(targetVal);
    if (__builtin_expect(clOff == 0u, 0)) CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    ChCellHeader chdr;
    memcpy(&chdr, cage + clOff, sizeof(chdr));
    const uint32_t calleeFnId = chdr.extra;
    if (__builtin_expect(((chdr.flags & CH_FLAG_CLASS_CTOR) | (calleeFnId & CH_UNMAT_FN_BIT)) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) |
                          (uintptr_t)cfm->aotFn |
                          (uint64_t)(cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR)) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    const uint32_t fwdArgc = fp->argc;
    const uint32_t calleeRegs = cfm->numRegs;
    ChCallFrame *nxt = fp + 1;
    uint64_t *newRegs = regs + fm->numRegs;
    if (__builtin_expect(fwdArgc > calleeRegs || nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd, 0)) {
        CH_TC_TAIL(ch_tc_x_call_apply_lazy_args_slow);
    }
    const uint64_t *const argSrc = fp->argPtr;
    ch_tc_init_call_regs(newRegs, argSrc, fwdArgc, calleeRegs);
    nxt->savedIp = ip + 1;
    nxt->savedIcs = ics;
    nxt->regs = newRegs;
    nxt->argPtr = argSrc;
    nxt->thisVal = regs[(uint8_t)(reg + 1u)];
    nxt->newTarget = CH_ETAG_UNDEFINED;
    ch_frame_store_ids(nxt, calleeFnId, clOff);
    ch_frame_store_argc_dst(nxt, fwdArgc, dst);
    fp = nxt;
    vm->fp = fp;
    fm = cfm;
    ip = cfm->code;
    regs = newRegs;
    ics = cfm->ics;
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
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_##NAME##_str(CH_TC_PARAMS) { \
    /* Both operands are strings and not the same cell: compare the contents, then take the jump \
     * here, so that the pair costs one dispatch (not CANON, its slow path, and the jump). */ \
    const int eq = ch_str_eq_fast(cage, regs[B_OF(w)], regs[C_OF(w)]); \
    const int cond = eq != (NEGATE); \
    regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (cond == (JUMP_WHEN)) { \
        const int16_t off = SBX_OF(ip[0]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) CH_TC_DISPATCH(); \
        ip += off; \
    } \
    ip++; \
    CH_TC_DISPATCH(); \
} \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_##NAME(CH_TC_PARAMS) { \
    const uint64_t a = regs[B_OF(w)]; \
    const uint64_t b = regs[C_OF(w)]; \
    int eq; \
    if (ch_is_number(a) && ch_is_number(b)) { \
        eq = (ch_u64_to_f64(a) == ch_u64_to_f64(b)); \
    } else if (a == b) { \
        eq = 1; \
    } else if (ch_is_string(a) && ch_is_string(b)) { \
        CH_TC_TAIL(ch_tc_x_##NAME##_str); \
    } else if (__builtin_expect(ch_is_cell(a) && ch_is_cell(b), 0)) { \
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
    chamois_interp_classify_leaf(fm);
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
    const uint32_t kr = A_OF(w), w2 = ip[0], w3 = ip[1];
    /* The operand is null or undefined (see the fusion rule), and the other operand of the comparison is `xr`. */
    regs[kr] = B_OF(w) == 0u ? CH_ETAG_UNDEFINED : CH_ETAG_NULL;
    const uint32_t b2 = B_OF(w2);
    const uint64_t xv = regs[b2 == kr ? C_OF(w2) : b2];
    const int isNullish = ((xv - CH_ETAG_UNDEFINED) & ~(CH_ETAG_NULL - CH_ETAG_UNDEFINED)) == 0u;
    const int cond = isNullish ^ (OP_OF(w2) == CH_OP_NEQ);
    regs[A_OF(w2)] = CH_ETAG_FALSE + (uint64_t)cond;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        ip += off + 2;
        CH_TC_DISPATCH_OWN();
    }
    ip += 2;
    CH_TC_DISPATCH_OWN();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_load_cell(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
        const uint32_t cellOff = sv ^ CH_STAG_CELL;
        uint32_t csv;
        memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(csv != CH_SV_EMPTY, 1)) {
            const uint32_t w2 = ip[0];
            if (__builtin_expect(A_OF(w) != A_OF(w2), 0)) regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
            CH_TC_SET_UPVAL_SV_DISPATCH(A_OF(w2), csv, 1);
        }
        regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
        CH_TC_DISPATCH();
    }
    CH_TC_SET_UPVAL_SV_DISPATCH(A_OF(w), sv, 0);
}

/* Cold tail-callee for ch_tc_x_upval[_cell]_strict_jmp when both operands are equal-length/first-byte
 * strings or BigInt cells, keeping the hot handlers 100% leaf / spill-free. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_upval_strict_jmp_slow(CH_TC_PARAMS) {
    const uint32_t w2 = ip[0];
    const uint32_t w3 = ip[1];
    const uint64_t lb = regs[B_OF(w2)];
    const uint64_t rb = regs[C_OF(w2)];
    int eq = 0;
    if (ch_is_string(lb) && ch_is_string(rb)) eq = ch_str_eq_fast(cage, lb, rb);
    else if (ch_is_cell(lb) && ch_is_cell(rb)) eq = ch_bigint_eq_fast(cage, lb, rb);
    const int cond = eq ^ (OP_OF(w2) == CH_OP_STRICT_NEQ);
    regs[A_OF(w2)] = CH_ETAG_FALSE + (uint64_t)cond;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        ip += off + 2;
        CH_TC_DISPATCH_OWN();
    }
    ip += 2;
    CH_TC_DISPATCH_OWN();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_strict_jmp(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    const uint64_t kv = ch_unpack_sv_hot(cage, sv);
    regs[A_OF(w)] = kv;
    const uint32_t w2 = ip[0];
    const uint32_t w3 = ip[1];
    const uint32_t xr = (B_OF(w2) == A_OF(w)) ? C_OF(w2) : B_OF(w2);
    const uint64_t xv = regs[xr];
    int eq;
    if (__builtin_expect(kv >= CH_FIRST_TAG_BITS, 1)) {
        if (xv == kv) {
            eq = 1;
        } else if (ch_tc_strings_differ(cage, xv, kv)) {
            eq = 0;
        } else if (__builtin_expect((ch_is_string(xv) && ch_is_string(kv)) ||
                                    (ch_is_cell(xv) && ch_is_cell(kv) && ch_as_ptr(kv) != 0u &&
                                     cage[ch_as_ptr(kv)] == CH_CELL_BIGINT), 0)) {
            CH_TC_TAIL(ch_tc_x_upval_strict_jmp_slow);
        } else {
            eq = 0;
        }
    } else {
        eq = ch_is_number(xv) && (ch_u64_to_f64(xv) == ch_u64_to_f64(kv));
    }
    const int cond = eq ^ (OP_OF(w2) == CH_OP_STRICT_NEQ);
    regs[A_OF(w2)] = CH_ETAG_FALSE + (uint64_t)cond;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        ip += off + 2;
        CH_TC_DISPATCH_OWN();
    }
    ip += 2;
    CH_TC_DISPATCH_OWN();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_cell_strict_jmp(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CELL, 0)) CH_TC_TAIL(ch_tc_x_upval_load_cell);
    const uint32_t cellOff = sv ^ CH_STAG_CELL;
    uint32_t csv;
    memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect(csv == CH_SV_EMPTY, 0)) {
        regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
        CH_TC_DISPATCH();
    }
    const uint32_t wlc = ip[0];
    const uint64_t kv = ch_unpack_sv_hot(cage, csv);
    if (A_OF(w) != A_OF(wlc)) regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
    regs[A_OF(wlc)] = kv;
    const uint32_t w2 = ip[1];
    const uint32_t w3 = ip[2];
    const uint32_t xr = (B_OF(w2) == A_OF(wlc)) ? C_OF(w2) : B_OF(w2);
    const uint64_t xv = regs[xr];
    int eq;
    if (__builtin_expect(kv >= CH_FIRST_TAG_BITS, 1)) {
        if (xv == kv) {
            eq = 1;
        } else if (ch_tc_strings_differ(cage, xv, kv)) {
            eq = 0;
        } else if (__builtin_expect((ch_is_string(xv) && ch_is_string(kv)) ||
                                    (ch_is_cell(xv) && ch_is_cell(kv) && ch_as_ptr(kv) != 0u &&
                                     cage[ch_as_ptr(kv)] == CH_CELL_BIGINT), 0)) {
            ip++;
            CH_TC_TAIL(ch_tc_x_upval_strict_jmp_slow);
        } else {
            eq = 0;
        }
    } else {
        eq = ch_is_number(xv) && (ch_u64_to_f64(xv) == ch_u64_to_f64(kv));
    }
    const int cond = eq ^ (OP_OF(w2) == CH_OP_STRICT_NEQ);
    regs[A_OF(w2)] = CH_ETAG_FALSE + (uint64_t)cond;
    if (cond == (OP_OF(w3) == CH_OP_JMP_TRUE)) {
        const int16_t off = SBX_OF(w3);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip += off + 3;
        CH_TC_DISPATCH_OWN();
    }
    ip += 3;
    CH_TC_DISPATCH_OWN();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_get_elem(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
        const uint64_t key = CH_PTAG_CELL | (uint64_t)(sv ^ CH_STAG_CELL);
        const uint32_t w2 = ip[0];
        uint64_t hitVal;
        regs[A_OF(w)] = key;
        if (__builtin_expect(ch_interp_byval_get_fast(vm, cage, regs[B_OF(w2)], key, 1, &hitVal), 1)) {
            regs[A_OF(w2)] = hitVal;
            ip++;
        }
        CH_TC_DISPATCH();
    }
    CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 0);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_upval_set_elem(CH_TC_PARAMS) {
    uint32_t sv;
    memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
        const uint64_t key = CH_PTAG_CELL | (uint64_t)(sv ^ CH_STAG_CELL);
        const uint32_t w2 = ip[0];
        regs[A_OF(w)] = key;
        if (__builtin_expect(ch_interp_byval_set_fast(vm, cage, regs[A_OF(w2)], key, 1, regs[C_OF(w2)]), 1)) ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_SET_SV_DISPATCH(A_OF(w), sv, 0);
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
        ChCellHeader bhdr = { CH_CELL_BOXED_DOUBLE, vm->allocFlags, 0, 0 };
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

/* The value of the captured variable `i` when it is in a cell and initialized. */
#define CH_TC_UPVAL_SV(i) ({ uint32_t _u; memcpy(&_u, upvals + (size_t)(i) * 4u, 4); _u; })

/* The start of a step function: the jump on the state, and then the code that restores registers. An
 * instruction that this handler does not know, and each special case, runs in its canonical handler. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_step_resume(CH_TC_PARAMS) {
    const uint8_t *const upvals = cage + fp->closure + sizeof(ChClosureCell);
    const uint32_t stateCell = CH_TC_UPVAL_SV(B_OF(w));
    uint32_t state;
    if (__builtin_expect((stateCell & CH_STAG_MASK) != CH_STAG_CELL, 0)) CH_TC_TAIL(ch_tc_x_upval_load_cell);
    memcpy(&state, cage + (stateCell & ~7u) + offsetof(ChUpvalCell, slot), 4);
    if (__builtin_expect((state & CH_STAG_MASK) != CH_STAG_SMI, 0)) CH_TC_TAIL(ch_tc_x_upval_load_cell);
    const int32_t n = (int32_t)state >> 3;
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)n);
    /* ip: LOAD_CELL; SWITCH_INT; the first case; the offset for all other values; the offsets of the cases. */
    const uint32_t range = BX_OF(ip[1]), k = (uint32_t)n - ip[2];
    ip += 4u + range + (int32_t)(k < range ? ip[4u + k] : ip[3]);
    for (;;) {
        w = *ip++;
        const uint32_t op = OP_OF(w);
        if (op == CH_XOP_UPVAL_LOAD_CELL) {
            const uint32_t cell = CH_TC_UPVAL_SV(B_OF(w));
            uint32_t sv = CH_SV_EMPTY;
            if (__builtin_expect((cell & CH_STAG_MASK) == CH_STAG_CELL, 1)) memcpy(&sv, cage + (cell & ~7u) + offsetof(ChUpvalCell, slot), 4);
            if (__builtin_expect(sv == CH_SV_EMPTY, 0)) CH_TC_TAIL(ch_tc_x_upval_load_cell);
            regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)(cell & ~7u);
            regs[A_OF(ip[0])] = ch_unpack_sv_hot(cage, sv);
            ip++;
        } else if (op == CH_OP_JMP) {
            /* All jumps of this code go forward, so they use no fuel. */
            ip += SBX_OF(w);
            w = *ip++;
            if (OP_OF(w) == CH_OP_JMP_FALSE && regs[A_OF(w)] == 0u) { /* the command 0 */
                ip += SBX_OF(w);
                w = *ip++;
            }
            break;
        } else if (op == CH_OP_GET_UPVAL) {
            regs[A_OF(w)] = ch_unpack_sv(cage, CH_TC_UPVAL_SV(B_OF(w)));
        } else if (op == CH_OP_ENTER_TRY && fp->tryDepth < CH_MAX_TRY_DEPTH && ch_ip_in_code(fm, ip)) {
            ChTryHandler *const h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];
            h->excReg = A_OF(w);
            h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(w));
        } else {
            break;
        }
    }
    const ChTcHandler next = ((const ChTcHandler *)tbl)[OP_OF(w)];
    CH_MUSTTAIL return next(CH_TC_ARGS);
}

/* The end of a step: stores the registers that the next step needs, and returns. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_step_save(CH_TC_PARAMS) {
    const uint8_t *const upvals = cage + fp->closure + sizeof(ChClosureCell);
    w = (w & ~0xffu) | CH_OP_GET_UPVAL;
    for (;;) {
        const uint32_t op = OP_OF(w);
        if (op == CH_OP_GET_UPVAL) {
            const uint32_t ws = ip[0], cell = CH_TC_UPVAL_SV(B_OF(w));
            const uint32_t cellOff = cell & ~7u;
            const uint64_t val = regs[B_OF(ws)];
            uint32_t sv;
            /* A STORE_CELL with C != 0 checks that the variable is initialized. */
            if (__builtin_expect((cell & CH_STAG_MASK) != CH_STAG_CELL || C_OF(ws) != 0u, 0)) break;
            const uint32_t savedNursery = vm->nurseryPtr;
            if (__builtin_expect(!ch_interp_pack_sv_noalloc(val, &sv), 0)) {
                if (__builtin_expect(!ch_is_number(val) || vm->gcStress != 0u || vm->nurseryEnd - savedNursery < 16u || savedNursery > vm->nurseryEnd, 0)) break;
                const ChCellHeader box = { CH_CELL_BOXED_DOUBLE, vm->allocFlags, 0, 0 };
                memcpy(cage + savedNursery, &box, sizeof(box));
                memcpy(cage + savedNursery + 8u, &val, sizeof(val));
                sv = savedNursery | CH_STAG_BOXED_DOUBLE;
            }
            const uint8_t flags = cage[cellOff + offsetof(ChCellHeader, flags)];
            if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
                if (__builtin_expect(vm->remBuf == NULL || vm->remCount >= vm->remCap, 0)) break;
                cage[cellOff + offsetof(ChCellHeader, flags)] = (uint8_t)(flags | CH_FLAG_REMEMBERED);
                vm->remBuf[vm->remCount++] = cellOff;
            }
            if (sv == (savedNursery | CH_STAG_BOXED_DOUBLE)) vm->nurseryPtr = savedNursery + 16u;
            memcpy(cage + cellOff + offsetof(ChUpvalCell, slot), &sv, 4);
            ip++;
        } else if (op == CH_OP_LOAD_INT) {
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)SBX_OF(w));
        } else if (op == CH_OP_LOAD_IMM) {
            regs[A_OF(w)] = ch_interp_imm_value(B_OF(w));
        } else {
            break; /* RET */
        }
        w = *ip++;
    }
    const ChTcHandler next = ((const ChTcHandler *)tbl)[OP_OF(w)];
    CH_MUSTTAIL return next(CH_TC_ARGS);
}
#undef CH_TC_UPVAL_SV

/* `return { value, done }` of a generator step. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_step_result(CH_TC_PARAMS) {
    if (!ch_interp_step_value(fp, regs, w, ip)) {
        /* The object of ch_tc_x_new_object_props, which has the shape of all { value, done } objects. */
        const uint32_t cap = B_OF(w) == 0u ? 4u : 2u, sz = (uint32_t)sizeof(ChObjectCell) + cap * 4u;
        const uint32_t off = vm->nurseryPtr;
        const uint64_t done = regs[B_OF(ip[2])];
        if (__builtin_expect(B_OF(w) > 2u || vm->iterResultShape == 0u || vm->gcStress != 0u || (vm->allocFlags != 0u && vm->barrierLimit > 8u) ||
                             (done != CH_ETAG_FALSE && done != CH_ETAG_TRUE) || off + sz > vm->nurseryEnd, 0)) {
            CH_TC_TAIL(ch_tc_x_new_object_props);
        }
        struct { ChObjectCell cell; uint32_t slots[4]; } o = {
            { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, vm->iterResultShape }, 0, vm->objectProto },
            { 0u, done == CH_ETAG_TRUE ? CH_SV_TRUE : CH_SV_FALSE, CH_SV_UNDEFINED, CH_SV_UNDEFINED },
        };
        vm->nurseryPtr = off + sz;
        if (__builtin_expect(!ch_tc_pack_sv_owned_inline(vm, cage, regs[B_OF(ip[0])], &o.slots[0]), 0)) {
            vm->nurseryPtr = off;
            CH_TC_TAIL(ch_tc_x_new_object_props);
        }
        /* The value can have a cell of its own after the object, so the copy must not be longer than it. */
        if (cap == 4u) memcpy(cage + off, &o, sizeof(o));
        else memcpy(cage + off, &o, sizeof(ChObjectCell) + 8u);
        regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)off;
    }
    ip += 4;
    w = *ip++;
    if (OP_OF(w) == CH_OP_RET) CH_TC_TAIL(ch_tc_ret);
    ip += SBX_OF(w); /* the JMP to the code that saves the registers, always forward */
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

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_get_prop2_general(CH_TC_PARAMS) {
    const uint64_t obj1 = regs[B_OF(w)];
    if (__builtin_expect(ics != NULL && ch_is_object(obj1), 1)) {
        const uint32_t off1 = ch_as_ptr(obj1);
        if (__builtin_expect(off1 != 0u, 1)) {
            ChCellHeader h1;
            memcpy(&h1, cage + off1, sizeof(h1));
            if (__builtin_expect(h1.kind == CH_CELL_OBJECT, 1)) {
                const uint32_t sh1 = h1.extra;
                const ChPic4 *ic1 = &ics[ip[0] >> 16];
                const ChPicEntry *e1 = &ic1->entries[0];
                uint64_t v1;
                if (__builtin_expect(e1->shapeId == sh1 && (e1->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
                    uint32_t sv1;
                    memcpy(&sv1, cage + off1 + sizeof(ChObjectCell) + (size_t)e1->slot * 4u, 4);
                    v1 = ch_unpack_sv_hot(cage, sv1);
                } else if (__builtin_expect(!ch_pic_get_prop_own4(cage, obj1, ic1, &v1), 0)) {
                    CH_TC_TAIL(ch_tc_get_prop);
                }
                regs[A_OF(w)] = v1;
                const uint32_t w2 = ip[1];
                if (__builtin_expect(OP_OF(w2) == CH_XOP_GET_PROP_PROTO, 0)) {
                    w = w2;
                    ip += 2;
                    CH_TC_TAIL(ch_tc_x_get_prop_proto);
                }
                if (__builtin_expect(OP_OF(w2) == CH_XOP_GET_PROP_MEGA, 0)) {
                    w = w2;
                    ip += 2;
                    CH_TC_TAIL(ch_tc_x_get_prop_mega);
                }
                const uint64_t obj2 = regs[B_OF(w2)];
                const ChPic4 *ic2 = &ics[ip[2] >> 16];
                uint64_t v2;
                if (obj2 == obj1) {
                    const ChPicEntry *e2 = &ic2->entries[0];
                    if (__builtin_expect(e2->shapeId == sh1 && (e2->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
                        uint32_t sv2;
                        memcpy(&sv2, cage + off1 + sizeof(ChObjectCell) + (size_t)e2->slot * 4u, 4);
                        regs[A_OF(w2)] = ch_unpack_sv_hot(cage, sv2);
                        ip += 3;
                        CH_TC_DISPATCH();
                    }
                }
                if (__builtin_expect(ch_pic_get_prop_own4(cage, obj2, ic2, &v2), 1)) {
                    regs[A_OF(w2)] = v2;
                    ip += 3;
                    CH_TC_DISPATCH();
                }
                ip++;
                CH_TC_DISPATCH();
            }
        }
    }
    CH_TC_TAIL(ch_tc_get_prop);
}

/* Two GET_PROP instructions that both hit the first entry of their cache. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop2(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL, 0)) CH_TC_TAIL(ch_tc_get_prop);
    const uint8_t *const slot1 = ch_tc_own_slot(cage, regs[B_OF(w)], &ics[ip[0] >> 16]);
    if (__builtin_expect(slot1 == NULL, 0)) CH_TC_TAIL(ch_tc_x_get_prop2_general);
    uint32_t sv1, sv2;
    memcpy(&sv1, slot1, 4);
    const uint32_t w2 = ip[1];
    if (__builtin_expect((sv1 & CH_STAG_MASK) == CH_STAG_OBJECT, 1)) {
        regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)sv1;
    } else {
        regs[A_OF(w)] = ch_unpack_sv_hot(cage, sv1);
    }
    const uint8_t *const slot2 = ch_tc_own_slot(cage, regs[B_OF(w2)], &ics[ip[2] >> 16]);
    if (__builtin_expect(slot2 == NULL, 0)) {
        /* GET_PROP, or the instruction that replaced it, does the second read. */
        ip++;
        CH_TC_DISPATCH();
    }
    memcpy(&sv2, slot2, 4);
    CH_TC_SET_SV_DISPATCH(A_OF(w2), sv2, 3);
}

#define CH_TC_FUSED_GET_PROP2_ARITH(NAME, OPER) \
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop2_##NAME(CH_TC_PARAMS) { \
    const uint64_t obj1 = regs[B_OF(w)]; \
    if (__builtin_expect(ics != NULL && ch_is_object(obj1), 1)) { \
        const uint32_t off1 = ch_as_ptr(obj1); \
        if (__builtin_expect(off1 != 0u, 1)) { \
            ChCellHeader h1; \
            memcpy(&h1, cage + off1, sizeof(h1)); \
            if (__builtin_expect(h1.kind == CH_CELL_OBJECT, 1)) { \
                const uint32_t sh1 = h1.extra; \
                const ChPic4 *ic1 = &ics[ip[0] >> 16]; \
                const ChPicEntry *e1 = &ic1->entries[0]; \
                uint64_t v1; \
                if (__builtin_expect(e1->shapeId == sh1 && (e1->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) { \
                    uint32_t sv1; \
                    memcpy(&sv1, cage + off1 + sizeof(ChObjectCell) + (size_t)e1->slot * 4u, 4); \
                    v1 = ch_unpack_sv_hot(cage, sv1); \
                } else if (__builtin_expect(!ch_pic_get_prop_own4(cage, obj1, ic1, &v1), 0)) { \
                    CH_TC_TAIL(ch_tc_get_prop); \
                } \
                regs[A_OF(w)] = v1; \
                const uint32_t w2 = ip[1]; \
                const uint64_t obj2 = regs[B_OF(w2)]; \
                const ChPic4 *ic2 = &ics[ip[2] >> 16]; \
                uint64_t v2; \
                if (obj2 == obj1) { \
                    const ChPicEntry *e2 = &ic2->entries[0]; \
                    if (__builtin_expect(e2->shapeId == sh1 && (e2->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) { \
                        uint32_t sv2; \
                        memcpy(&sv2, cage + off1 + sizeof(ChObjectCell) + (size_t)e2->slot * 4u, 4); \
                        v2 = ch_unpack_sv_hot(cage, sv2); \
                    } else if (__builtin_expect(!ch_pic_get_prop_own4(cage, obj2, ic2, &v2), 0)) { \
                        ip++; \
                        CH_TC_DISPATCH(); \
                    } \
                } else if (__builtin_expect(!ch_pic_get_prop_own4(cage, obj2, ic2, &v2), 0)) { \
                    ip++; \
                    CH_TC_DISPATCH(); \
                } \
                regs[A_OF(w2)] = v2; \
                if (__builtin_expect(ch_is_number(v1) && ch_is_number(v2), 1)) { \
                    regs[A_OF(ip[3])] = ch_box_arith_result(ch_u64_to_f64(v1) OPER ch_u64_to_f64(v2)); \
                    ip += 4; \
                    CH_TC_DISPATCH(); \
                } \
                ip += 3; \
                CH_TC_DISPATCH(); \
            } \
        } \
    } \
    CH_TC_TAIL(ch_tc_get_prop); \
}

CH_TC_FUSED_GET_PROP2_ARITH(add, +)
CH_TC_FUSED_GET_PROP2_ARITH(sub, -)
CH_TC_FUSED_GET_PROP2_ARITH(mul, *)
#undef CH_TC_FUSED_GET_PROP2_ARITH

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_mul(CH_TC_PARAMS) {
    uint64_t v1;
    if (__builtin_expect(ics != NULL && ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &v1), 1)) {
        regs[A_OF(w)] = v1;
        const uint32_t w2 = ip[1];
        const uint64_t lb = regs[B_OF(w2)];
        const uint64_t rb = regs[C_OF(w2)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w2)] = ch_box_arith_result(ch_u64_to_f64(lb) * ch_u64_to_f64(rb));
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_prop);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_add_str3(CH_TC_PARAMS) {
    const uint64_t a = regs[B_OF(w)];
    const uint64_t b = regs[C_OF(w)];
    if (__builtin_expect((ch_is_string(a) || ch_is_string(b)) &&
                         (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u &&
                         fp->tryDepth == 0u && fm->strPool != NULL, 1)) {
        const uint32_t wStr = ip[0];
        const uint32_t sIdx = BX_OF(wStr);
        if (__builtin_expect(sIdx < fm->numStrings, 1)) {
            const uint64_t c = fm->strPool[sIdx];
            if (__builtin_expect(c != 0u, 1)) {
                uint64_t out = CH_ETAG_UNDEFINED;
                if (__builtin_expect(ch_concat_str3_fast(vm, a, b, c, &out), 1)) {
                    regs[A_OF(wStr)] = c;
                    regs[A_OF(ip[1])] = out;
                    ip += 2;
                    CH_TC_DISPATCH();
                }
            }
        }
    }
    CH_TC_TAIL(ch_tc_add);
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
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_ki_shr(CH_TC_PARAMS) {
    const int32_t ki = (int32_t)SBX_OF(w);
    const uint8_t k1Dst = A_OF(w);
    regs[k1Dst] = ch_f64_to_u64_nonan((double)ki);
    const uint32_t w2 = ip[0];
    const uint64_t lb = regs[B_OF(w2)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        const int32_t s1 = ch_interp_to_i32(ch_u64_to_f64(lb)) >> ((uint32_t)ki & 31u);
        const uint8_t s1Dst = A_OF(w2);
        regs[s1Dst] = ch_f64_to_u64_nonan((double)s1);
        ip++;
        const uint32_t w3 = ip[0];
        if (OP_OF(w3) == CH_XOP_KI_SHR_ADD) {
            const uint8_t k2Dst = A_OF(w3);
            const uint32_t w4 = ip[1];
            const uint8_t x2Reg = B_OF(w4);
            const uint8_t s2Dst = A_OF(w4);
            const uint32_t w5 = ip[2];
            const uint8_t b5 = B_OF(w5);
            const uint8_t c5 = C_OF(w5);
            if (__builtin_expect(k2Dst != s1Dst && s2Dst != s1Dst && x2Reg != k1Dst && x2Reg != s1Dst &&
                                 ((b5 == s1Dst && c5 == s2Dst) || (b5 == s2Dst && c5 == s1Dst)), 1)) {
                const uint64_t lb2 = regs[x2Reg];
                if (__builtin_expect(ch_is_number(lb2), 1)) {
                    const int32_t k2 = (int32_t)SBX_OF(w3);
                    regs[k2Dst] = ch_f64_to_u64_nonan((double)k2);
                    const int32_t s2 = ch_interp_to_i32(ch_u64_to_f64(lb2)) >> ((uint32_t)k2 & 31u);
                    regs[s2Dst] = ch_f64_to_u64_nonan((double)s2);
                    const double dSum = (double)((int64_t)s1 + (int64_t)s2);
                    const uint8_t sumDst = A_OF(w5);
                    regs[sumDst] = ch_f64_to_u64_nonan(dSum);
                    ip += 3;
                    const uint32_t w6 = ip[0];
                    if (OP_OF(w6) == CH_XOP_MUL_ADD) {
                        const uint8_t mb = B_OF(w6);
                        const uint8_t mc = C_OF(w6);
                        const uint8_t mDst = A_OF(w6);
                        const uint32_t w7 = ip[1];
                        const uint8_t ab = B_OF(w7);
                        const uint8_t ac = C_OF(w7);
                        if (__builtin_expect(mb != sumDst && mc != sumDst && mDst != sumDst &&
                                             ((ab == sumDst && ac == mDst) || (ab == mDst && ac == sumDst)), 1)) {
                            const uint64_t ml = regs[mb];
                            const uint64_t mr = regs[mc];
                            if (__builtin_expect(ch_is_number(ml) && ch_is_number(mr), 1)) {
                                const double dProd = ch_u64_to_f64(ml) * ch_u64_to_f64(mr);
                                regs[mDst] = ch_box_arith_result(dProd);
                                regs[A_OF(w7)] = ch_box_arith_result(dSum + dProd);
                                ip += 2;
                            }
                        }
                    }
                    CH_TC_DISPATCH();
                }
            }
        }
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}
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

/* What a fused iterator step does after the step itself: `r` is 1 when the iterator is done, or 0 with
 * the value `v`. `how` is the CH_FOR_OF_* value for the next steps. The ENTER_TRY that follows the step in a
 * for-of loop runs here too. */
#define CH_TC_ITER_STEP_FINISH(r, v, how) do { \
    const uint32_t _op = OP_OF(w); \
    regs[A_OF(w)] = (how); \
    regs[A_OF(ip[0])] = (r) != 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (__builtin_expect(_op == CH_XOP_ITER_STEP_NOT, 0)) { \
        const uint32_t _wn = ip[2], _wj = ip[3]; \
        regs[A_OF(_wn)] = (r) != 0 ? CH_ETAG_FALSE : CH_ETAG_TRUE; \
        ip += 4; \
        if ((r) != 0) { \
            ip += SBX_OF(_wj); \
            CH_TC_DISPATCH(); \
        } \
    } else { \
        const uint32_t _wj = ip[2]; \
        ip += 3; \
        if ((r) != 0) { \
            ip += SBX_OF(_wj); \
            CH_TC_DISPATCH(); \
        } \
    } \
    if (_op != CH_XOP_ITER_STEP) { \
        const uint32_t _wi = ip[0], _k = B_OF(_wi); \
        regs[A_OF(_wi)] = _k == 1 ? CH_ETAG_NULL : _k == 2 ? CH_ETAG_FALSE : _k == 3 ? CH_ETAG_TRUE : _k == 4 ? CH_ETAG_EMPTY : CH_ETAG_UNDEFINED; \
        ip++; \
    } \
    regs[A_OF(ip[0])] = (v); \
    ip += 2; \
    const uint32_t _wt = ip[0]; \
    if (OP_OF(_wt) == CH_OP_ENTER_TRY && fp->tryDepth < CH_MAX_TRY_DEPTH && ch_ip_in_code(fm, ip)) { \
        ip++; \
        ChTryHandler *_h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++]; \
        _h->excReg = A_OF(_wt); \
        _h->catchPc = (uint32_t)((ip - fm->code) + SBX_OF(_wt)); \
    } \
    CH_TC_DISPATCH(); \
} while (0)

/* Runs the frame that ch_interp_gen_frame pushed. */
#define CH_TC_ENTER_FRAME() do { \
    fp = fp + 1; \
    vm->fp = fp; \
    fm = &vm->funcs[fp->fnId]; \
    ip = fm->code; \
    regs = fp->regs; \
    ics = fm->ics; \
    CH_TC_DISPATCH(); \
} while (0)

/* RET from a generator step (see ch_interp_gen_frame). */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_ret_gen(CH_TC_PARAMS) {
    uint64_t res = regs[A_OF(w)];
    const uint32_t mode = fp->pad;
    uint32_t ends = mode & CH_GEN_FRAME_DONE;
    if ((mode & CH_GEN_FRAME_HAS_VALUE) == 0u) ends = ch_interp_gen_result_done(vm, cage, res);
    ch_interp_gen_set_state(cage, fp->newTarget, ends != 0u ? 3u : 2u);
    const uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    if ((mode & CH_GEN_FRAME_VALUE) != 0u) {
        int done = ends != 0u;
        uint64_t v = res;
        if ((mode & CH_GEN_FRAME_HAS_VALUE) != 0u || ch_interp_gen_result_parts(vm, cage, res, &done, &v)) {
            w = ip[-1];
            CH_TC_ITER_STEP_FINISH(done, v, CH_FOR_OF_GEN);
        }
    }
    regs[dst] = (mode & CH_GEN_FRAME_DISCARD) != 0u ? CH_ETAG_UNDEFINED : res;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_iter_step_gen(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_gen_frame(vm, fp, regs + fm->numRegs, ip, ics, regs[B_OF(w) + 1u], 0u, CH_ETAG_UNDEFINED, A_OF(w), CH_GEN_FRAME_VALUE) == NULL, 0)) {
        CH_TC_TAIL(ch_tc_call);
    }
    CH_TC_ENTER_FRAME();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_iter_step_slow(CH_TC_PARAMS) {
    const uint32_t c = B_OF(w);
    uint64_t v;
    const int r = ch_interp_array_iter_step(vm, regs[c], regs[c + 1u], regs[c + 2u], &v);
    if (__builtin_expect(r < 0, 0)) CH_TC_TAIL(ch_tc_call);
    CH_TC_ITER_STEP_FINISH(r, v, CH_FOR_OF_NONE);
}

/* A step of the entries of a Map, or the end of the iteration of a Map. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_iter_step_entries(CH_TC_PARAMS) {
    uint64_t v;
    const int r = ch_interp_for_of_map_entries(vm, cage, regs[B_OF(w) + 1u], &v);
    if (__builtin_expect(r < 0, 0)) CH_TC_TAIL(ch_tc_x_iter_step_slow);
    CH_TC_ITER_STEP_FINISH(r, v, CH_FOR_OF_ENTRIES);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_iter_step_coll(CH_TC_PARAMS) {
    const uint32_t c = B_OF(w), kind = ch_interp_iter_step_kind(vm, cage, &regs[c]);
    uint64_t v;
    if (__builtin_expect(kind != CH_NATIVE_FAST_MAP_ITER_NEXT && kind != CH_NATIVE_FAST_SET_ITER_NEXT, 0)) {
        if (kind == CH_NATIVE_FAST_GEN_NEXT) CH_TC_TAIL(ch_tc_x_iter_step_gen);
        CH_TC_TAIL(ch_tc_x_iter_step_slow);
    }
    if (__builtin_expect(ch_interp_coll_values_step(vm, cage, regs[c + 1u], kind == CH_NATIVE_FAST_SET_ITER_NEXT, &v) != 0, 0)) {
        if (kind == CH_NATIVE_FAST_MAP_ITER_NEXT) CH_TC_TAIL(ch_tc_x_iter_step_entries);
        CH_TC_TAIL(ch_tc_x_iter_step_slow);
    }
    const uint64_t how = ch_interp_for_of_coll_kind(cage, regs[c + 1u], kind == CH_NATIVE_FAST_SET_ITER_NEXT);
    CH_TC_ITER_STEP_FINISH(0, v, how);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_iter_step(CH_TC_PARAMS) {
    const uint32_t c = B_OF(w);
    uint64_t v;
    if (__builtin_expect(ch_interp_iter_step_kind(vm, cage, &regs[c]) != CH_NATIVE_FAST_ARRAY_ITER_NEXT, 0)) CH_TC_TAIL(ch_tc_x_iter_step_coll);
    const int r = ch_interp_array_values_step(vm, cage, regs[c + 1u], &v);
    if (__builtin_expect(r < 0, 0)) CH_TC_TAIL(ch_tc_x_iter_step_slow);
    CH_TC_ITER_STEP_FINISH(r, v, CH_FOR_OF_ARRAY);
}
#undef CH_TC_ITER_STEP_FINISH

/* The end of the body of a for-of loop (see CH_XOP_FOR_OF_NEXT): the next step in one handler. */
#define CH_TC_FOR_OF_FINISH(v) do { \
    const uint32_t _e = B_OF(w), _x = C_OF(w); \
    ip += SBX_OF(ip[0]) + 11 + (_x != _e); \
    regs[_e] = (v); \
    regs[_x] = (v); \
    CH_TC_DISPATCH(); \
} while (0)

/* `r` = the result of a step: goes on with the general path (-1), after the loop (1), or with the body (0). */
#define CH_TC_FOR_OF_STEP(r, v) do { \
    const int _r = (r); \
    if (__builtin_expect(_r != 0, 0)) { \
        if (_r < 0) CH_TC_TAIL(ch_tc_x_leave_try_jmp); \
        fp->tryDepth--; \
        ip += 1 + SBX_OF(ip[0]); \
        ip += 7 + SBX_OF(ip[6]); \
        CH_TC_DISPATCH(); \
    } \
    CH_TC_FOR_OF_FINISH(v); \
} while (0)

/* The step of a generator. It is not in the `try` block of the loop: the ENTER_TRY after the step
 * (CH_TC_ITER_STEP_FINISH) runs again. The frame returns to the CALL of the step at the start of the loop, so
 * that stack traces have the line of the loop. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_for_of_next_gen(CH_TC_PARAMS) {
    const uint32_t *const step = ip + CH_FOR_OF_STEP_END + SBX_OF(ip[0]);
    if (__builtin_expect(ch_interp_gen_frame(vm, fp, regs + fm->numRegs, step, ics, regs[A_OF(w)], 0u, CH_ETAG_UNDEFINED, A_OF(step[-1]), CH_GEN_FRAME_VALUE) == NULL, 0)) {
        CH_TC_TAIL(ch_tc_x_leave_try_jmp);
    }
    fp->tryDepth--;
    CH_TC_ENTER_FRAME();
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_for_of_next_entries(CH_TC_PARAMS) {
    uint64_t v;
    if (__builtin_expect(regs[B_OF(w) - 1u] != CH_FOR_OF_ENTRIES || (vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_x_leave_try_jmp);
    }
    CH_TC_FOR_OF_STEP(ch_interp_for_of_map_entries(vm, cage, regs[A_OF(w)], &v), v);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_for_of_next_coll(CH_TC_PARAMS) {
    const uint64_t how = regs[B_OF(w) - 1u];
    uint64_t v;
    if (__builtin_expect((how != CH_FOR_OF_COLL_KEYS && how != CH_FOR_OF_COLL_VALUES) || (vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) {
        if (how == CH_FOR_OF_GEN) CH_TC_TAIL(ch_tc_x_for_of_next_gen);
        CH_TC_TAIL(ch_tc_x_for_of_next_entries);
    }
    CH_TC_FOR_OF_STEP(ch_interp_for_of_coll(vm, cage, regs[A_OF(w)], how, &v), v);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_for_of_next(CH_TC_PARAMS) {
    uint64_t v;
    if (__builtin_expect(regs[B_OF(w) - 1u] != CH_FOR_OF_ARRAY || (vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) {
        CH_TC_TAIL(ch_tc_x_for_of_next_coll);
    }
    CH_TC_FOR_OF_STEP(ch_interp_for_of_array(vm, cage, regs[A_OF(w)], &v), v);
}
#undef CH_TC_FOR_OF_STEP
#undef CH_TC_FOR_OF_FINISH

/* The start of a for-of loop, with its first step, for a plain array. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_for_of_start(CH_TC_PARAMS) {
    const uint32_t *const body = ch_interp_for_of_start(vm, fp, fm, ics, regs, w, ip);
    if (__builtin_expect(body == NULL, 0)) CH_TC_TAIL(ch_tc_x_call_builtin);
    ip = body;
    CH_TC_DISPATCH();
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
        const uint32_t opu = OP_OF(wu);
        if (opu == CH_OP_SET_CL_UPVAL && A_OF(wu) == a) {
            uint32_t sv;
            if (__builtin_expect(!ch_interp_pack_sv_noalloc(regs[C_OF(wu)], &sv), 0)) break;
            memcpy(upvals + (size_t)B_OF(wu) * 4u, &sv, 4);
            ip++;
        } else if (opu == CH_OP_GET_UPVAL && A_OF(wu) != a && fp->closure != 0u &&
                   OP_OF(ip[1]) == CH_OP_SET_CL_UPVAL && A_OF(ip[1]) == a && C_OF(ip[1]) == A_OF(wu)) {
            uint32_t sv;
            memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(wu) * 4u, 4);
            const uint32_t tag = sv & CH_STAG_MASK;
            uint64_t uval;
            if (tag == CH_STAG_CELL) {
                uval = CH_PTAG_CELL | (uint64_t)(sv & ~7u);
            } else if (tag == CH_STAG_OBJECT) {
                uval = CH_PTAG_OBJECT | (uint64_t)sv;
            } else if (tag == CH_STAG_SMI) {
                uval = ch_f64_to_u64_nonan((double)(((int32_t)sv) >> 3));
            } else if (tag == CH_STAG_CLOSURE) {
                uval = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
            } else {
                break;
            }
            regs[A_OF(wu)] = uval;
            memcpy(upvals + (size_t)B_OF(ip[1]) * 4u, &sv, 4);
            ip += 2;
        } else {
            break;
        }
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

/* `typeof` of a value, with the most frequent types first. */
static inline __attribute__((always_inline)) uint64_t ch_tc_typeof_hot(const ChVmState *vm, const uint8_t *cage, uint64_t v) {
    if (ch_is_object(v)) {
        const uint32_t off = ch_as_ptr(v);
        if (__builtin_expect((off != 0u) & (off != vm->functionProto) & (vm->allFunctionProtoCount == 0u), 1)) {
            const uint32_t kind = cage[off + offsetof(ChCellHeader, kind)];
            if (__builtin_expect((kind == CH_CELL_OBJECT) | (kind == CH_CELL_ARRAY), 1)) return vm->typeofObject;
        }
    } else if (ch_is_string(v)) {
        return vm->typeofString;
    } else if (ch_is_closure(v)) {
        return vm->typeofFunction;
    } else if (v == CH_ETAG_UNDEFINED) {
        return vm->typeofUndefined;
    } else if (ch_is_number(v)) {
        return vm->typeofNumber;
    }
    return ch_tc_typeof_inline(vm, cage, v);
}

/* 1 when the `typeof` string `t` is equal to the string constant `k`, 0 when it is not, and -1 when a
 * comparison of all bytes is necessary. The names "object", "string", "number", "symbol", and
 * "bigint" have equal lengths, so this function also compares the first bytes. */
static inline __attribute__((always_inline)) int ch_tc_typeof_name_is(const uint8_t *cage, uint64_t t, uint64_t k) {
    if (t == k) return 1;
    if (__builtin_expect(!ch_is_string(k), 0)) return 0;
    const uint32_t tp = ch_as_ptr(t), kp = ch_as_ptr(k);
    if (__builtin_expect(tp == 0u || kp == 0u, 0)) return 0;
    ChCellHeader th, kh;
    memcpy(&th, cage + tp, sizeof(th));
    memcpy(&kh, cage + kp, sizeof(kh));
    if (th.extra != kh.extra) return 0;
    if (__builtin_expect(th.kind != CH_CELL_STRING_INLINE || kh.kind != CH_CELL_STRING_INLINE, 0)) return -1;
    uint32_t tb, kb;
    memcpy(&tb, cage + tp + sizeof(ChCellHeader), 4);
    memcpy(&kb, cage + kp + sizeof(ChCellHeader), 4);
    return tb != kb && kh.extra >= 4u ? 0 : -1;
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_typeof_is(CH_TC_PARAMS) {
    const uint64_t t = ch_tc_typeof_hot(vm, cage, regs[B_OF(w)]);
    regs[A_OF(w)] = t;
    const uint32_t w2 = ip[0];
    const uint32_t idx = BX_OF(w2);
    if (__builtin_expect(fm->strPool == NULL || idx >= fm->numStrings, 0)) CH_TC_DISPATCH();
    const uint64_t k = fm->strPool[idx];
    if (__builtin_expect(k == 0u, 0)) CH_TC_DISPATCH();
    regs[A_OF(w2)] = k;
    const int eq = ch_tc_typeof_name_is(cage, t, k);
    if (__builtin_expect(eq < 0, 0)) CH_TC_TAIL(ch_tc_x_typeof_is_slow);
    const uint32_t w3 = ip[1];
    const int cond = eq ^ (OP_OF(w3) != CH_OP_STRICT_EQ);
    regs[A_OF(w3)] = CH_ETAG_FALSE + (uint64_t)cond;
    if (OP_OF(w) == CH_XOP_TYPEOF_IS) {
        ip += 2;
        CH_TC_DISPATCH_OWN();
    }
    const uint32_t w4 = ip[2];
    if ((OP_OF(w4) == CH_OP_JMP_TRUE) == cond) {
        const int16_t off = SBX_OF(w4);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip += off + 3;
        CH_TC_DISPATCH_OWN();
    }
    ip += 3;
    CH_TC_DISPATCH_OWN();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_set_prop_run(CH_TC_PARAMS) {
    const uint32_t objReg = A_OF(ip[0]);
    const uint64_t objVal = regs[objReg];
    if (__builtin_expect(!ch_is_object(objVal), 0)) goto L_canonical;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) goto L_canonical;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0, 0)) goto L_canonical;
    const uint32_t addCap = ((hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) != 0 ||
                             off == vm->globalObj || off == vm->arrayProto) ? 0u : (uint32_t)hdr.aux;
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
                const uint32_t dOff = vm->nurseryPtr;
                if (v >= CH_FIRST_TAG_BITS || (ptrNeedsBarrier && dOff < vm->barrierLimit) || vm->gcStress != 0) break;
                if (__builtin_expect(dOff + 16u > vm->nurseryEnd, 0)) break;
                vm->nurseryPtr = dOff + 16u;
                ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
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

#define CH_TC_INC_LOOP_UPVAL(NAME, CMP) \
CH_TC_INC_LOOP_BEGIN(NAME) \
    const uint32_t h0 = hp[0]; \
    const uint32_t h1 = hp[1]; \
    const uint32_t clOff = fp->closure; \
    if (__builtin_expect(clOff == 0u, 0)) { ip = hp; CH_TC_DISPATCH(); } \
    uint32_t uvSv; \
    memcpy(&uvSv, cage + clOff + sizeof(ChClosureCell) + (size_t)B_OF(h0) * 4u, 4); \
    if (__builtin_expect((uvSv & CH_STAG_MASK) != CH_STAG_CELL, 0)) { ip = hp; CH_TC_DISPATCH(); } \
    const uint32_t cellOff = uvSv & ~7u; \
    regs[A_OF(h0)] = CH_PTAG_CELL | (uint64_t)cellOff; \
    uint32_t csv; \
    memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4); \
    double upD; \
    if (__builtin_expect((csv & CH_STAG_MASK) == CH_STAG_SMI, 1)) { \
        upD = (double)((int32_t)csv >> 3); \
        regs[A_OF(h1)] = ch_f64_to_u64_nonan(upD); \
    } else { \
        if (__builtin_expect(csv == CH_SV_EMPTY, 0)) { ip = hp + 1; CH_TC_DISPATCH(); } \
        const uint64_t upVal = ch_unpack_sv_hot(cage, csv); \
        regs[A_OF(h1)] = upVal; \
        if (__builtin_expect(!ch_is_number(upVal), 0)) { ip = hp + 2; CH_TC_DISPATCH(); } \
        upD = ch_u64_to_f64(upVal); \
    } \
CH_TC_INC_LOOP_END(CMP, 2, 1, upD)

CH_TC_INC_LOOP_KI(inc_loop_ki_lt, <)
CH_TC_INC_LOOP_KI(inc_loop_ki_le, <=)
CH_TC_INC_LOOP_KC(inc_loop_kc_lt, <)
CH_TC_INC_LOOP_KC(inc_loop_kc_le, <=)
CH_TC_INC_LOOP_R(inc_loop_r_lt, <)
CH_TC_INC_LOOP_R(inc_loop_r_le, <=)
CH_TC_INC_LOOP_LEN(inc_loop_len_lt, <)
CH_TC_INC_LOOP_LEN(inc_loop_len_le, <=)
CH_TC_INC_LOOP_UPVAL(inc_loop_upval_lt, <)
CH_TC_INC_LOOP_UPVAL(inc_loop_upval_le, <=)
#undef CH_TC_INC_LOOP_UPVAL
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

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_inc_get_elem_add(CH_TC_PARAMS) {
    uint64_t cachedArrVal = 0u;
    const uint8_t *cachedDoubles = NULL;
    uint32_t cachedBound = 0u;
    uint8_t prevDst = 255u;
    double prevD = 0.0;
    for (;;) {
        const uint8_t ir = A_OF(w);
        const uint64_t iv = regs[ir];
        if (__builtin_expect(!ch_is_number(iv), 0)) CH_TC_TAIL(ch_tc_inc_reg);
        const double nv = ch_u64_to_f64(iv) + 1.0;
        regs[ir] = ch_f64_to_u64_nonan(nv);
        uint32_t idx;
        double hitD;
        uint64_t hitVal;
        int hitIsNum = 1;
        const uint32_t w2 = ip[0];
        if (__builtin_expect(!ch_interp_array_index(nv, &idx), 0)) CH_TC_DISPATCH();
        const uint64_t arrVal = regs[B_OF(w2)];
        if (cachedDoubles != NULL && arrVal == cachedArrVal && __builtin_expect(idx < cachedBound, 1)) {
            memcpy(&hitD, cachedDoubles + (size_t)idx * 8u, 8u);
            hitVal = ch_f64_to_u64(hitD);
        } else {
            int ok = 0;
            if (__builtin_expect(ch_is_object(arrVal), 1)) {
                const uint32_t off = ch_as_ptr(arrVal);
                if (__builtin_expect(off != 0u, 1)) {
                    ChCellHeader hdr;
                    memcpy(&hdr, cage + off, sizeof(hdr));
                    if (__builtin_expect(hdr.kind == CH_CELL_ARRAY && idx < hdr.extra, 1)) {
                        uint32_t stOff;
                        memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4u);
                        if (__builtin_expect(stOff != 0u, 1)) {
                            if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
                                uint32_t dlen;
                                memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4u);
                                const uint32_t bound = (hdr.extra < dlen) ? hdr.extra : dlen;
                                if (__builtin_expect(idx < bound, 1)) {
                                    cachedArrVal = arrVal;
                                    cachedDoubles = cage + stOff + sizeof(ChDoubleArrayCell);
                                    cachedBound = bound;
                                    memcpy(&hitD, cachedDoubles + (size_t)idx * 8u, 8u);
                                    hitVal = ch_f64_to_u64(hitD);
                                    ok = 1;
                                }
                            } else {
                                ok = ch_interp_get_elem_array_idx(cage, arrVal, idx, &hitVal);
                                hitIsNum = ch_is_number(hitVal);
                                hitD = hitIsNum ? ch_u64_to_f64(hitVal) : 0.0;
                            }
                        }
                    } else if (hdr.kind == CH_CELL_TYPED_ARRAY) {
                        ok = ch_interp_get_typed_elem(cage, off, hdr, idx, &hitVal);
                        hitIsNum = ch_is_number(hitVal);
                        hitD = hitIsNum ? ch_u64_to_f64(hitVal) : 0.0;
                    }
                }
            }
            if (__builtin_expect(!ok, 0)) CH_TC_DISPATCH();
        }
        const uint8_t elemDst = A_OF(w2);
        regs[elemDst] = hitVal;
        if (__builtin_expect(!hitIsNum, 0)) {
            ip++;
            CH_TC_DISPATCH();
        }
        const uint32_t w3 = ip[1];
        const uint8_t b3 = B_OF(w3);
        const uint8_t c3 = C_OF(w3);
        double al, ar;
        if (__builtin_expect(c3 == elemDst && b3 != elemDst, 1)) {
            if (b3 == prevDst) {
                al = prevD;
            } else {
                const uint64_t lv = regs[b3];
                if (__builtin_expect(!ch_is_number(lv), 0)) { ip++; CH_TC_DISPATCH(); }
                al = ch_u64_to_f64(lv);
            }
            ar = hitD;
        } else if (b3 == elemDst && c3 != elemDst) {
            al = hitD;
            if (c3 == prevDst) {
                ar = prevD;
            } else {
                const uint64_t rv = regs[c3];
                if (__builtin_expect(!ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
                ar = ch_u64_to_f64(rv);
            }
        } else if (b3 == elemDst) {
            al = hitD;
            ar = hitD;
        } else {
            const uint64_t lv = regs[b3];
            const uint64_t rv = regs[c3];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
            al = ch_u64_to_f64(lv);
            ar = ch_u64_to_f64(rv);
        }
        prevD = al + ar;
        prevDst = A_OF(w3);
        regs[prevDst] = ch_box_arith_result(prevD);
        ip += 2;
        const uint32_t nw = ip[0];
        if (OP_OF(nw) == CH_XOP_INC_GET_ELEM_ADD) {
            w = nw;
            ip++;
            continue;
        }
        CH_TC_DISPATCH();
    }
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_add(CH_TC_PARAMS) {
    uint64_t hitVal;
    if (__builtin_expect(ch_get_elem_sv_array_fast(cage, regs[B_OF(w)], regs[C_OF(w)], &hitVal), 1)) {
        const uint8_t elemDst = A_OF(w);
        regs[elemDst] = hitVal;
        const uint32_t w2 = ip[0];
        const uint8_t b2 = B_OF(w2);
        const uint8_t c2 = C_OF(w2);
        const uint64_t al = (b2 == elemDst) ? hitVal : regs[b2];
        const uint64_t ar = (c2 == elemDst) ? hitVal : regs[c2];
        if (__builtin_expect(ch_is_number(al) && ch_is_number(ar), 1)) {
            const double dSum1 = ch_u64_to_f64(al) + ch_u64_to_f64(ar);
            const uint8_t s1Dst = A_OF(w2);
            regs[s1Dst] = ch_box_arith_result(dSum1);
            ip++;
            const uint32_t w3 = ip[0];
            if (OP_OF(w3) == CH_OP_ADD) {
                const uint8_t b3 = B_OF(w3);
                const uint8_t c3 = C_OF(w3);
                double l3, r3;
                if (__builtin_expect(b3 == s1Dst && c3 != s1Dst, 1)) {
                    const uint64_t rv = regs[c3];
                    if (__builtin_expect(!ch_is_number(rv), 0)) CH_TC_DISPATCH();
                    l3 = dSum1;
                    r3 = ch_u64_to_f64(rv);
                } else if (c3 == s1Dst && b3 != s1Dst) {
                    const uint64_t lv = regs[b3];
                    if (__builtin_expect(!ch_is_number(lv), 0)) CH_TC_DISPATCH();
                    l3 = ch_u64_to_f64(lv);
                    r3 = dSum1;
                } else if (b3 == s1Dst) {
                    l3 = dSum1;
                    r3 = dSum1;
                } else {
                    const uint64_t lv = regs[b3];
                    const uint64_t rv = regs[c3];
                    if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
                    l3 = ch_u64_to_f64(lv);
                    r3 = ch_u64_to_f64(rv);
                }
                regs[A_OF(w3)] = ch_box_arith_result(l3 + r3);
                ip++;
            }
            CH_TC_DISPATCH();
        }
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_elem_ki_and(CH_TC_PARAMS) {
    const uint8_t arrReg = B_OF(w);
    const uint8_t idxReg = C_OF(w);
    const uint64_t idxVal = regs[idxReg];
    uint32_t idx;
    uint64_t hitVal;
    if (__builtin_expect(ch_is_number(idxVal) && ch_interp_array_index(ch_u64_to_f64(idxVal), &idx) &&
                         ch_interp_get_elem_array_idx(cage, regs[arrReg], idx, &hitVal), 1)) {
        const uint8_t geDst = A_OF(w);
        regs[geDst] = hitVal;
        const uint32_t w2 = ip[0];
        const uint8_t k1Dst = A_OF(w2);
        const int32_t ki = (int32_t)SBX_OF(w2);
        regs[k1Dst] = ch_f64_to_u64_nonan((double)ki);
        if (__builtin_expect(ch_is_number(hitVal), 1)) {
            const uint32_t w3 = ip[1];
            const uint8_t andDst = A_OF(w3);
            const int32_t intVal = ch_interp_to_i32(ch_u64_to_f64(hitVal));
            regs[andDst] = ch_f64_to_u64_nonan((double)(intVal & ki));
            ip += 2;
            const uint32_t w4 = ip[0];
            if (OP_OF(w4) == CH_XOP_POSTINC_GET_ELEM_KI_SHR) {
                const uint8_t tiReg = A_OF(w4);
                const uint32_t w6 = ip[2];
                if (__builtin_expect(B_OF(w4) == idxReg && B_OF(w6) == arrReg &&
                                     geDst != arrReg && geDst != idxReg &&
                                     k1Dst != arrReg && k1Dst != idxReg &&
                                     andDst != arrReg && andDst != idxReg &&
                                     tiReg != arrReg && tiReg != idxReg, 1)) {
                    regs[tiReg] = idxVal;
                    regs[idxReg] = ch_f64_to_u64_nonan((double)idx + 1.0);
                    regs[A_OF(w6)] = hitVal;
                    const uint32_t w7 = ip[3];
                    const int32_t k2 = (int32_t)SBX_OF(w7);
                    regs[A_OF(w7)] = ch_f64_to_u64_nonan((double)k2);
                    regs[A_OF(ip[4])] = ch_f64_to_u64_nonan((double)(intVal >> ((uint32_t)k2 & 31u)));
                    ip += 5;
                }
            }
            CH_TC_DISPATCH();
        }
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_get_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_postinc_get_elem_ki_shr(CH_TC_PARAMS) {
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
        const uint32_t w4 = ip[2];
        const int32_t ki = (int32_t)SBX_OF(w4);
        regs[A_OF(w4)] = ch_f64_to_u64_nonan((double)ki);
        if (__builtin_expect(ch_is_number(hitVal), 1)) {
            const uint32_t w5 = ip[3];
            regs[A_OF(w5)] = ch_f64_to_u64_nonan((double)(ch_interp_to_i32(ch_u64_to_f64(hitVal)) >> ((uint32_t)ki & 31u)));
            ip += 4;
            CH_TC_DISPATCH();
        }
        ip += 3;
        CH_TC_DISPATCH();
    }
    ip++;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_ki_and_shl(CH_TC_PARAMS) {
    const int32_t k1 = (int32_t)SBX_OF(w);
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)k1);
    const uint32_t w2 = ip[0];
    const uint64_t lb = regs[B_OF(w2)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        const int32_t anded = ch_interp_to_i32(ch_u64_to_f64(lb)) & k1;
        regs[A_OF(w2)] = ch_f64_to_u64_nonan((double)anded);
        const uint32_t w3 = ip[1];
        const int32_t k2 = (int32_t)SBX_OF(w3);
        regs[A_OF(w3)] = ch_f64_to_u64_nonan((double)k2);
        const uint32_t w4 = ip[2];
        const int32_t shifted = (int32_t)((uint32_t)anded << ((uint32_t)k2 & 31u));
        const double dSh = (double)shifted;
        const uint8_t shDst = A_OF(w4);
        regs[shDst] = ch_f64_to_u64_nonan(dSh);
        ip += 3;
        const uint32_t w5 = ip[0];
        if (OP_OF(w5) == CH_OP_ADD) {
            const uint8_t b5 = B_OF(w5);
            const uint8_t c5 = C_OF(w5);
            double l5, r5;
            if (__builtin_expect(c5 == shDst && b5 != shDst, 1)) {
                const uint64_t lv = regs[b5];
                if (__builtin_expect(!ch_is_number(lv), 0)) CH_TC_DISPATCH();
                l5 = ch_u64_to_f64(lv);
                r5 = dSh;
            } else if (b5 == shDst && c5 != shDst) {
                const uint64_t rv = regs[c5];
                if (__builtin_expect(!ch_is_number(rv), 0)) CH_TC_DISPATCH();
                l5 = dSh;
                r5 = ch_u64_to_f64(rv);
            } else if (b5 == shDst) {
                l5 = dSh;
                r5 = dSh;
            } else {
                const uint64_t lv = regs[b5];
                const uint64_t rv = regs[c5];
                if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
                l5 = ch_u64_to_f64(lv);
                r5 = ch_u64_to_f64(rv);
            }
            regs[A_OF(w5)] = ch_box_arith_result(l5 + r5);
            ip++;
        }
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_ki_shr_add(CH_TC_PARAMS) {
    const int32_t ki = (int32_t)SBX_OF(w);
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ki);
    const uint32_t w2 = ip[0];
    const uint64_t lb = regs[B_OF(w2)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        const double dShr = (double)(ch_interp_to_i32(ch_u64_to_f64(lb)) >> ((uint32_t)ki & 31u));
        const uint8_t sDst = A_OF(w2);
        regs[sDst] = ch_f64_to_u64_nonan(dShr);
        const uint32_t w3 = ip[1];
        const uint8_t b3 = B_OF(w3);
        const uint8_t c3 = C_OF(w3);
        double al, ar;
        if (__builtin_expect(c3 == sDst && b3 != sDst, 1)) {
            const uint64_t lv = regs[b3];
            if (__builtin_expect(!ch_is_number(lv), 0)) { ip++; CH_TC_DISPATCH(); }
            al = ch_u64_to_f64(lv);
            ar = dShr;
        } else if (b3 == sDst && c3 != sDst) {
            const uint64_t rv = regs[c3];
            if (__builtin_expect(!ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
            al = dShr;
            ar = ch_u64_to_f64(rv);
        } else if (b3 == sDst) {
            al = dShr;
            ar = dShr;
        } else {
            const uint64_t lv = regs[b3];
            const uint64_t rv = regs[c3];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
            al = ch_u64_to_f64(lv);
            ar = ch_u64_to_f64(rv);
        }
        regs[A_OF(w3)] = ch_box_arith_result(al + ar);
        ip += 2;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_kc_and_set_elem(CH_TC_PARAMS) {
    const double kd = fm->consts[BX_OF(w)];
    regs[A_OF(w)] = ch_f64_to_u64_nonan(kd);
    const uint32_t w2 = ip[0];
    const uint64_t lb = regs[B_OF(w2)];
    if (__builtin_expect(ch_is_number(lb), 1)) {
        const int32_t masked = ch_interp_to_i32(ch_u64_to_f64(lb)) & ch_interp_to_i32(kd);
        const uint64_t val = ch_f64_to_u64_nonan((double)masked);
        regs[A_OF(w2)] = val;
        const uint32_t w3 = ip[1];
        if (__builtin_expect(((uint32_t)masked + 268435456u) < 536870912u, 1)) {
            const uint64_t keyVal = regs[B_OF(w3)];
            const uint64_t arrVal = regs[A_OF(w3)];
            uint32_t idx;
            if (__builtin_expect(ch_is_number(keyVal) && ch_interp_array_index(ch_u64_to_f64(keyVal), &idx) &&
                                 ch_is_object(arrVal), 1)) {
                const uint32_t off = ch_as_ptr(arrVal);
                if (__builtin_expect(off != 0u, 1)) {
                    ChCellHeader hdr;
                    memcpy(&hdr, cage + off, sizeof(hdr));
                    if (__builtin_expect(hdr.kind == CH_CELL_ARRAY &&
                                         (hdr.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0u &&
                                         idx < hdr.extra, 1)) {
                        uint32_t stOff;
                        memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
                        if (__builtin_expect(stOff != 0u, 1)) {
                            if (__builtin_expect(hdr.aux != CH_ELEM_PACKED_DOUBLE, 1)) {
                                uint32_t slen;
                                memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
                                if (__builtin_expect(idx < slen, 1)) {
                                    uint32_t curSv;
                                    memcpy(&curSv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
                                    if (__builtin_expect(curSv != CH_SV_EMPTY, 1)) {
                                        const uint32_t smiSv = ((uint32_t)masked << 3) | CH_STAG_SMI;
                                        memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, &smiSv, 4);
                                        ip += 2;
                                        CH_TC_DISPATCH();
                                    }
                                }
                            } else {
                                uint32_t dlen;
                                memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
                                if (__builtin_expect(idx < dlen, 1)) {
                                    const double md = (double)masked;
                                    memcpy(cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &md, 8);
                                    ip += 2;
                                    CH_TC_DISPATCH();
                                }
                            }
                        }
                    }
                }
            }
        }
        if (__builtin_expect(ch_interp_set_elem_array_fast(cage, vm->barrierLimit, regs[A_OF(w3)], regs[B_OF(w3)], val), 1)) {
            ip += 2;
            CH_TC_DISPATCH();
        }
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_mul_add(CH_TC_PARAMS) {
    const uint64_t lb = regs[B_OF(w)];
    const uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        const double dProd = ch_u64_to_f64(lb) * ch_u64_to_f64(rb);
        const uint8_t mDst = A_OF(w);
        regs[mDst] = ch_box_arith_result(dProd);
        const uint32_t w2 = ip[0];
        const uint8_t b2 = B_OF(w2);
        const uint8_t c2 = C_OF(w2);
        double al, ar;
        if (__builtin_expect(c2 == mDst && b2 != mDst, 1)) {
            const uint64_t lv = regs[b2];
            if (__builtin_expect(!ch_is_number(lv), 0)) CH_TC_DISPATCH();
            al = ch_u64_to_f64(lv);
            ar = dProd;
        } else if (b2 == mDst && c2 != mDst) {
            const uint64_t rv = regs[c2];
            if (__builtin_expect(!ch_is_number(rv), 0)) CH_TC_DISPATCH();
            al = dProd;
            ar = ch_u64_to_f64(rv);
        } else if (b2 == mDst) {
            al = dProd;
            ar = dProd;
        } else {
            const uint64_t lv = regs[b2];
            const uint64_t rv = regs[c2];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
            al = ch_u64_to_f64(lv);
            ar = ch_u64_to_f64(rv);
        }
        regs[A_OF(w2)] = ch_box_arith_result(al + ar);
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_mul);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_mul_add_mul(CH_TC_PARAMS) {
    const uint64_t lb = regs[B_OF(w)];
    const uint64_t rb = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
        const double dProd1 = ch_u64_to_f64(lb) * ch_u64_to_f64(rb);
        const uint8_t m1Dst = A_OF(w);
        regs[m1Dst] = ch_box_arith_result(dProd1);
        const uint32_t w2 = ip[0];
        const uint8_t b2 = B_OF(w2);
        const uint8_t c2 = C_OF(w2);
        double al, ar;
        if (__builtin_expect(c2 == m1Dst && b2 != m1Dst, 1)) {
            const uint64_t lv = regs[b2];
            if (__builtin_expect(!ch_is_number(lv), 0)) CH_TC_DISPATCH();
            al = ch_u64_to_f64(lv);
            ar = dProd1;
        } else if (b2 == m1Dst && c2 != m1Dst) {
            const uint64_t rv = regs[c2];
            if (__builtin_expect(!ch_is_number(rv), 0)) CH_TC_DISPATCH();
            al = dProd1;
            ar = ch_u64_to_f64(rv);
        } else if (b2 == m1Dst) {
            al = dProd1;
            ar = dProd1;
        } else {
            const uint64_t lv = regs[b2];
            const uint64_t rv = regs[c2];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
            al = ch_u64_to_f64(lv);
            ar = ch_u64_to_f64(rv);
        }
        const double dSum = al + ar;
        const uint8_t aDst = A_OF(w2);
        regs[aDst] = ch_box_arith_result(dSum);
        const uint32_t w3 = ip[1];
        const uint8_t b3 = B_OF(w3);
        const uint8_t c3 = C_OF(w3);
        double ml, mr;
        if (__builtin_expect(b3 == aDst && c3 != aDst, 1)) {
            const uint64_t rv = regs[c3];
            if (__builtin_expect(!ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
            ml = dSum;
            mr = ch_u64_to_f64(rv);
        } else if (c3 == aDst && b3 != aDst) {
            const uint64_t lv = regs[b3];
            if (__builtin_expect(!ch_is_number(lv), 0)) { ip++; CH_TC_DISPATCH(); }
            ml = ch_u64_to_f64(lv);
            mr = dSum;
        } else if (b3 == aDst) {
            ml = dSum;
            mr = dSum;
        } else {
            const uint64_t lv = regs[b3];
            const uint64_t rv = regs[c3];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) { ip++; CH_TC_DISPATCH(); }
            ml = ch_u64_to_f64(lv);
            mr = ch_u64_to_f64(rv);
        }
        const double dRes = ml * mr;
        const uint64_t resBits = ch_box_arith_result(dRes);
        const uint8_t resDst = A_OF(w3);
        regs[resDst] = resBits;
        ip += 2;
        const uint32_t w4 = ip[0];
        if (OP_OF(w4) == CH_XOP_SET_ELEM_MOVE && C_OF(w4) == resDst) {
            const uint64_t arrVal = regs[A_OF(w4)];
            const uint64_t keyVal = regs[B_OF(w4)];
            uint32_t idx;
            if (__builtin_expect(ch_is_number(keyVal) && ch_interp_array_index(ch_u64_to_f64(keyVal), &idx) &&
                                 ch_is_object(arrVal), 1)) {
                const uint32_t off = ch_as_ptr(arrVal);
                if (__builtin_expect(off != 0u, 1)) {
                    ChCellHeader hdr;
                    memcpy(&hdr, cage + off, sizeof(hdr));
                    if (__builtin_expect(hdr.kind == CH_CELL_ARRAY && hdr.aux == CH_ELEM_PACKED_DOUBLE &&
                                         (hdr.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) == 0u &&
                                         idx < hdr.extra, 1)) {
                        uint32_t stOff;
                        memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
                        if (__builtin_expect(stOff != 0u, 1)) {
                            uint32_t dlen;
                            memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
                            if (__builtin_expect(idx < dlen, 1)) {
                                memcpy(cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &dRes, 8);
                                regs[A_OF(ip[1])] = resBits;
                                ip += 2;
                            }
                        }
                    }
                }
            }
        }
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_mul);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_mul2_add(CH_TC_PARAMS) {
    const uint64_t lb1 = regs[B_OF(w)];
    const uint64_t rb1 = regs[C_OF(w)];
    if (__builtin_expect(ch_is_number(lb1) && ch_is_number(rb1), 1)) {
        const double d1 = ch_u64_to_f64(lb1) * ch_u64_to_f64(rb1);
        const uint8_t d1Reg = A_OF(w);
        regs[d1Reg] = ch_box_arith_result(d1);
        const uint32_t w2 = ip[0];
        const uint8_t b2 = B_OF(w2);
        const uint8_t c2 = C_OF(w2);
        double dl2, dr2;
        if (__builtin_expect(b2 != d1Reg && c2 != d1Reg, 1)) {
            const uint64_t lv = regs[b2];
            const uint64_t rv = regs[c2];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
            dl2 = ch_u64_to_f64(lv);
            dr2 = ch_u64_to_f64(rv);
        } else {
            const uint64_t lv = (b2 == d1Reg) ? ch_box_arith_result(d1) : regs[b2];
            const uint64_t rv = (c2 == d1Reg) ? ch_box_arith_result(d1) : regs[c2];
            if (__builtin_expect(!ch_is_number(lv) || !ch_is_number(rv), 0)) CH_TC_DISPATCH();
            dl2 = ch_u64_to_f64(lv);
            dr2 = ch_u64_to_f64(rv);
        }
        const double d2 = dl2 * dr2;
        regs[A_OF(w2)] = ch_box_arith_result(d2);
        const uint32_t w3 = ip[1];
        regs[A_OF(w3)] = ch_box_arith_result(d1 + d2);
        ip += 2;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_mul);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_set_elem_move(CH_TC_PARAMS) {
    const uint64_t val = regs[C_OF(w)];
    if (__builtin_expect(ch_interp_set_elem_array_fast(cage, vm->barrierLimit, regs[A_OF(w)], regs[B_OF(w)], val), 1)) {
        regs[A_OF(ip[0])] = val;
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_TAIL(ch_tc_set_elem_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_move_get_elem(CH_TC_PARAMS) {
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    CH_TC_GET_ELEM_DISPATCH(regs[B_OF(w)], regs[C_OF(w)], A_OF(w), 0, CH_TC_TAIL(ch_tc_get_elem_other));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_postinc(CH_TC_PARAMS) {
    const uint8_t tmp = A_OF(w);
    const uint8_t ir = B_OF(w);
    const uint64_t iv = regs[ir];
    regs[tmp] = iv;
    if (__builtin_expect(ch_is_number(iv), 1)) {
        regs[ir] = ch_f64_to_u64_nonan(ch_u64_to_f64(iv) + 1.0);
        ip++;
        CH_TC_DISPATCH();
    }
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_get_prop_nullish_jmp(CH_TC_PARAMS) {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            const uint32_t w2 = ip[1];
            regs[A_OF(w2)] = (B_OF(w2) == 0u) ? CH_ETAG_UNDEFINED : CH_ETAG_NULL;
            const uint32_t w3 = ip[2];
            const int isNullish = (hitVal == CH_ETAG_NULL || hitVal == CH_ETAG_UNDEFINED);
            const int cond = (OP_OF(w3) == CH_OP_EQ) ? isNullish : !isNullish;
            regs[A_OF(w3)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            const uint32_t w4 = ip[3];
            if ((OP_OF(w4) == CH_OP_JMP_TRUE) == cond) {
                const int16_t off = SBX_OF(w4);
                if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
                    ip += 3;
                    CH_TC_DISPATCH();
                }
                ip += 4 + off;
                CH_TC_DISPATCH();
            }
            ip += 4;
            CH_TC_DISPATCH();
        }
    }
    CH_TC_TAIL(ch_tc_get_prop);
}

/* The result of the check in ch_tc_x_new_object_props_check, in the last entry of the cache of the
 * first property (interpreter only, like the CH_PIC_PROTO_LEAF_* kinds). `aux` is the shape of the
 * finished object. The shapes that the property names lead to never change, and the epoch changes
 * when a prototype gets an accessor or another object becomes Object.prototype. */
#define CH_PIC_OBJECT_LITERAL 44u

/* Finds the final shape of an object literal through the caches of its SET_PROP instructions. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_new_object_props_check(CH_TC_PARAMS) {
    const uint32_t count = C_OF(w);
    const uint32_t epoch = vm->picEpoch;
    const uint32_t objProto = vm->objectProto;
    const uint32_t wantAdd = (epoch << 8) | CH_PIC_ADD_INLINE;
    const uint32_t wantAddProto = (epoch << 8) | CH_PIC_ADD_INLINE_PROTO;
    uint32_t shape = 0u;
    for (uint32_t k = 0u; k < count; k++) {
        const ChPicEntry *e = &ics[ip[k * 2u + 1u] >> 16].entries[0];
        if (__builtin_expect(e->shapeId != shape, 0)) CH_TC_TAIL(ch_tc_new_object);
        const uint32_t ke = e->kindEpoch;
        uint32_t slot;
        uint32_t nextShape;
        if (ke == wantAdd) {
            slot = e->slot;
            nextShape = e->aux;
        } else if (ke == wantAddProto && e->aux == objProto) {
            slot = CH_PIC_ADD_PROTO_SLOT(e->slot);
            nextShape = CH_PIC_ADD_PROTO_SHAPE(e->slot);
        } else {
            CH_TC_TAIL(ch_tc_new_object);
        }
        if (__builtin_expect(slot != k, 0)) CH_TC_TAIL(ch_tc_new_object);
        shape = nextShape;
    }
    if (__builtin_expect(vm->jitEnabled != 0u, 0)) CH_TC_TAIL(ch_tc_new_object);
    ChPicEntry *const lit = &ics[ip[1] >> 16].entries[3];
    lit->shapeId = CH_PIC_MEGA_SENTINEL - 1u;
    lit->aux = shape;
    lit->slot = count;
    lit->kindEpoch = (epoch << 8) | CH_PIC_OBJECT_LITERAL;
    CH_TC_TAIL(ch_tc_x_new_object_props);
}

/* NEW_OBJECT and the SET_PROP instructions of its properties: the object gets its final shape and all
 * its values at once. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_new_object_props(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->gcStress != 0u || (vm->allocFlags != 0u && vm->barrierLimit > 8u), 0)) {
        CH_TC_TAIL(ch_tc_new_object);
    }
    const uint32_t inlineCap = B_OF(w);
    const uint32_t cap = inlineCap == 0u ? 4u : (inlineCap < 2u ? 2u : inlineCap);
    const uint32_t count = C_OF(w);
    const ChPicEntry *const lit = &ics[ip[1] >> 16].entries[3];
    if (__builtin_expect((lit->kindEpoch != ((vm->picEpoch << 8) | CH_PIC_OBJECT_LITERAL)) | (lit->slot != count), 0)) {
        CH_TC_TAIL(ch_tc_x_new_object_props_check);
    }
    const uint32_t shape = lit->aux, objProto = vm->objectProto;
    const uint32_t sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)cap * 4u) + 7u) & ~7u);
    const uint32_t savedNursery = vm->nurseryPtr;
    const uint32_t objOff = savedNursery;
    if (__builtin_expect(objOff + sz > vm->nurseryEnd, 0)) CH_TC_TAIL(ch_tc_new_object);
    vm->nurseryPtr = objOff + sz;
    uint8_t *objDst = cage + objOff;
    uint8_t *slots = objDst + sizeof(ChObjectCell);
    for (uint32_t k = 0u; k < count; k++) {
        uint32_t sv;
        if (__builtin_expect(!ch_tc_pack_sv_owned_inline(vm, cage, regs[B_OF(ip[k * 2u])], &sv), 0)) {
            vm->nurseryPtr = savedNursery;
            CH_TC_TAIL(ch_tc_new_object);
        }
        memcpy(slots + (size_t)k * 4u, &sv, 4);
    }
    ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, shape }, 0, objProto };
    memcpy(objDst, &cell, sizeof(cell));
    for (uint32_t k = count; k < cap; k++) {
        const uint32_t u = CH_SV_UNDEFINED;
        memcpy(slots + (size_t)k * 4u, &u, 4);
    }
    regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)objOff;
    ip += count * 2u;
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
        if (__builtin_expect(OP_OF(w2) == CH_XOP_GET_PROP_PROTO, 0)) {
            w = *ip++;
            CH_TC_TAIL(ch_tc_x_get_prop_proto);
        }
        if (__builtin_expect(OP_OF(w2) == CH_XOP_GET_PROP_MEGA, 0)) {
            w = *ip++;
            CH_TC_TAIL(ch_tc_x_get_prop_mega);
        }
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
    if (__builtin_expect(OP_OF(w) == CH_XOP_CALL_METHOD_LEAF, 1)) {
        CH_TC_TAIL(ch_tc_x_call_method_leaf);
    }
    if (OP_OF(w) == CH_XOP_CALL_METHOD_LEAF_PROP) {
        CH_TC_TAIL(ch_tc_x_call_method_leaf_prop);
    }
    if (__builtin_expect(OP_OF(w) == CH_OP_CALL_METHOD, 1)) {
        CH_TC_TAIL(ch_tc_call_method);
    }
    const ChTcHandler *_t = (const ChTcHandler *)tbl;
    CH_MUSTTAIL return _t[OP_OF(w)](CH_TC_ARGS);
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
    [CH_XOP_INC_LOOP_UPVAL_LT] = ch_tc_x_inc_loop_upval_lt,
    [CH_XOP_INC_LOOP_UPVAL_LE] = ch_tc_x_inc_loop_upval_le,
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
    [CH_XOP_LEAVE_TRY_JMP] = ch_tc_x_leave_try_jmp,
    [CH_XOP_FOR_OF_NEXT] = ch_tc_x_for_of_next,
    [CH_XOP_FOR_OF_START] = ch_tc_x_for_of_start,
    [CH_XOP_KI_STRICT_EQ_JT] = ch_tc_x_ki_strict_eq_jt,
    [CH_XOP_UPVAL_LOAD_CELL] = ch_tc_x_upval_load_cell,
    [CH_XOP_UPVAL_STORE_CELL] = ch_tc_x_upval_store_cell,
    [CH_XOP_UPVAL_STRICT_JMP] = ch_tc_x_upval_strict_jmp,
    [CH_XOP_UPVAL_CELL_STRICT_JMP] = ch_tc_x_upval_cell_strict_jmp,
    [CH_XOP_UPVAL_GET_ELEM] = ch_tc_x_upval_get_elem,
    [CH_XOP_UPVAL_SET_ELEM] = ch_tc_x_upval_set_elem,
    [CH_XOP_IMM_STRICT_JMP] = ch_tc_x_imm_strict_jmp,
    [CH_XOP_IMM_NULLISH_JMP] = ch_tc_x_imm_nullish_jmp,
    [CH_XOP_IMM_RET] = ch_tc_x_imm_ret,
    [CH_XOP_MOVE_RET] = ch_tc_x_move_ret,
    [CH_XOP_MOVE2] = ch_tc_x_move2,
    [CH_XOP_MOVE_CALL] = ch_tc_x_move_call,
    [CH_XOP_MOVE_CALL_METHOD] = ch_tc_x_move_call_method,
    [CH_XOP_KI_ARRAY_PUSH] = ch_tc_x_array_push_run,
    [CH_XOP_KC_ARRAY_PUSH] = ch_tc_x_array_push_run,
    [CH_XOP_MV_ARRAY_PUSH] = ch_tc_x_mv_array_push,
    [CH_XOP_IMM_ARRAY_PUSH] = ch_tc_x_array_push_run,
    [CH_XOP_STR_ARRAY_PUSH] = ch_tc_x_array_push_run,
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
    [CH_XOP_CALL_METHOD_WEAKMAP_GET] = ch_tc_x_call_method_weakmap_get,
    [CH_XOP_CALL_METHOD_WEAKMAP_HAS] = ch_tc_x_call_method_weakmap_has,
    [CH_XOP_CALL_METHOD_WEAKMAP_SET] = ch_tc_x_call_method_weakmap_set,
    [CH_XOP_CALL_METHOD_STATIC] = ch_tc_x_call_method_static,
    [CH_XOP_CALL_METHOD_LEAF] = ch_tc_x_call_method_leaf,
    [CH_XOP_CALL_METHOD_LEAF_PROP] = ch_tc_x_call_method_leaf_prop,
    [CH_XOP_CALL_METHOD_POLY] = ch_tc_x_call_method_poly,
    [CH_XOP_CALL_BUILTIN] = ch_tc_x_call_builtin,
    [CH_XOP_CALL_ASYNC] = ch_tc_x_call_async,
    [CH_XOP_GET_ELEM_BYVAL] = ch_tc_x_get_elem_byval,
    [CH_XOP_GET_ELEM_TYPED] = ch_tc_x_get_elem_typed,
    [CH_XOP_GET_ELEM_STR] = ch_tc_x_get_elem_str,
    [CH_XOP_GET_ELEM_SYMBOL] = ch_tc_x_get_elem_symbol,
    [CH_XOP_SET_ELEM_BYVAL] = ch_tc_x_set_elem_byval,
    [CH_XOP_SET_ELEM_SYMBOL] = ch_tc_x_set_elem_symbol,
    [CH_XOP_GET_PROP_PRIM] = ch_tc_x_get_prop_prim,
    [CH_XOP_GET_PROP_PROTO] = ch_tc_x_get_prop_proto,
    [CH_XOP_CALL_THIS_BUILTIN] = ch_tc_x_call_this_builtin,
    [CH_XOP_LOAD_LAZY_ARGS] = ch_tc_x_load_lazy_args,
    [CH_XOP_GET_LENGTH_ARGS] = ch_tc_x_get_length_args,
    [CH_XOP_GET_ELEM_ARGS] = ch_tc_x_get_elem_args,
    [CH_XOP_CALL_APPLY_LAZY_ARGS] = ch_tc_x_call_apply_lazy_args,
    [CH_XOP_INC_GET_ELEM_ADD] = ch_tc_x_inc_get_elem_add,
    [CH_XOP_GET_ELEM_ADD] = ch_tc_x_get_elem_add,
    [CH_XOP_GET_ELEM_KI_AND] = ch_tc_x_get_elem_ki_and,
    [CH_XOP_POSTINC_GET_ELEM_KI_SHR] = ch_tc_x_postinc_get_elem_ki_shr,
    [CH_XOP_KI_AND_SHL] = ch_tc_x_ki_and_shl,
    [CH_XOP_KI_SHR_ADD] = ch_tc_x_ki_shr_add,
    [CH_XOP_KC_AND_SET_ELEM] = ch_tc_x_kc_and_set_elem,
    [CH_XOP_MUL_ADD] = ch_tc_x_mul_add,
    [CH_XOP_MUL_ADD_MUL] = ch_tc_x_mul_add_mul,
    [CH_XOP_MUL2_ADD] = ch_tc_x_mul2_add,
    [CH_XOP_SET_ELEM_MOVE] = ch_tc_x_set_elem_move,
    [CH_XOP_MOVE_GET_ELEM] = ch_tc_x_move_get_elem,
    [CH_XOP_POSTINC] = ch_tc_x_postinc,
    [CH_XOP_GET_PROP_NULLISH_JMP] = ch_tc_x_get_prop_nullish_jmp,
    [CH_XOP_NEW_OBJECT_PROPS] = ch_tc_x_new_object_props,
    [CH_XOP_STEP_RESUME] = ch_tc_x_step_resume,
    [CH_XOP_STEP_SAVE] = ch_tc_x_step_save,
    [CH_XOP_STEP_RESULT] = ch_tc_x_step_result,
    [CH_XOP_ADD_STR3] = ch_tc_x_add_str3,
    [CH_XOP_GET_PROP2_ADD] = ch_tc_x_get_prop2_add,
    [CH_XOP_GET_PROP2_SUB] = ch_tc_x_get_prop2_sub,
    [CH_XOP_GET_PROP2_MUL] = ch_tc_x_get_prop2_mul,
    [CH_XOP_GET_PROP_MUL] = ch_tc_x_get_prop_mul,
    [CH_XOP_UNDEF_PROLOGUE] = ch_tc_x_undef_prologue,
    [CH_XOP_FUSE_ENTRY] = ch_tc_x_fuse_entry,
};

static CH_NOINLINE int32_t chamois_drain_c_microtasks_tail(ChVmState *vm, int32_t maxTasks, int32_t *outRan, ChMicrotaskEntry *outRest) {
    *outRan = 0;
    if (maxTasks == 0 || vm->microtasks == NULL || vm->microtaskHead >= vm->microtaskTail ||
        vm->hasFuelLimit != 0u || vm->hostCallFastEnabled == 0u || vm->debugFlags != 0u ||
        vm->hostCallDepth >= vm->hostCallDepthMax) {
        return CH_DISPATCH_FALLBACK;
    }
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
    if (frame >= vm->frameEnd) {
        return CH_DISPATCH_FALLBACK;
    }
    uint64_t roots[2] = { CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED };
    uint64_t *prevRoots = vm->microtaskReactionRoots;
    vm->microtaskReactionRoots = roots;
    if ((vm->microtasks[vm->microtaskHead].pad & CH_MICROTASK_PROMISE_JOB) != 0u && !ch_tc_reaction_begin(vm, base)) {
        vm->microtaskReactionRoots = prevRoots;
        return CH_DISPATCH_FALLBACK;
    }
    const ChMicrotaskEntry entry = vm->microtasks[vm->microtaskHead];
    const uint32_t argc = (entry.arg0 == CH_ETAG_EMPTY)
        ? 0u
        : (((entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u) ? 2u : 1u);
    ChFuncMeta *fm = ch_tc_microtask_target(vm, base, entry.callback, argc);
    if (fm == NULL) {
        vm->microtaskReactionRoots = prevRoots;
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t clOff = ch_as_ptr(entry.callback);
    const uint32_t fnId = (uint32_t)(fm - vm->funcs);
    const uint32_t numRegs = fm->numRegs;
    ChRootBlock block = { vm->cRootChain, roots, 2u, 0u };
    vm->cRootChain = &block;

    ch_interp_microtask_pop(vm);

    if (argc >= 1u) base[0] = entry.arg0;
    if (argc >= 2u) base[1] = CH_ETAG_TRUE;
    ch_fill_undefined_regs(base + argc, numRegs - argc);
    frame->savedIp = NULL;
    frame->savedIcs = NULL;
    frame->regs = base;
    frame->argPtr = base;
    frame->fnId = fnId;
    frame->closure = clOff;
    frame->thisVal = CH_ETAG_UNDEFINED;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = (uint16_t)argc;
    frame->dstReg = 0;
    frame->tryDepth = 0;
    frame->pad = 0u;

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

    if (__builtin_expect(st != CH_DISPATCH_OK && st != CH_DISPATCH_MICROTASK_REST, 0)) ch_interp_gen_abandon(vm, frame);
    if (vm->microtaskCurSwallow == CH_MICROTASK_CUR_REACTION && st != CH_DISPATCH_OK) {
        /* Swift does the last step of the reaction: the result, or for a fatal status the rejection. */
        const int isRest = st == CH_DISPATCH_MICROTASK_REST;
        const ChMicrotaskEntry rest = {
            roots[0], isRest ? roots[1] : CH_ETAG_UNDEFINED, 0u,
            CH_MICROTASK_FLAG_RESOLVE_PROMISE | (isRest && vm->microtaskDrainPad == 1u ? 0u : CH_MICROTASK_FLAG_ARG1_TRUE)
        };
        *outRest = rest;
        if (isRest) st = CH_DISPATCH_FALLBACK;
    }
    vm->cRootChain = block.prev;
    vm->microtaskReactionRoots = prevRoots;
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
    /* Inline interpreter allocations in DispatchTail.h stamp vm->allocFlags directly; legacy
     * builtin helpers in Dispatch.c mark vm->directHasUnstamped on demand when they bump. */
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

    if (__builtin_expect(st != CH_DISPATCH_OK && st != CH_DISPATCH_THROW, 0)) ch_interp_gen_abandon(vm, entryFp);
    vm->entryFp = prevEntry;
    vm->dispatchOutRet = prevOutRet;
    return st;
}

int32_t chamois_dispatch_resume(
    ChVmState *vm, ChCallFrame *stopFp, ChCallFrame *startFp,
    const uint32_t *startIp, uint64_t *outRet
) {
    ChCallFrame *prevEntry = vm->entryFp;
    uint64_t *prevOutRet = vm->dispatchOutRet;
    const uint32_t depth = vm->aotDepth;
    vm->aotDepth = ch_interp_resume_depth(vm);
    vm->entryFp = stopFp;
    vm->dispatchOutRet = outRet;
    vm->fp = startFp;

    ChFuncMeta *fm = &vm->funcs[startFp->fnId];
    const uint32_t *ip = startIp;
    uint32_t w = *ip++;
    int32_t st = ch_tc_dispatch[OP_OF(w)](
        vm, startFp, fm, ip, startFp->regs, fm->ics, vm->cageBase,
        (const void *)ch_tc_dispatch, w
    );

    if (__builtin_expect(st != CH_DISPATCH_OK && st != CH_DISPATCH_THROW, 0)) ch_interp_gen_abandon(vm, stopFp);
    vm->fp = stopFp;
    vm->aotDepth = depth;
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
