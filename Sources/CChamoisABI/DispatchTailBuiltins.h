/*
 * Calls of native functions in the tail-call interpreter (CH_XOP_CALL_METHOD_BUILTIN,
 * CH_XOP_CALL_THIS_BUILTIN, CH_XOP_CALL_BUILTIN, and tail calls).
 *
 * Included privately by DispatchTail.h. `ch_tc_x_call_method_builtin` finds the function through the
 * property cache of the site, puts its cage offset into vm->tcCallee, and goes to the handler of its
 * CH_NATIVE_FAST_* kind in `ch_tc_bm_table`. Each of these handlers is a tail callee with the same
 * nine registers: `w` is still the CALL_METHOD instruction and `ip` its extension word. A handler
 * that cannot do the call goes to ch_tc_bm_native, which calls the function in all cases.
 *
 * The other calls have the function in a register and no extension word. They use the same handlers:
 * `ip` is then the word before the next instruction, and `w` has the register before the arguments.
 * That register has `this`, or the function itself for a call without `this` (CH_TC_CALLEE_NO_THIS).
 *
 * @ref LLP 0003#builtin-method-dispatch -- vm->tcCallee is not a root: read it before any allocation
 */

static const ChTcHandler ch_tc_bm_table[256];

/* Bit 0 of vm->tcCallee: `this` is undefined, and the register for `this` has the function. A handler
 * that reads this register directly must accept no native function in it. */
#define CH_TC_CALLEE_NO_THIS 1u
#define CH_TC_BM_CALLEE (vm->tcCallee & ~CH_TC_CALLEE_NO_THIS)
#define CH_TC_BM_THIS (regs[B_OF(w)])
#define CH_TC_BM_THIS_OR_UNDEFINED ((vm->tcCallee & CH_TC_CALLEE_NO_THIS) != 0u ? CH_ETAG_UNDEFINED : CH_TC_BM_THIS)
#define CH_TC_BM_ARGS (&regs[(uint32_t)B_OF(w) + 1u])
/* The CH_NATIVE_FAST_* kind of the function. */
#define CH_TC_BM_KIND ((uint32_t)*(const uint16_t *)(cage + CH_TC_BM_CALLEE + offsetof(ChCellHeader, aux)))
#define CH_TC_BM_RET(v) do { \
    regs[A_OF(w)] = (v); \
    ip++; \
    CH_TC_DISPATCH(); \
} while (0)

/* Reads the function from the slot `sv` of its holder and goes to the handler of its kind. */
#define CH_TC_BM_ENTER(sv) do { \
    const uint32_t _sv = (sv); \
    if (__builtin_expect((_sv & CH_STAG_MASK) != CH_STAG_OBJECT || _sv == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow); \
    uint32_t _fh; \
    memcpy(&_fh, cage + _sv, 4); \
    if (__builtin_expect((_fh & (0xffu | ((uint32_t)CH_FLAG_JSI_HOST_FN << 8))) != CH_CELL_NATIVE_FN, 0)) CH_TC_TAIL(ch_tc_call_method_slow); \
    vm->tcCallee = _sv; \
    CH_MUSTTAIL return ch_tc_bm_table[(_fh >> 16) & 0xffu](CH_TC_ARGS); \
} while (0)

/* Probes all 4 entries of the cache for a builtin method without swapping live polymorphic entries.
 * Only promotes a hit to entries[0] when entries[0] is stale (different epoch) or when both entries
 * are CH_PIC_OWN_INLINE (e.g. `Math` after a lazy property transition, where the old shape is dead).
 * An own inline entry is correct in all epochs, because its shape has the slot, so it gets the
 * current epoch here. */
