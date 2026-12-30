/* Calls of small pure functions from C builtins without a frame: `x => x.id`, `(a, b) => a.x - b.x`,
 * `v => v !== last && v.size > 0`. Dispatch.c includes this file.
 * @ref LLP 0003#pure-functions -- which functions, and why a miss has no effect
 *
 * A pure function has at most 48 words of code and 16 registers. It reads parameters, `this`,
 * constants, captured variables, globals, and own properties, does arithmetic and compares, and can
 * have jumps, but only forward. No instruction here allocates, runs script code, stores, or throws.
 * So ch_interp_eval_pure can stop at each instruction that does not fit (a string operand, a
 * property that is not in the cache), and the caller then makes the normal call from the start. */

/* The canonical opcode for the opcodes that ch_interp_eval_pure runs, else 0 (NOP). A fused opcode
 * stands for its first instruction, and the instructions after it are still in the code. */
static const uint8_t ch_pure_op[256] = {
#define P(op) [op] = (uint8_t)(op)
#define F(xop, op) [xop] = (uint8_t)(op)
    P(CH_OP_MOVE), F(CH_XOP_MOVE_RET, CH_OP_MOVE), F(CH_XOP_MOVE2, CH_OP_MOVE), F(CH_XOP_MOVE_CALL_METHOD, CH_OP_MOVE),
    P(CH_OP_LOAD_INT), F(CH_XOP_KI_ADD, CH_OP_LOAD_INT), F(CH_XOP_KI_SUB, CH_OP_LOAD_INT), F(CH_XOP_KI_MUL, CH_OP_LOAD_INT),
    F(CH_XOP_KI_BIT_AND, CH_OP_LOAD_INT), F(CH_XOP_KI_BIT_OR, CH_OP_LOAD_INT), F(CH_XOP_KI_BIT_XOR, CH_OP_LOAD_INT),
    F(CH_XOP_KI_SHL, CH_OP_LOAD_INT), F(CH_XOP_KI_SHR, CH_OP_LOAD_INT), F(CH_XOP_KI_USHR, CH_OP_LOAD_INT),
    F(CH_XOP_KI_AND_SHL, CH_OP_LOAD_INT), F(CH_XOP_KI_SHR_ADD, CH_OP_LOAD_INT), F(CH_XOP_KI_GET_ELEM, CH_OP_LOAD_INT),
    F(CH_XOP_KI_LT_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_LE_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_GT_JF, CH_OP_LOAD_INT),
    F(CH_XOP_KI_GE_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_EQ_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_NEQ_JF, CH_OP_LOAD_INT),
    F(CH_XOP_KI_STRICT_EQ_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_STRICT_NEQ_JF, CH_OP_LOAD_INT), F(CH_XOP_KI_STRICT_EQ_JT, CH_OP_LOAD_INT),
    P(CH_OP_LOAD_CONST), F(CH_XOP_KC_ADD, CH_OP_LOAD_CONST), F(CH_XOP_KC_SUB, CH_OP_LOAD_CONST), F(CH_XOP_KC_MUL, CH_OP_LOAD_CONST),
    F(CH_XOP_KC_BIT_AND, CH_OP_LOAD_CONST), F(CH_XOP_KC_BIT_OR, CH_OP_LOAD_CONST), F(CH_XOP_KC_BIT_XOR, CH_OP_LOAD_CONST),
    F(CH_XOP_KC_LT_JF, CH_OP_LOAD_CONST), F(CH_XOP_KC_LE_JF, CH_OP_LOAD_CONST), F(CH_XOP_KC_GT_JF, CH_OP_LOAD_CONST),
    F(CH_XOP_KC_GE_JF, CH_OP_LOAD_CONST), F(CH_XOP_KC_EQ_JF, CH_OP_LOAD_CONST), F(CH_XOP_KC_NEQ_JF, CH_OP_LOAD_CONST),
    F(CH_XOP_KC_STRICT_EQ_JF, CH_OP_LOAD_CONST), F(CH_XOP_KC_STRICT_NEQ_JF, CH_OP_LOAD_CONST),
    P(CH_OP_LOAD_IMM), F(CH_XOP_IMM_RET, CH_OP_LOAD_IMM), F(CH_XOP_IMM_STRICT_JMP, CH_OP_LOAD_IMM), F(CH_XOP_IMM_NULLISH_JMP, CH_OP_LOAD_IMM),
    P(CH_OP_LOAD_STR),
    P(CH_OP_LOAD_THIS), F(CH_XOP_THIS_GET_PROP, CH_OP_LOAD_THIS),
    P(CH_OP_GET_UPVAL), F(CH_XOP_UPVAL_LOAD_CELL, CH_OP_GET_UPVAL), F(CH_XOP_UPVAL_GET_ELEM, CH_OP_GET_UPVAL), P(CH_OP_LOAD_CELL),
    P(CH_OP_GET_GLOBAL),
    P(CH_OP_GET_PROP), F(CH_XOP_GET_PROP2, CH_OP_GET_PROP), F(CH_XOP_GET_PROP2_ADD, CH_OP_GET_PROP), F(CH_XOP_GET_PROP2_SUB, CH_OP_GET_PROP),
    F(CH_XOP_GET_PROP2_MUL, CH_OP_GET_PROP), F(CH_XOP_GET_PROP_MUL, CH_OP_GET_PROP), F(CH_XOP_GET_PROP_PROTO, CH_OP_GET_PROP),
    F(CH_XOP_GET_PROP_MEGA, CH_OP_GET_PROP), F(CH_XOP_GET_PROP_PRIM, CH_OP_GET_PROP), F(CH_XOP_GET_PROP_NULLISH_JMP, CH_OP_GET_PROP),
    P(CH_OP_GET_LENGTH),
    P(CH_OP_GET_ELEM), F(CH_XOP_GET_ELEM_ADD, CH_OP_GET_ELEM), F(CH_XOP_GET_ELEM_KI_AND, CH_OP_GET_ELEM),
    P(CH_OP_ADD), F(CH_XOP_ADD_MOVE, CH_OP_ADD), P(CH_OP_SUB), F(CH_XOP_SUB_MOVE, CH_OP_SUB),
    P(CH_OP_MUL), F(CH_XOP_MUL_MOVE, CH_OP_MUL), F(CH_XOP_MUL_ADD, CH_OP_MUL), F(CH_XOP_MUL_ADD_MUL, CH_OP_MUL), F(CH_XOP_MUL2_ADD, CH_OP_MUL),
    P(CH_OP_DIV), P(CH_OP_NEG),
    P(CH_OP_BIT_AND), P(CH_OP_BIT_OR), P(CH_OP_BIT_XOR), P(CH_OP_SHL), P(CH_OP_SHR), P(CH_OP_USHR),
    P(CH_OP_LT), F(CH_XOP_LT_JF, CH_OP_LT), F(CH_XOP_LT_JT, CH_OP_LT),
    P(CH_OP_LE), F(CH_XOP_LE_JF, CH_OP_LE), F(CH_XOP_LE_JT, CH_OP_LE),
    P(CH_OP_GT), F(CH_XOP_GT_JF, CH_OP_GT), F(CH_XOP_GT_JT, CH_OP_GT),
    P(CH_OP_GE), F(CH_XOP_GE_JF, CH_OP_GE), F(CH_XOP_GE_JT, CH_OP_GE),
    P(CH_OP_EQ), F(CH_XOP_EQ_JF, CH_OP_EQ), F(CH_XOP_EQ_JT, CH_OP_EQ),
    P(CH_OP_NEQ), F(CH_XOP_NEQ_JF, CH_OP_NEQ), F(CH_XOP_NEQ_JT, CH_OP_NEQ),
    P(CH_OP_STRICT_EQ), F(CH_XOP_STRICT_EQ_JF, CH_OP_STRICT_EQ), F(CH_XOP_STRICT_EQ_JT, CH_OP_STRICT_EQ),
    P(CH_OP_STRICT_NEQ), F(CH_XOP_STRICT_NEQ_JF, CH_OP_STRICT_NEQ), F(CH_XOP_STRICT_NEQ_JT, CH_OP_STRICT_NEQ),
    P(CH_OP_NOT),
    P(CH_OP_JMP), P(CH_OP_JMP_FALSE), P(CH_OP_JMP_TRUE),
    P(CH_OP_CALL_METHOD), F(CH_XOP_CALL_METHOD_BUILTIN, CH_OP_CALL_METHOD),
    P(CH_OP_RET),
    P(CH_XOP_UNDEF_PROLOGUE),
#undef P
#undef F
};