static CH_NOINLINE int ch_tc_builtin_method_off_any(const ChVmState *vm, const uint8_t *cage, uint64_t recv, ChPic4 *ic, uint32_t *outFnOff) {
    const uint32_t epoch = vm->picEpoch;
    const uint32_t own = (epoch << 8) | CH_PIC_OWN_INLINE;
    if ((ic->entries[0].kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) ic->entries[0].kindEpoch = own;
    if (ch_interp_get_builtin_method_off_entry(vm, cage, epoch, recv, &ic->entries[0], outFnOff)) return 1;
    const uint32_t ke0 = ic->entries[0].kindEpoch;
    const int e0Stale = ((ke0 >> 8) != epoch);
    const int e0Own = ((ke0 & 0xffu) == CH_PIC_OWN_INLINE);
    for (uint32_t i = 1u; i < 4u; i++) {
        const uint32_t ki = ic->entries[i].kindEpoch & 0xffu;
        if (ki == CH_PIC_EMPTY) return 0;
        if (ki == CH_PIC_OWN_INLINE) ic->entries[i].kindEpoch = own;
        if (ch_interp_get_builtin_method_off_entry(vm, cage, epoch, recv, &ic->entries[i], outFnOff)) {
            if (e0Stale || (e0Own && ki == CH_PIC_OWN_INLINE)) {
                const ChPicEntry tmp = ic->entries[0];
                ic->entries[0] = ic->entries[i];
                ic->entries[i] = tmp;
            }
            return 1;
        }
    }
    return 0;
}

/* The receivers and property caches that ch_tc_x_call_method_builtin does not read itself. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin_general(CH_TC_PARAMS) {
    uint32_t fnOff;
    if (__builtin_expect(!ch_tc_builtin_method_off_any(vm, cage, CH_TC_BM_THIS, &ics[ip[0] >> 16], &fnOff), 0)) {
        CH_TC_TAIL(ch_tc_call_method_slow);
    }
    CH_TC_BM_ENTER(fnOff);
}

/* Function.prototype methods (call, apply, bind) on closures and native functions, out-of-line from
 * ch_tc_x_call_method_builtin so the common Array/String/Object/RegExp dispatch tree stays compact. */
static CH_NOINLINE CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin_fn_proto(CH_TC_PARAMS) {
    const uint64_t recv = CH_TC_BM_THIS;
    const ChPicEntry *const e0 = &ics[ip[0] >> 16].entries[0];
    const uint32_t kind = e0->kindEpoch & 0xffu;
    const uint32_t holder = vm->functionProto;
    if (__builtin_expect(holder == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    if (kind == CH_PIC_CLOSURE_PROTO_INLINE) {
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(!ch_is_closure(recv) || off == 0u || holder != e0->aux, 0)) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (__builtin_expect(cl.pad != 0u || (cl.header.extra & CH_UNMAT_FN_BIT) != 0u, 0)) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
        const ChFuncMeta *const cfm = &vm->funcs[cl.header.extra];
        if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
                (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast, 0)) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
    } else {
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(!ch_is_object(recv) || off == 0u, 0)) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
                (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                nf.hostId != 0u || nf.header.extra != e0->aux, 0)) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
    }
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) {
        CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
    }
    uint32_t idx = e0->slot, sv;
    if (__builtin_expect(idx < ho.header.aux, 1)) {
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)idx * 4u, 4);
        CH_TC_BM_ENTER(sv);
    }
    idx -= ho.header.aux;
    if (__builtin_expect(ho.overflow == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    uint32_t olen;
    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(idx >= olen, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
    CH_TC_BM_ENTER(sv);
}

/* A method that is not on the first prototype: `next` of a generator, methods of typed arrays, methods of a
 * subclass of Map. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin_deep(CH_TC_PARAMS) {
    const uint64_t recv = CH_TC_BM_THIS;
    const ChPicEntry *const e0 = &ics[ip[0] >> 16].entries[0];
    const uint32_t off = ch_as_ptr(recv);
    if (__builtin_expect(!ch_is_object(recv) || off == 0u, 0)) CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || oc.header.extra != e0->shapeId || oc.proto == 0u || oc.proto != e0->aux, 0)) {
        CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
    }
    uint32_t holder = oc.proto, hops = e0->slot >> 16, sv;
    do {
        memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(holder == 0u, 0)) CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
    } while (--hops != 0u);
    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)(e0->slot & 0xffffu) * 4u, 4);
    CH_TC_BM_ENTER(sv);
}

// @ref LLP 0003#pic-invalidation-and-epochs -- Quickened C builtin method dispatch without bouncing through ch_tc_call_method_slow
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_method_builtin(CH_TC_PARAMS) {
    if (__builtin_expect(ics == NULL || vm->hasFuelLimit != 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    const uint64_t recv = CH_TC_BM_THIS;
    const ChPicEntry *e0 = &ics[ip[0] >> 16].entries[0];
    const uint32_t kind = e0->kindEpoch ^ (vm->picEpoch << 8);
    uint32_t holder, sv;
    if (kind == CH_PIC_OWN_INLINE || kind == CH_PIC_OWN_OVERFLOW) {
        /* A function of a namespace object (Math, JSON, Number, Object, ...). */
        holder = ch_as_ptr(recv);
        if (__builtin_expect(!ch_is_object(recv) || holder == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    } else {
        if (kind == CH_PIC_STRING_PROTO_INLINE) {
            if (__builtin_expect(!ch_is_string(recv), 0)) CH_TC_TAIL(ch_tc_call_method_slow);
            holder = vm->stringProto;
        } else if (kind == CH_PIC_ARRAY_PROTO_INLINE) {
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(!ch_is_object(recv) || off == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
            ChArrayCell ac;
            memcpy(&ac, cage + off, sizeof(ac));
            if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u, 0)) {
                CH_TC_TAIL(ch_tc_call_method_slow);
            }
            holder = ac.proto;
        } else if (kind == CH_PIC_FN_OWN_INLINE) {
            /* A static function of a native constructor (Object.keys, Array.isArray, ...). */
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(!ch_is_object(recv) || off == 0u, 0)) CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
            ChNativeFnCell nf;
            memcpy(&nf, cage + off, sizeof(nf));
            if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN || (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u || nf.hostId == 0u, 0)) {
                CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
            }
            holder = nf.hostId;
            goto L_holder;
        } else if (kind == CH_PIC_PROTO_INLINE) {
            /* A method of a collection, a RegExp, a promise, ... */
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(!ch_is_object(recv) || off == 0u, 0)) CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(oc));
            if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || oc.header.extra != e0->shapeId || oc.proto == 0u || oc.proto != e0->aux, 0)) {
                CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
            }
            memcpy(&sv, cage + oc.proto + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            CH_TC_BM_ENTER(sv);
        } else if (kind == CH_PIC_CLOSURE_PROTO_INLINE || kind == CH_PIC_NATIVE_PROTO_INLINE) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_fn_proto);
        } else if (kind == CH_PIC_PROTO_DEEP_INLINE && (e0->slot >> 16) != 0u) {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_deep);
        } else {
            CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
        }
        if (__builtin_expect(holder == 0u || holder != e0->aux, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    }
L_holder:;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) CH_TC_TAIL(ch_tc_x_call_method_builtin_general);
    /* An own overflow entry has the index in the overflow array, a prototype entry has the slot. */
    uint32_t idx = e0->slot;
    if (kind != CH_PIC_OWN_OVERFLOW) {
        if (__builtin_expect(idx < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)idx * 4u, 4);
            CH_TC_BM_ENTER(sv);
        }
        idx -= ho.header.aux;
    }
    if (__builtin_expect(ho.overflow == 0u, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    uint32_t olen;
    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(idx >= olen, 0)) CH_TC_TAIL(ch_tc_call_method_slow);
    memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
    CH_TC_BM_ENTER(sv);
}

/* CALL_THIS and TAIL_CALL with a native function: the register after the function has `this`. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_this_builtin(CH_TC_PARAMS) {
    const uint64_t callee = CH_TC_BM_THIS;
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(vm->hasFuelLimit != 0u || !ch_is_object(callee) || off == 0u, 0)) CH_TC_TAIL(ch_tc_call_this_slow);
    uint32_t fh;
    memcpy(&fh, cage + off, 4);
    if (__builtin_expect((fh & (0xffu | ((uint32_t)CH_FLAG_JSI_HOST_FN << 8))) != CH_CELL_NATIVE_FN, 0)) CH_TC_TAIL(ch_tc_call_this_slow);
    vm->tcCallee = off;
    w += 1u << 16;
    ip--;
    CH_MUSTTAIL return ch_tc_bm_table[(fh >> 16) & 0xffu](CH_TC_ARGS);
}

/* CALL with a native function: `this` is undefined. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_x_call_builtin(CH_TC_PARAMS) {
    const uint64_t callee = CH_TC_BM_THIS;
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(vm->hasFuelLimit != 0u || !ch_is_object(callee) || off == 0u, 0)) CH_TC_TAIL(ch_tc_call_slow);
    uint32_t fh;
    memcpy(&fh, cage + off, 4);
    if (__builtin_expect((fh & (0xffu | ((uint32_t)CH_FLAG_JSI_HOST_FN << 8))) != CH_CELL_NATIVE_FN, 0)) CH_TC_TAIL(ch_tc_call_slow);
    vm->tcCallee = off | CH_TC_CALLEE_NO_THIS;
    ip--;
    CH_MUSTTAIL return ch_tc_bm_table[(fh >> 16) & 0xffu](CH_TC_ARGS);
}

/* Continues in the frame that a C function pushed above `fp`. */
#define CH_TC_BM_ENTER_FRAME() do { \
    fp = fp + 1; \
    vm->fp = fp; \
    cage = vm->cageBase; \
    fm = &vm->funcs[fp->fnId]; \
    ip = fm->code; \
    regs = fp->regs; \
    ics = fm->ics; \
    CH_TC_DISPATCH(); \
} while (0)

/* Calls a native function that has no handler here, and all calls that a handler did not do. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_native(CH_TC_PARAMS) {
    const uint64_t callee = CH_PTAG_OBJECT | (uint64_t)CH_TC_BM_CALLEE;
    const uint8_t dst = A_OF(w);
    ip++;
    uint64_t out = CH_ETAG_UNDEFINED;
    const int32_t st = ch_interp_call_native(vm, fp, ip, ics, callee, CH_TC_BM_THIS_OR_UNDEFINED, CH_TC_BM_ARGS, C_OF(w), dst, &out);
    if (__builtin_expect(st == CH_INTERP_FRAME_PUSHED, 0)) CH_TC_BM_ENTER_FRAME();
    CH_TC_HANDLE_STATUS(st);
    CH_TC_RELOAD_SLOW();
    regs[dst] = out;
    CH_TC_DISPATCH();
}

/* Builtins that ch_interp_call_builtin does without a safepoint. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_leaf(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_interp_call_builtin(vm, CH_TC_BM_KIND, CH_TC_BM_THIS_OR_UNDEFINED, CH_TC_BM_ARGS, C_OF(w), &out), 0)) {
        CH_TC_TAIL(ch_tc_bm_native);
    }
    CH_TC_BM_RET(out);
}

/* A handler for one or more kinds with a C function of their own: `call` is not 0 when it did the call
 * and wrote `out`. It has no safepoint. */
#define CH_TC_BM_CALL(name, call) \
    static CH_TC_ALIGN CH_PRESERVE_NONE int32_t name(CH_TC_PARAMS) { \
        const uint32_t argc = C_OF(w); \
        const uint64_t *const args = CH_TC_BM_ARGS; \
        (void)argc; (void)args; \
        uint64_t out = CH_ETAG_UNDEFINED; \
        CH_MARK_DIRECT_UNSTAMPED(vm); \
        if (__builtin_expect(!(call), 0)) CH_TC_TAIL(ch_tc_bm_native); \
        CH_TC_BM_RET(out); \
    }
/* Strings: a receiver that is not a string has no fast path. */
CH_TC_BM_CALL(ch_tc_bm_str_slice, ch_interp_string_slice_ascii(vm, CH_TC_BM_KIND, CH_TC_BM_THIS, args, argc, &out))
CH_TC_BM_CALL(ch_tc_bm_str_match, ch_interp_string_match_ascii(vm, CH_TC_BM_KIND, CH_TC_BM_THIS, args, argc, &out))
/* Arrays: a receiver that is not an array has no fast path. */
CH_TC_BM_CALL(ch_tc_bm_array_pop, ch_interp_array_pop(vm, CH_TC_BM_THIS, &out))
CH_TC_BM_CALL(ch_tc_bm_array_slice, ch_interp_array_slice(vm, CH_TC_BM_THIS, args, argc, &out))
CH_TC_BM_CALL(ch_tc_bm_array_shift, ch_interp_array_shift(vm, CH_TC_BM_THIS, &out))
CH_TC_BM_CALL(ch_tc_bm_array_unshift, ch_interp_array_unshift(vm, CH_TC_BM_THIS, args, argc, &out))
CH_TC_BM_CALL(ch_tc_bm_array_splice, ch_interp_array_splice(vm, CH_TC_BM_THIS, args, argc, &out))
/* Functions that do not use `this`. */
CH_TC_BM_CALL(ch_tc_bm_object_keys, argc >= 1u && ch_object_keys(vm, args[0], &out))
CH_TC_BM_CALL(ch_tc_bm_object_values, argc >= 1u && ch_object_values(vm, args[0], &out))
CH_TC_BM_CALL(ch_tc_bm_object_entries, argc >= 1u && ch_object_entries(vm, args[0], &out))
CH_TC_BM_CALL(ch_tc_bm_object_assign, argc >= 1u && (out = args[0], ch_object_assign(vm, args[0], args + 1, argc - 1u)))
CH_TC_BM_CALL(ch_tc_bm_define_property, ch_object_define_property(vm, args, argc, &out, CH_TC_BM_KIND == CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY))
CH_TC_BM_CALL(ch_tc_bm_object_spread, argc >= 2u && (out = args[0], ch_object_spread(vm, args[0], args[1])))
CH_TC_BM_CALL(ch_tc_bm_object_rest, argc >= 2u && ch_object_rest(vm, args[0], args[1], &out))
CH_TC_BM_CALL(ch_tc_bm_in, argc >= 2u && ch_object_has_property(vm, args[0], args[1], &out))
CH_TC_BM_CALL(ch_tc_bm_for_in_has, argc >= 2u && ch_interp_for_in_has(vm, args[0], args[1], &out))
CH_TC_BM_CALL(ch_tc_bm_plain_array, (out = argc >= 1u && ch_interp_plain_array(vm, args[0]) ? CH_ETAG_TRUE : CH_ETAG_FALSE, 1))
CH_TC_BM_CALL(ch_tc_bm_spread_new, argc >= 2u && ch_interp_spread_new(vm, args[0], args[1], &out))
CH_TC_BM_CALL(ch_tc_bm_spread_into, argc >= 3u && (out = args[0], ch_interp_spread_array(vm, out, args[1], ch_interp_spread_reserve(args[2]))))
CH_TC_BM_CALL(ch_tc_bm_tpl_concat, ch_interp_tpl_concat(vm, args, argc, &out))
#undef CH_TC_BM_CALL