#define CH_PURE_MAX_REGS 16u
/* C builtins pass at most this many arguments to a callback (reduce). */
#define CH_PURE_MAX_ARGS 4u

/* The value of a call of `cfm` (a function that ch_interp_classify_pure accepted) in *outRet and 1,
 * or 0 with nothing done when the caller must make the normal call. `closureOff` is the closure. */
static __attribute__((noinline)) int ch_interp_eval_pure(
    ChVmState *vm,
    const ChFuncMeta *cfm,
    uint32_t closureOff,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    /* Indexed by ch_pure_op. Entry 0 is for FUSE_ENTRY before the first normal call, and for the
     * opcodes that ch_pure_op does not know. */
    static const void *const labels[] = {
        [0] = &&L_miss,
        [CH_OP_MOVE] = &&L_move, [CH_OP_LOAD_INT] = &&L_load_int, [CH_OP_LOAD_CONST] = &&L_load_const,
        [CH_OP_LOAD_IMM] = &&L_load_imm, [CH_OP_LOAD_STR] = &&L_load_str, [CH_OP_LOAD_THIS] = &&L_load_this,
        [CH_OP_GET_UPVAL] = &&L_get_upval, [CH_OP_LOAD_CELL] = &&L_load_cell, [CH_OP_GET_GLOBAL] = &&L_get_global,
        [CH_OP_GET_PROP] = &&L_get_prop, [CH_OP_GET_LENGTH] = &&L_get_length, [CH_OP_GET_ELEM] = &&L_get_elem,
        [CH_OP_ADD] = &&L_add, [CH_OP_SUB] = &&L_sub, [CH_OP_MUL] = &&L_mul, [CH_OP_DIV] = &&L_div, [CH_OP_NEG] = &&L_neg,
        [CH_OP_BIT_AND] = &&L_bits, [CH_OP_BIT_OR] = &&L_bits, [CH_OP_BIT_XOR] = &&L_bits,
        [CH_OP_SHL] = &&L_bits, [CH_OP_SHR] = &&L_bits, [CH_OP_USHR] = &&L_bits,
        [CH_OP_LT] = &&L_lt, [CH_OP_LE] = &&L_le, [CH_OP_GT] = &&L_gt, [CH_OP_GE] = &&L_ge,
        [CH_OP_EQ] = &&L_eq, [CH_OP_NEQ] = &&L_eq, [CH_OP_STRICT_EQ] = &&L_strict_eq, [CH_OP_STRICT_NEQ] = &&L_strict_eq,
        [CH_OP_NOT] = &&L_not, [CH_OP_JMP] = &&L_jmp, [CH_OP_JMP_FALSE] = &&L_jmp_if, [CH_OP_JMP_TRUE] = &&L_jmp_if,
        [CH_OP_CALL_METHOD] = &&L_call_method, [CH_OP_RET] = &&L_ret, [CH_XOP_UNDEF_PROLOGUE] = &&L_undef_prologue,
    };
#define NEXT() do { w = *ip++; goto *labels[ch_pure_op[OP_OF(w)]]; } while (0)
#define RA r[A_OF(w) & 15u]
#define RB r[B_OF(w) & 15u]
#define RC r[C_OF(w) & 15u]
#define BOOL(c) ((c) ? CH_ETAG_TRUE : CH_ETAG_FALSE)
    const uint32_t copy = argc < cfm->numParams ? argc : cfm->numParams;
    if (copy > CH_PURE_MAX_ARGS) return 0;
    const uint8_t *const cage = vm->cageBase;
    const uint32_t *ip = cfm->code;
    const ChPic4 *const ics = cfm->ics;
    /* Statements for each register: for a loop the compiler calls memset_pattern16, which writes an
     * odd number of values byte by byte. */
    uint64_t r[CH_PURE_MAX_REGS + 1u];
    r[0] = r[1] = r[2] = r[3] = r[4] = r[5] = r[6] = r[7] = CH_ETAG_UNDEFINED;
    if (cfm->numRegs > 8u) r[8] = r[9] = r[10] = r[11] = r[12] = r[13] = r[14] = r[15] = CH_ETAG_UNDEFINED;
    switch (copy) {
    case 4u: r[3] = args[3]; /* fall through */
    case 3u: r[2] = args[2]; /* fall through */
    case 2u: r[1] = args[1]; /* fall through */
    case 1u: r[0] = args[0]; /* fall through */
    default: break;
    }
    uint32_t w;
    NEXT();

L_undef_prologue: {
        const uint32_t run = B_OF(w);
        ip--;
        for (uint32_t k = 0u; k < run; k++) r[A_OF(ip[k]) & 15u] = CH_ETAG_UNDEFINED;
        ip += run;
        NEXT();
    }
L_move:
    RA = RB;
    NEXT();
L_load_int:
    RA = ch_f64_to_u64_nonan((double)SBX_OF(w));
    NEXT();
L_load_const:
    RA = ch_f64_to_u64(cfm->consts[BX_OF(w)]);
    NEXT();
L_load_imm:
    RA = ch_interp_imm_value(B_OF(w));
    NEXT();
L_load_str: {
        const uint64_t str = cfm->strPool[BX_OF(w)];
        if (str == 0u) return 0;
        RA = str;
        NEXT();
    }
L_load_this:
    if (B_OF(w) == 0u && !ch_is_object(thisVal) && !ch_is_closure(thisVal)) {
        if (thisVal != CH_ETAG_UNDEFINED && thisVal != CH_ETAG_NULL) return 0;
        RA = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
        NEXT();
    }
    RA = thisVal;
    NEXT();
L_get_upval: {
        uint32_t sv;
        memcpy(&sv, cage + closureOff + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
        RA = ch_unpack_sv_hot(cage, sv);
        NEXT();
    }
L_load_cell: {
        uint32_t sv;
        memcpy(&sv, cage + ch_as_ptr(RB) + offsetof(ChUpvalCell, slot), 4);
        if (sv == CH_SV_EMPTY) return 0;
        RA = ch_unpack_sv_hot(cage, sv);
        NEXT();
    }
L_get_global:
    if (!ch_tc_get_global_inline(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[*ip++ >> 16], &RA)) return 0;
    NEXT();
L_get_prop:
    if (__builtin_expect(!ch_pic_get_prop_own4(cage, RB, &ics[*ip++ >> 16], &RA), 0)) return 0;
    NEXT();
L_get_length: {
        const uint64_t obj = RB;
        const uint32_t off = ch_as_ptr(obj);
        if ((!ch_is_object(obj) && !ch_is_string(obj)) || off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (ch_is_string(obj) ? (hdr.flags & CH_FLAG_ASCII) == 0u : hdr.kind != CH_CELL_ARRAY) return 0;
        RA = ch_f64_to_u64_nonan((double)hdr.extra);
        NEXT();
    }
L_get_elem:
    if (!ch_get_elem_sv_array_fast(cage, RB, RC, &RA)) return 0;
    NEXT();

#define NUMBERS(x, y, otherwise) \
        const uint64_t lb = RB, rb = RC; \
        if (__builtin_expect(!ch_is_number(lb) || !ch_is_number(rb), 0)) otherwise; \
        const double x = ch_u64_to_f64(lb), y = ch_u64_to_f64(rb)
L_add: { NUMBERS(x, y, return 0); RA = ch_box_arith_result(x + y); NEXT(); }
L_sub: { NUMBERS(x, y, return 0); RA = ch_box_arith_result(x - y); NEXT(); }
L_mul: { NUMBERS(x, y, return 0); RA = ch_box_arith_result(x * y); NEXT(); }
L_div: { NUMBERS(x, y, return 0); RA = ch_box_arith_result(x / y); NEXT(); }
L_lt: { NUMBERS(x, y, goto L_compare_strings); RA = BOOL(x < y); NEXT(); }
L_le: { NUMBERS(x, y, goto L_compare_strings); RA = BOOL(x <= y); NEXT(); }
L_gt: { NUMBERS(x, y, goto L_compare_strings); RA = BOOL(x > y); NEXT(); }
L_ge: { NUMBERS(x, y, goto L_compare_strings); RA = BOOL(x >= y); NEXT(); }
L_compare_strings: {
        const uint32_t op = ch_pure_op[OP_OF(w)];
        int32_t order;
        if (!chamois_string_compare(vm, RB, RC, &order)) return 0;
        RA = BOOL(op == CH_OP_LT ? order < 0 : op == CH_OP_LE ? order <= 0 : op == CH_OP_GT ? order > 0 : order >= 0);
        NEXT();
    }
L_bits: {
        NUMBERS(x, y, return 0);
        const int32_t li = ch_interp_to_i32(x), ri = ch_interp_to_i32(y);
        const uint32_t shift = (uint32_t)ri & 31u;
        double v;
        switch (ch_pure_op[OP_OF(w)]) {
        case CH_OP_BIT_AND: v = (double)(li & ri); break;
        case CH_OP_BIT_OR: v = (double)(li | ri); break;
        case CH_OP_BIT_XOR: v = (double)(li ^ ri); break;
        case CH_OP_SHL: v = (double)(int32_t)((uint32_t)li << shift); break;
        case CH_OP_SHR: v = (double)(li >> shift); break;
        default: v = (double)((uint32_t)li >> shift); break;
        }
        RA = ch_f64_to_u64_nonan(v);
        NEXT();
    }
#undef NUMBERS
L_neg: {
        const uint64_t v = RB;
        if (!ch_is_number(v)) return 0;
        RA = ch_f64_to_u64(-ch_u64_to_f64(v));
        NEXT();
    }
L_eq: {
        const int eq = ch_interp_loose_eq(cage, RB, RC);
        if (eq < 0) return 0;
        RA = BOOL((eq != 0) == (ch_pure_op[OP_OF(w)] == CH_OP_EQ));
        NEXT();
    }
L_strict_eq: {
        const uint64_t lb = RB, rb = RC;
        int eq;
        if (ch_is_number(lb) && ch_is_number(rb)) eq = ch_u64_to_f64(lb) == ch_u64_to_f64(rb);
        else if (lb == rb) eq = 1;
        else if (ch_is_string(lb) && ch_is_string(rb)) eq = ch_str_eq_fast(cage, lb, rb);
        else eq = ch_is_cell(lb) && ch_is_cell(rb) && ch_bigint_eq_fast(cage, lb, rb);
        RA = BOOL((eq != 0) == (ch_pure_op[OP_OF(w)] == CH_OP_STRICT_EQ));
        NEXT();
    }
L_not:
    RA = BOOL(!ch_inline_truthy(vm, RB));
    NEXT();
L_jmp:
    ip += SBX_OF(w);
    NEXT();
L_jmp_if: {
        const uint64_t v = RA;
        const int truthy = v == CH_ETAG_TRUE || (v != CH_ETAG_FALSE && ch_inline_truthy(vm, v));
        if (truthy == (ch_pure_op[OP_OF(w)] == CH_OP_JMP_TRUE)) ip += SBX_OF(w);
        NEXT();
    }
L_call_method: {
        /* Math functions with one number. */
        const uint32_t b = B_OF(w) & 15u;
        uint32_t fnOff;
        if (C_OF(w) != 1u || !ch_interp_get_builtin_method_off(vm, cage, vm->picEpoch, r[b], &ics[*ip++ >> 16], &fnOff)) return 0;
        ChCellHeader nh;
        memcpy(&nh, cage + fnOff, sizeof(nh));
        const uint64_t v = r[b + 1u];
        if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u || !ch_is_number(v)) return 0;
        const double x = ch_u64_to_f64(v);
        switch (nh.aux) {
        case CH_NATIVE_FAST_MATH_SQRT: RA = ch_f64_to_u64(sqrt(x)); break;
        case CH_NATIVE_FAST_MATH_ABS: RA = ch_f64_to_u64(fabs(x)); break;
        case CH_NATIVE_FAST_MATH_FLOOR: RA = ch_f64_to_u64(floor(x)); break;
        case CH_NATIVE_FAST_MATH_CEIL: RA = ch_f64_to_u64(ceil(x)); break;
        case CH_NATIVE_FAST_MATH_TRUNC: RA = ch_f64_to_u64(trunc(x)); break;
        default: return 0;
        }
        NEXT();
    }
L_ret:
    *outRet = RA;
    return 1;
L_miss:
    return 0;
#undef NEXT
#undef RA
#undef RB
#undef RC
#undef BOOL
}

/* 1 when ch_interp_eval_pure can run `fm`. Reads canonical code, before chamois_interp_fuse. */
static int ch_interp_classify_pure(const ChFuncMeta *fm) {
    const uint32_t *code = fm->code;
    const uint32_t len = fm->codeLen;
    if (len > 48u || fm->numRegs > CH_PURE_MAX_REGS || fm->numParams > fm->numRegs) return 0;
    uint32_t pc = 0u;
    while (pc < len) {
        const uint32_t w = code[pc], op = OP_OF(w);
        if (op >= CH_OP_COUNT || ch_pure_op[op] == 0u || A_OF(w) >= CH_PURE_MAX_REGS) return 0;
        switch (op) {
        case CH_OP_LOAD_INT: case CH_OP_LOAD_CONST: case CH_OP_RET:
            break;
        case CH_OP_LOAD_STR:
            if (fm->strPool == NULL || BX_OF(w) >= fm->numStrings) return 0;
            break;
        case CH_OP_LOAD_IMM:
            if (B_OF(w) > 3u) return 0;
            break;
        case CH_OP_LOAD_THIS:
            if (B_OF(w) > 1u) return 0;
            break;
        case CH_OP_GET_UPVAL:
            if (B_OF(w) >= fm->numUpvalues) return 0;
            break;
        case CH_OP_JMP: case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE:
            if (SBX_OF(w) < 0 || pc + 1u + (uint32_t)SBX_OF(w) >= len) return 0;
            break;
        case CH_OP_GET_GLOBAL:
        case CH_OP_GET_PROP:
        case CH_OP_CALL_METHOD:
            if (pc + 1u >= len || fm->ics == NULL || (code[pc + 1u] >> 16) >= fm->numIcs) return 0;
            if (op == CH_OP_CALL_METHOD && (C_OF(w) != 1u || B_OF(w) + 1u >= CH_PURE_MAX_REGS)) return 0;
            if (op == CH_OP_GET_PROP && B_OF(w) >= CH_PURE_MAX_REGS) return 0;
            break;
        case CH_OP_MOVE: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_GET_LENGTH: case CH_OP_LOAD_CELL:
            if (B_OF(w) >= CH_PURE_MAX_REGS) return 0;
            break;
        default: /* two operands */
            if (B_OF(w) >= CH_PURE_MAX_REGS || C_OF(w) >= CH_PURE_MAX_REGS) return 0;
            break;
        }
        pc += op == CH_OP_GET_GLOBAL || op == CH_OP_GET_PROP || op == CH_OP_CALL_METHOD ? 2u : 1u;
    }
    return OP_OF(code[len - 1u]) == CH_OP_RET;
}

/* The leaf kinds whose code ch_interp_classify_pure accepts. */
static inline int ch_interp_leaf_is_pure(uint32_t kind) {
    return kind == CH_LEAF_PURE || kind == CH_LEAF_ARG0_GET_PROP ||
           kind == CH_LEAF_ARG_PROP_CMP || kind == CH_LEAF_RET_IMM || kind == CH_LEAF_RET_INT ||
           kind == CH_LEAF_RET_ARG || kind == CH_LEAF_ARG0_STRICT_EQ_IMM || kind == CH_LEAF_ARGS_STRICT_EQ;
}

/* A C builtin calls its callback for many elements. After this many calls that ch_interp_eval_pure
 * could not do, it uses only normal calls. The first normal call fills the property caches. */
#define CH_PURE_MAX_MISSES 3u

/* Calls the closure at clOff (function fnId) from a C builtin without a frame, when possible. Returns 0,
 * with nothing done, when the caller must use ch_interp_call_closure_nested. */
static inline int ch_interp_eval_callback(ChVmState *vm, uint32_t clOff, uint32_t fnId, uint32_t *misses, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    if (*misses >= CH_PURE_MAX_MISSES) return 0;
    const ChFuncMeta *cfm = &vm->funcs[fnId];
    /* Native code is faster for the longer functions. */
    if (__builtin_expect(ch_interp_leaf_is_pure(cfm->leafKind), 1) &&
        (cfm->codeLen <= 16u || (cfm->aotFn == NULL && vm->jitEnabled == 0u)) &&
        __builtin_expect(ch_interp_eval_pure(vm, cfm, clOff, thisVal, args, argc, outRet), 1)) {
        return 1;
    }
    ++*misses;
    return 0;
}