/* __ch_to_string(v), __ch_tpl_prim(v), and __ch_to_prop_key(v) return the most frequent argument as
 * it is. */
#define CH_TC_BM_SAME(name, test) \
    static CH_TC_ALIGN CH_PRESERVE_NONE int32_t name(CH_TC_PARAMS) { \
        const uint64_t v = CH_TC_BM_ARGS[0]; \
        if (__builtin_expect(C_OF(w) == 0u || !(test), 0)) CH_TC_TAIL(ch_tc_bm_leaf); \
        CH_TC_BM_RET(v); \
    }
CH_TC_BM_SAME(ch_tc_bm_if_string, ch_is_string(v))
CH_TC_BM_SAME(ch_tc_bm_if_number_or_string, ch_is_number(v) || ch_is_string(v))
#undef CH_TC_BM_SAME

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_number_ctor(CH_TC_PARAMS) {
    if (C_OF(w) != 0u && ch_is_number(CH_TC_BM_ARGS[0])) CH_TC_BM_RET(CH_TC_BM_ARGS[0]);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_interp_number_ctor(cage, CH_TC_BM_ARGS, C_OF(w), &out), 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

/* A RegExp literal whose compiled form is in the cache (it stamps vm->allocFlags on its cell). */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_regexp_literal(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(C_OF(w) < 2u || !ch_aot_regexp_literal_fast(vm, CH_TC_BM_ARGS[0], CH_TC_BM_ARGS[1], &out), 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    CH_TC_BM_RET(out);
}

/* `f.apply(...)`, `Reflect.apply(...)`, and calls of bound functions, for a function in bytecode. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_apply(CH_TC_PARAMS) {
    const uint32_t kind = CH_TC_BM_KIND;
    const ChCallFrame *const nxt = kind == CH_NATIVE_FAST_BOUND
        ? ch_interp_bound_frame(vm, fp, ip + 1, ics, CH_TC_BM_CALLEE, CH_TC_BM_ARGS, C_OF(w), A_OF(w))
        : ch_interp_apply_frame(vm, fp, ip + 1, ics, kind, CH_TC_BM_THIS_OR_UNDEFINED, CH_TC_BM_ARGS, C_OF(w), A_OF(w));
    if (__builtin_expect(nxt == NULL, 0)) {
        /* The target can be a builtin with a C function, such as in Math.max(...list). */
        uint64_t out = CH_ETAG_UNDEFINED;
        CH_MARK_DIRECT_UNSTAMPED(vm);
        if (kind != CH_NATIVE_FAST_BOUND &&
            ch_interp_call_builtin(vm, kind, CH_TC_BM_THIS_OR_UNDEFINED, CH_TC_BM_ARGS, C_OF(w), &out)) {
            CH_TC_BM_RET(out);
        }
        CH_TC_TAIL(ch_tc_bm_native);
    }
    CH_TC_BM_ENTER_FRAME();
}

/* `it.next(v)` of a generator: the step runs in a frame above this one. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_gen_next(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_gen_frame(vm, fp, regs + fm->numRegs, ip + 1, ics, CH_TC_BM_THIS_OR_UNDEFINED, 0u,
                                             C_OF(w) != 0u ? CH_TC_BM_ARGS[0] : CH_ETAG_UNDEFINED, A_OF(w), 0u) == NULL, 0)) {
        CH_TC_TAIL(ch_tc_bm_native);
    }
    CH_TC_BM_ENTER_FRAME();
}

/* The other calls that resume a generator. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_gen(CH_TC_PARAMS) {
    if (__builtin_expect(ch_interp_gen_builtin_frame(vm, fp, ip + 1, ics, CH_TC_BM_KIND, CH_TC_BM_THIS_OR_UNDEFINED, CH_TC_BM_ARGS, C_OF(w), A_OF(w)) == NULL, 0)) {
        CH_TC_TAIL(ch_tc_bm_leaf);
    }
    CH_TC_BM_ENTER_FRAME();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_iter_close(CH_TC_PARAMS) {
    if (__builtin_expect(C_OF(w) == 0u || !ch_interp_array_iter_close(vm, CH_TC_BM_ARGS[0]), 0)) CH_TC_TAIL(ch_tc_bm_gen);
    CH_TC_BM_RET(CH_ETAG_UNDEFINED);
}

/* The iterator of an object that is no array, Map, or Set. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_get_iter_general(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    const uint8_t dst = A_OF(w);
    const int32_t st = C_OF(w) != 0u ? ch_interp_get_iterator_general(vm, fp, ip + 1, CH_TC_BM_ARGS[0], &out) : CH_DISPATCH_FALLBACK;
    if (st == CH_DISPATCH_FALLBACK) CH_TC_TAIL(ch_tc_bm_native);
    ip++;
    CH_TC_HANDLE_STATUS(st);
    CH_TC_RELOAD_SLOW();
    regs[dst] = out;
    CH_TC_DISPATCH();
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_get_iter(CH_TC_PARAMS) {
    uint64_t out;
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (__builtin_expect(C_OF(w) == 0u || !ch_interp_get_array_iter(vm, CH_TC_BM_ARGS[0], &out), 0)) CH_TC_TAIL(ch_tc_bm_get_iter_general);
    CH_TC_BM_RET(out);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_make_generator(CH_TC_PARAMS) {
    uint64_t out;
    if (__builtin_expect(ch_interp_make_generator(vm, fp, CH_TC_BM_ARGS, C_OF(w), &out) != CH_DISPATCH_OK, 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

/* `super(...)` and `Reflect.construct(...)`. The frame can need a GC, which moves the function, so this
 * is only for calls that have the function in a register. */
static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_construct(CH_TC_PARAMS) {
    if (__builtin_expect((vm->tcCallee & CH_TC_CALLEE_NO_THIS) == 0u, 0)) CH_TC_TAIL(ch_tc_bm_native);
    const uint32_t kind = CH_TC_BM_KIND;
    const int direct = kind == CH_NATIVE_FAST_CONSTRUCT_FORWARD ? 2 : (kind == CH_NATIVE_FAST_CONSTRUCT_ARGS ? 1 : 0);
    if (__builtin_expect(ch_interp_reflect_construct_frame(vm, fp, ip + 1, ics, CH_TC_BM_ARGS, C_OF(w), A_OF(w), direct) != NULL, 1)) {
        CH_TC_BM_ENTER_FRAME();
    }
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    ics = fm->ics;
    vm->tcCallee = ch_as_ptr(CH_TC_BM_THIS) | CH_TC_CALLEE_NO_THIS;
    CH_TC_TAIL(ch_tc_bm_native);
}

/* `s.charCodeAt(i)` and `s.charAt(i)`: the byte at a number index of an ASCII string, or -1 for all
 * other receivers, arguments, and positions. */
static inline __attribute__((always_inline)) int32_t ch_tc_ascii_byte_at(const uint8_t *cage, uint64_t recv, uint32_t argc, uint64_t pos) {
    if (__builtin_expect(!ch_is_string(recv) || argc == 0u || !ch_is_number(pos), 0)) return -1;
    const uint32_t off = ch_as_ptr(recv);
    if (__builtin_expect(off == 0u, 0)) return -1;
    ChCellHeader h;
    memcpy(&h, cage + off, sizeof(h));
    const double d = ch_u64_to_f64(pos);
    if (__builtin_expect((h.flags & CH_FLAG_ASCII) == 0u || !(d >= 0.0 && d < (double)h.extra), 0)) return -1;
    const uint8_t *bytes = cage + off + sizeof(ChStringInlineCell);
    if (h.kind != CH_CELL_STRING_INLINE) {
        if (h.kind != CH_CELL_STRING_EXT) return -1;
        memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
        if (__builtin_expect(bytes == NULL, 0)) return -1;
    }
    return bytes[(uint32_t)d];
}

static inline __attribute__((always_inline)) int32_t ch_tc_utf16_cached_unit_at(const ChVmState *vm, uint64_t recv, uint32_t argc, uint64_t pos) {
    if (__builtin_expect(argc == 0u || !ch_is_number(pos), 0)) return -1;
    const uint16_t *units = NULL;
    uint32_t uLen = 0u;
    if (__builtin_expect(vm->utf16CacheKey[0] == recv && vm->utf16CacheBuf[0] != NULL, 1)) {
        units = vm->utf16CacheBuf[0];
        uLen = vm->utf16CacheLen[0];
    } else if (vm->utf16CacheKey[1] == recv && vm->utf16CacheBuf[1] != NULL) {
        units = vm->utf16CacheBuf[1];
        uLen = vm->utf16CacheLen[1];
    } else {
        return -1;
    }
    const double d = ch_u64_to_f64(pos);
    if (__builtin_expect(!(d >= 0.0 && d < (double)uLen), 0)) return -1;
    return (int32_t)units[(uint32_t)d];
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_char_code_at_slow(CH_TC_PARAMS) {
    uint64_t out;
    if (ch_string_char_code_at_c(vm, CH_TC_BM_THIS, C_OF(w) > 0u ? CH_TC_BM_ARGS[0] : CH_ETAG_UNDEFINED, &out)) {
        CH_TC_BM_RET(out);
    }
    CH_TC_TAIL(ch_tc_bm_leaf);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_char_code_at_utf16(CH_TC_PARAMS) {
    const int32_t c = ch_tc_utf16_cached_unit_at(vm, CH_TC_BM_THIS, C_OF(w), CH_TC_BM_ARGS[0]);
    if (__builtin_expect(c < 0, 0)) CH_TC_TAIL(ch_tc_bm_char_code_at_slow);
    CH_TC_BM_RET(ch_f64_to_u64_nonan((double)c));
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_char_at_slow(CH_TC_PARAMS) {
    uint64_t out;
    if (ch_string_char_at_c(vm, CH_TC_BM_THIS, C_OF(w) > 0u ? CH_TC_BM_ARGS[0] : CH_ETAG_UNDEFINED, 0, &out)) {
        CH_TC_BM_RET(out);
    }
    CH_TC_TAIL(ch_tc_bm_leaf);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_char_at_utf16(CH_TC_PARAMS) {
    const int32_t c = ch_tc_utf16_cached_unit_at(vm, CH_TC_BM_THIS, C_OF(w), CH_TC_BM_ARGS[0]);
    if (__builtin_expect(c >= 0, 1)) {
        const uint64_t v = ch_tc_utf16_unit_to_str(vm, cage, (uint32_t)c);
        if (__builtin_expect(v != 0u, 1)) CH_TC_BM_RET(v);
    }
    CH_TC_TAIL(ch_tc_bm_char_at_slow);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_char_code_at(CH_TC_PARAMS) {
    const int32_t c = ch_tc_ascii_byte_at(cage, CH_TC_BM_THIS, C_OF(w), CH_TC_BM_ARGS[0]);
    if (__builtin_expect(c < 0, 0)) CH_TC_TAIL(ch_tc_bm_char_code_at_utf16);
    CH_TC_BM_RET(ch_f64_to_u64_nonan((double)c));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_char_at(CH_TC_PARAMS) {
    const int32_t c = ch_tc_ascii_byte_at(cage, CH_TC_BM_THIS, C_OF(w), CH_TC_BM_ARGS[0]);
    if (__builtin_expect(c < 0 || c >= 128 || vm->asciiCharStrings == NULL, 0)) CH_TC_TAIL(ch_tc_bm_char_at_utf16);
    const uint64_t v = vm->asciiCharStrings[c];
    if (__builtin_expect(v == 0u, 0)) CH_TC_TAIL(ch_tc_bm_char_at_slow);
    CH_TC_BM_RET(v);
}

#define CH_TC_BM_MATH1(name, expr) \
    static CH_TC_ALIGN CH_PRESERVE_NONE int32_t name(CH_TC_PARAMS) { \
        const uint64_t a = CH_TC_BM_ARGS[0]; \
        if (__builtin_expect(C_OF(w) == 0u || !ch_is_number(a), 0)) CH_TC_TAIL(ch_tc_bm_leaf); \
        const double x = ch_u64_to_f64(a); \
        CH_TC_BM_RET(ch_f64_to_u64(expr)); \
    }
CH_TC_BM_MATH1(ch_tc_bm_math_floor, floor(x))
CH_TC_BM_MATH1(ch_tc_bm_math_ceil, ceil(x))
CH_TC_BM_MATH1(ch_tc_bm_math_trunc, trunc(x))
CH_TC_BM_MATH1(ch_tc_bm_math_abs, fabs(x))
CH_TC_BM_MATH1(ch_tc_bm_math_sqrt, sqrt(x))
CH_TC_BM_MATH1(ch_tc_bm_math_round, ch_js_math_round(x))
CH_TC_BM_MATH1(ch_tc_bm_math_clz32, ch_js_math_clz32(x))
#undef CH_TC_BM_MATH1

/* Numbers that are not NaN. For equal numbers the sign of zero decides: Math.min(0, -0) is -0. */
#define CH_TC_BM_MINMAX(name, op, zeroOp) \
    static CH_TC_ALIGN CH_PRESERVE_NONE int32_t name(CH_TC_PARAMS) { \
        const uint32_t n = C_OF(w); \
        const uint64_t *const args = CH_TC_BM_ARGS; \
        if (__builtin_expect(n < 2u, 0)) CH_TC_TAIL(ch_tc_bm_leaf); \
        uint64_t best = args[0]; \
        uint32_t i = 1u; \
        do { \
            /* A value that is not a number is a NaN in this comparison. */ \
            const uint64_t b = args[i]; \
            const double x = ch_u64_to_f64(best), y = ch_u64_to_f64(b); \
            if (y op x) { \
                best = b; \
            } else if (__builtin_expect(!(x op y), 0)) { \
                if (__builtin_expect(x != y, 0)) CH_TC_TAIL(ch_tc_bm_leaf); \
                best = best zeroOp b; \
            } \
        } while (__builtin_expect(++i < n, 0)); \
        CH_TC_BM_RET(best); \
    }
CH_TC_BM_MINMAX(ch_tc_bm_math_min, <, |)
CH_TC_BM_MINMAX(ch_tc_bm_math_max, >, &)
#undef CH_TC_BM_MINMAX

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_math_imul(CH_TC_PARAMS) {
    const uint64_t a = CH_TC_BM_ARGS[0], b = CH_TC_BM_ARGS[1];
    if (__builtin_expect(C_OF(w) < 2u || !ch_is_number(a) || !ch_is_number(b), 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    CH_TC_BM_RET(ch_f64_to_u64_nonan(ch_js_math_imul(ch_u64_to_f64(a), ch_u64_to_f64(b))));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_math_pow(CH_TC_PARAMS) {
    const uint64_t a = CH_TC_BM_ARGS[0], b = CH_TC_BM_ARGS[1];
    if (__builtin_expect(C_OF(w) < 2u || !ch_is_number(a) || !ch_is_number(b), 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    CH_TC_BM_RET(ch_f64_to_u64(ch_js_math_pow(ch_u64_to_f64(a), ch_u64_to_f64(b))));
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_array_is_array(CH_TC_PARAMS) {
    if (__builtin_expect(C_OF(w) == 0u, 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    const uint64_t v = CH_TC_BM_ARGS[0];
    if (!ch_is_object(v)) CH_TC_BM_RET(CH_ETAG_FALSE);
    if (__builtin_expect(ch_as_ptr(v) == 0u || cage[ch_as_ptr(v)] != CH_CELL_ARRAY, 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    CH_TC_BM_RET(CH_ETAG_TRUE);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_array_push(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(C_OF(w) != 1u, 0)) CH_TC_TAIL(ch_tc_bm_leaf);
    if (__builtin_expect(!ch_try_array_append_fast(vm, cage, CH_TC_BM_THIS, CH_TC_BM_ARGS[0], &out), 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

/* get, has, set, add, and delete of Map, Set, WeakMap, and WeakSet. */
static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_coll(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_interp_coll_op(vm, CH_TC_BM_KIND, CH_TC_BM_THIS, CH_TC_BM_ARGS, C_OF(w), &out), 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

static CH_TC_ALIGN CH_PRESERVE_NONE int32_t ch_tc_bm_fn_call(CH_TC_PARAMS) {
    const uint64_t target = CH_TC_BM_THIS;
    const uint8_t reg = B_OF(w), argc = C_OF(w);
    const uint64_t callThis = argc >= 1u ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
    const uint8_t callArgStart = argc >= 1u ? (uint8_t)(reg + 2u) : (uint8_t)(reg + 1u);
    const uint8_t callArgc = argc >= 1u ? (uint8_t)(argc - 1u) : 0u;
    const uint32_t off = ch_as_ptr(target);
    if (__builtin_expect(off == 0u, 0)) CH_TC_TAIL(ch_tc_bm_native);
    if (ch_is_closure(target)) {
        const uint8_t dst = A_OF(w);
        CH_TC_PUSH_CLOSURE_OFF_FAST_NOLEAF(off, callThis, dst, callArgStart, callArgc, ip + 1, ch_tc_bm_native);
    }
    if (ch_is_object(target)) {
        ChCellHeader th;
        memcpy(&th, cage + off, sizeof(th));
        uint64_t out = CH_ETAG_UNDEFINED;
        if (th.kind == CH_CELL_NATIVE_FN && (th.flags & CH_FLAG_JSI_HOST_FN) == 0u && ch_is_direct_interp_builtin_kind(th.aux) &&
            __builtin_expect(ch_interp_call_builtin(vm, th.aux, callThis, &regs[callArgStart], callArgc, &out), 1)) {
            CH_TC_BM_RET(out);
        }
    }
    CH_TC_TAIL(ch_tc_bm_native);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_regexp_test(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_interp_regexp_test_exec_ex(vm, 0, 0, CH_TC_BM_THIS, CH_TC_BM_ARGS, C_OF(w), &out), 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_regexp_exec(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_interp_regexp_test_exec_ex(vm, 1, 0, CH_TC_BM_THIS, CH_TC_BM_ARGS, C_OF(w), &out), 0)) CH_TC_TAIL(ch_tc_bm_native);
    CH_TC_BM_RET(out);
}

static CH_NOINLINE CH_PRESERVE_NONE int32_t ch_tc_bm_str_replace(CH_TC_PARAMS) {
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(C_OF(w) < 2u || !ch_interp_str_replace_fast_ex(vm, 0, CH_TC_BM_THIS, CH_TC_BM_ARGS[0], CH_TC_BM_ARGS[1], &out), 0)) {
        CH_TC_TAIL(ch_tc_bm_native);
    }
    CH_TC_BM_RET(out);
}

#define L ch_tc_bm_leaf
#define N ch_tc_bm_native
#define L8 L, L, L, L, L, L, L, L
#define L64 L8, L8, L8, L8, L8, L8, L8, L8
_Static_assert(CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT < 256u, "ch_tc_bm_table has one entry for each kind");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winitializer-overrides"
static const ChTcHandler ch_tc_bm_table[256] = {
    L64, L64, L64, L64,
    /* These need the general call: it runs script code, pushes a frame, or can run a GC. */
    [CH_NATIVE_FAST_NONE] = N,
    [CH_NATIVE_FAST_GEN_NEXT] = ch_tc_bm_gen_next,
    [CH_NATIVE_FAST_GEN_RETURN] = ch_tc_bm_gen,
    [CH_NATIVE_FAST_GEN_THROW] = ch_tc_bm_gen,
    [CH_NATIVE_FAST_ITER_STEP] = ch_tc_bm_gen,
    [CH_NATIVE_FAST_ITER_STEP_ARG] = ch_tc_bm_gen,
    [CH_NATIVE_FAST_MAKE_GENERATOR] = ch_tc_bm_make_generator,
    [CH_NATIVE_FAST_ASYNC_GEN_NEXT] = N,
    [CH_NATIVE_FAST_ASYNC_GEN_RESUME] = N,
    [CH_NATIVE_FAST_ASYNC_CALL_METHOD] = N,
    [CH_NATIVE_FAST_ARRAY_FOR_EACH] = N,
    [CH_NATIVE_FAST_ARRAY_MAP] = N,
    [CH_NATIVE_FAST_ARRAY_FILTER] = N,
    [CH_NATIVE_FAST_ARRAY_SOME] = N,
    [CH_NATIVE_FAST_ARRAY_EVERY] = N,
    [CH_NATIVE_FAST_ARRAY_FIND] = N,
    [CH_NATIVE_FAST_ARRAY_FIND_INDEX] = N,
    [CH_NATIVE_FAST_ARRAY_FIND_LAST] = N,
    [CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX] = N,
    [CH_NATIVE_FAST_ARRAY_REDUCE] = N,
    [CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT] = N,
    [CH_NATIVE_FAST_ARRAY_FLAT_MAP] = N,
    [CH_NATIVE_FAST_MAP_FOR_EACH] = N,
    [CH_NATIVE_FAST_SET_FOR_EACH] = N,
    [CH_NATIVE_FAST_JSON_PARSE] = N,
    [CH_NATIVE_FAST_JSON_STRINGIFY] = N,
    [CH_NATIVE_FAST_ARRAY_SORT] = N,
    [CH_NATIVE_FAST_ARRAY_TO_SORTED] = N,
    [CH_NATIVE_FAST_FN_APPLY] = ch_tc_bm_apply,
    [CH_NATIVE_FAST_REFLECT_APPLY] = ch_tc_bm_apply,
    [CH_NATIVE_FAST_BOUND] = ch_tc_bm_apply,
    [CH_NATIVE_FAST_CONSTRUCT_ARGS] = ch_tc_bm_construct,
    [CH_NATIVE_FAST_CONSTRUCT_FORWARD] = ch_tc_bm_construct,
    [CH_NATIVE_FAST_REFLECT_CONSTRUCT] = ch_tc_bm_construct,
    [CH_NATIVE_FAST_FN_CALL] = ch_tc_bm_fn_call,
    [CH_NATIVE_FAST_MATH_FLOOR] = ch_tc_bm_math_floor,
    [CH_NATIVE_FAST_MATH_CEIL] = ch_tc_bm_math_ceil,
    [CH_NATIVE_FAST_MATH_TRUNC] = ch_tc_bm_math_trunc,
    [CH_NATIVE_FAST_MATH_ABS] = ch_tc_bm_math_abs,
    [CH_NATIVE_FAST_MATH_SQRT] = ch_tc_bm_math_sqrt,
    [CH_NATIVE_FAST_MATH_MIN] = ch_tc_bm_math_min,
    [CH_NATIVE_FAST_MATH_MAX] = ch_tc_bm_math_max,
    [CH_NATIVE_FAST_MATH_IMUL] = ch_tc_bm_math_imul,
    [CH_NATIVE_FAST_MATH_ROUND] = ch_tc_bm_math_round,
    [CH_NATIVE_FAST_MATH_CLZ32] = ch_tc_bm_math_clz32,
    [CH_NATIVE_FAST_MATH_POW] = ch_tc_bm_math_pow,
    [CH_NATIVE_FAST_NUMBER_CTOR] = ch_tc_bm_number_ctor,
    [CH_NATIVE_FAST_TO_STRING] = ch_tc_bm_if_string,
    [CH_NATIVE_FAST_TPL_PRIM] = ch_tc_bm_if_number_or_string,
    [CH_NATIVE_FAST_TO_PROP_KEY] = ch_tc_bm_if_string,
    [CH_NATIVE_FAST_TEMPLATE_CONCAT] = ch_tc_bm_tpl_concat,
    [CH_NATIVE_FAST_REGEXP_LITERAL] = ch_tc_bm_regexp_literal,
    [CH_NATIVE_FAST_STR_SLICE] = ch_tc_bm_str_slice,
    [CH_NATIVE_FAST_STR_SUBSTRING] = ch_tc_bm_str_slice,
    [CH_NATIVE_FAST_STR_SUBSTR] = ch_tc_bm_str_slice,
    [CH_NATIVE_FAST_STR_STARTS_WITH] = ch_tc_bm_str_match,
    [CH_NATIVE_FAST_STR_ENDS_WITH] = ch_tc_bm_str_match,
    [CH_NATIVE_FAST_STR_INCLUDES] = ch_tc_bm_str_match,
    [CH_NATIVE_FAST_STR_INDEX_OF] = ch_tc_bm_str_match,
    [CH_NATIVE_FAST_ARRAY_POP] = ch_tc_bm_array_pop,
    [CH_NATIVE_FAST_ARRAY_SLICE] = ch_tc_bm_array_slice,
    [CH_NATIVE_FAST_ARRAY_SHIFT] = ch_tc_bm_array_shift,
    [CH_NATIVE_FAST_ARRAY_UNSHIFT] = ch_tc_bm_array_unshift,
    [CH_NATIVE_FAST_ARRAY_SPLICE] = ch_tc_bm_array_splice,
    [CH_NATIVE_FAST_OBJECT_KEYS] = ch_tc_bm_object_keys,
    [CH_NATIVE_FAST_OBJECT_VALUES] = ch_tc_bm_object_values,
    [CH_NATIVE_FAST_OBJECT_ENTRIES] = ch_tc_bm_object_entries,
    [CH_NATIVE_FAST_OBJECT_ASSIGN] = ch_tc_bm_object_assign,
    [CH_NATIVE_FAST_OBJECT_DEFINE_PROPERTY] = ch_tc_bm_define_property,
    [CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY] = ch_tc_bm_define_property,
    [CH_NATIVE_FAST_IN] = ch_tc_bm_in,
    [CH_NATIVE_FAST_FOR_IN_HAS] = ch_tc_bm_for_in_has,
    [CH_NATIVE_FAST_GET_ITER] = ch_tc_bm_get_iter,
    [CH_NATIVE_FAST_PLAIN_ARRAY] = ch_tc_bm_plain_array,
    [CH_NATIVE_FAST_SPREAD_INTO] = ch_tc_bm_spread_into,
    [CH_NATIVE_FAST_SPREAD_NEW] = ch_tc_bm_spread_new,
    [CH_NATIVE_FAST_OBJ_SPREAD] = ch_tc_bm_object_spread,
    [CH_NATIVE_FAST_OBJ_REST] = ch_tc_bm_object_rest,
    [CH_NATIVE_FAST_ITER_CLOSE] = ch_tc_bm_iter_close,
    [CH_NATIVE_FAST_STR_CHAR_CODE_AT] = ch_tc_bm_char_code_at,
    [CH_NATIVE_FAST_STR_CHAR_AT] = ch_tc_bm_char_at,
    [CH_NATIVE_FAST_ARRAY_IS_ARRAY] = ch_tc_bm_array_is_array,
    [CH_NATIVE_FAST_ARRAY_PUSH] = ch_tc_bm_array_push,
    [CH_NATIVE_FAST_MAP_GET] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_MAP_HAS] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_MAP_SET] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_MAP_DELETE] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_SET_HAS] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_SET_ADD] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_SET_DELETE] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKMAP_GET] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKMAP_HAS] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKMAP_SET] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKMAP_DELETE] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKSET_HAS] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKSET_ADD] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_WEAKSET_DELETE] = ch_tc_bm_coll,
    [CH_NATIVE_FAST_REGEXP_TEST] = ch_tc_bm_regexp_test,
    [CH_NATIVE_FAST_REGEXP_EXEC] = ch_tc_bm_regexp_exec,
    [CH_NATIVE_FAST_STR_REPLACE] = ch_tc_bm_str_replace,
};
#pragma clang diagnostic pop
#undef L
#undef N
#undef L8
#undef L64
#undef CH_TC_CALLEE_NO_THIS
#undef CH_TC_BM_CALLEE
#undef CH_TC_BM_KIND
#undef CH_TC_BM_THIS_OR_UNDEFINED
#undef CH_TC_BM_ENTER_FRAME
#undef CH_TC_BM_THIS
#undef CH_TC_BM_ARGS
#undef CH_TC_BM_RET
#undef CH_TC_BM_ENTER
