/*
 * Calls of native functions from compiled code (AOT and JIT).
 *
 * Included privately by Dispatch.c. `chamois_aot_native_table` has one handler for each
 * CH_NATIVE_FAST_* kind, like `ch_tc_bm_table` of the interpreter. The callers have checked that the
 * cell at `fnOff` is a native function without CH_FLAG_JSI_HOST_FN: chamois_aot_call_native_c (here),
 * ch_aot_call_generic_impl, and ch_aot_call_method_impl (AotHelpers.c).
 *
 * A handler does the call completely, in Swift when C cannot do it. It returns the status and writes
 * the result to `out`. `args` are registers of a frame, or other memory that the GC visits.
 *
 * @ref LLP 0003#calls-of-builtins-from-compiled-code -- `fnOff` and `thisVal` are not roots: read them before any allocation
 */

#define CH_AN_PARAMS ChVmState *vm, ChCallFrame *fp, uint32_t fnOff, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
#define CH_AN_ARGS vm, fp, fnOff, thisVal, args, argc, out
#define CH_AN_CALLEE (CH_PTAG_OBJECT | (uint64_t)fnOff)

static inline uint32_t ch_an_kind(const ChVmState *vm, uint32_t fnOff) {
    uint16_t kind;
    memcpy(&kind, vm->cageBase + fnOff + offsetof(ChCellHeader, aux), sizeof(kind));
    return kind;
}

/* Code that pushes a frame for the target of the call (apply, bound functions). */
static inline int ch_an_can_nest(const ChVmState *vm, const ChCallFrame *fp) {
    return fp != NULL && vm->hasFuelLimit == 0 && vm->hostCallDepth < vm->hostCallDepthMax && vm->aotDepth < CH_AOT_MAX_DEPTH;
}

static int32_t ch_an_swift(CH_AN_PARAMS) {
    (void)fp;
    return vm->ops.callNative(vm, CH_AN_CALLEE, thisVal, args, argc, out);
}

/* The kinds that only need ch_interp_call_builtin. It has no safepoint. */
static int32_t ch_an_leaf(CH_AN_PARAMS) {
    if (__builtin_expect(ch_interp_call_builtin(vm, ch_an_kind(vm, fnOff), thisVal, args, argc, out), 1)) return CH_DISPATCH_OK;
    return ch_an_swift(CH_AN_ARGS);
}

static int32_t ch_an_iteration(CH_AN_PARAMS) {
    const uint32_t kind = ch_an_kind(vm, fnOff);
    if (ch_interp_call_builtin(vm, kind, thisVal, args, argc, out)) return CH_DISPATCH_OK;
    if (fp != NULL) {
        const int32_t st = ch_interp_iteration_builtin(vm, fp, vm->curIp, kind, thisVal, args, argc, out);
        if (st != CH_DISPATCH_FALLBACK) return st;
    }
    return ch_an_swift(CH_AN_ARGS);
}

/* A kind with a C function of its own: `call` is not 0 when it did the call and wrote `out`. It has no
 * safepoint, and ch_interp_call_builtin calls the same function for this kind. */
#define CH_AN_CALL(name, call) \
    static int32_t name(CH_AN_PARAMS) { \
        const uint8_t *const cage = vm->cageBase; \
        (void)cage; \
        const uint32_t savedNP = vm->nurseryPtr; \
        *out = CH_ETAG_UNDEFINED; \
        const int ok = (call); \
        if (vm->nurseryPtr != savedNP) CH_MARK_DIRECT_UNSTAMPED(vm); \
        return __builtin_expect(ok, 1) ? CH_DISPATCH_OK : ch_an_swift(CH_AN_ARGS); \
    }
CH_AN_CALL(ch_an_str_slice, ch_interp_string_slice_ascii(vm, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_CALL(ch_an_str_match, ch_interp_string_match_ascii(vm, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_CALL(ch_an_str_trim, ch_interp_string_trim_ascii(vm, thisVal, 3u, out))
CH_AN_CALL(ch_an_str_case, ch_interp_string_case(vm, thisVal, ch_an_kind(vm, fnOff) == CH_NATIVE_FAST_STR_TO_UPPER, out))
CH_AN_CALL(ch_an_array_pop, ch_interp_array_pop(vm, thisVal, out))
CH_AN_CALL(ch_an_array_shift, ch_interp_array_shift(vm, thisVal, out))
CH_AN_CALL(ch_an_array_slice, ch_interp_array_slice(vm, thisVal, args, argc, out))
CH_AN_CALL(ch_an_array_concat, ch_interp_array_concat(vm, thisVal, args, argc, out))
CH_AN_CALL(ch_an_array_join, ch_interp_array_join_ascii(vm, thisVal, args, argc, out))
CH_AN_CALL(ch_an_array_index_of, argc == 1u && ch_interp_array_index_of_fast(vm, thisVal, args[0], out))
CH_AN_CALL(ch_an_array_includes, argc == 1u && ch_interp_array_includes_fast(vm, thisVal, args[0], out))
CH_AN_CALL(ch_an_array_push, argc == 1u ? ch_try_array_append_fast(vm, vm->cageBase, thisVal, args[0], out) : ch_interp_array_push_multi(vm, thisVal, args, argc, out))
CH_AN_CALL(ch_an_has_own_property, argc >= 1u && ch_object_has_own(vm, thisVal, args[0], out))
CH_AN_CALL(ch_an_object_has_own, argc >= 2u && ch_object_has_own(vm, args[0], args[1], out))
CH_AN_CALL(ch_an_object_keys, argc >= 1u && ch_object_keys(vm, args[0], out))
CH_AN_CALL(ch_an_object_values, argc >= 1u && ch_object_values(vm, args[0], out))
CH_AN_CALL(ch_an_object_entries, argc >= 1u && ch_object_entries(vm, args[0], out))
CH_AN_CALL(ch_an_object_assign, argc >= 1u && (*out = args[0], ch_object_assign(vm, args[0], args + 1, argc - 1u)))
CH_AN_CALL(ch_an_object_define_property, ch_object_define_property(vm, args, argc, out, 0))
CH_AN_CALL(ch_an_reflect_define_property, ch_object_define_property(vm, args, argc, out, 1))
CH_AN_CALL(ch_an_object_spread, argc >= 2u && (*out = args[0], ch_object_spread(vm, args[0], args[1])))
CH_AN_CALL(ch_an_object_rest, argc >= 2u && ch_object_rest(vm, args[0], args[1], out))
CH_AN_CALL(ch_an_object_to_string, ch_interp_object_to_string(vm, thisVal, out))
CH_AN_CALL(ch_an_in, argc >= 2u && ch_object_has_property(vm, args[0], args[1], out))
CH_AN_CALL(ch_an_for_in_has, argc >= 2u && ch_interp_for_in_has(vm, args[0], args[1], out))
CH_AN_CALL(ch_an_iter_next, ch_interp_raw_iter_next(vm, thisVal, ch_an_kind(vm, fnOff), out))
CH_AN_CALL(ch_an_tpl_concat, ch_interp_tpl_concat(vm, args, argc, out))
CH_AN_CALL(ch_an_number_ctor, ch_interp_number_ctor(cage, args, argc, out))
CH_AN_CALL(ch_an_coll, ch_interp_coll_op(vm, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_CALL(ch_an_regexp, ch_interp_regexp_test_exec(vm, ch_an_kind(vm, fnOff) == CH_NATIVE_FAST_REGEXP_EXEC, thisVal, args, argc, out))
CH_AN_CALL(ch_an_str_replace, argc >= 2u && ch_interp_str_replace_fast(vm, thisVal, args[0], args[1], out))
#undef CH_AN_CALL

/* A step of `for of` or `yield*` (args: the iterator, `next`, and only for `yield*` the argument of `next`). The
 * steps that get here are those of script iterators and of generators. */
static int32_t ch_an_iter_step(CH_AN_PARAMS) {
    if (argc >= 2u && ch_is_closure(args[1]) && ch_as_ptr(args[1]) != 0u && ch_an_can_nest(vm, fp)) {
        const int32_t st = chamois_aot_call_closure(vm, fp, vm->funcs[fp->fnId].numRegs, ch_as_ptr(args[1]), args[0], args + 2, argc - 2u, out);
        if (__builtin_expect(st == CH_DISPATCH_OK && !ch_is_object_or_closure(*out), 0)) {
            return ch_interp_iter_op(vm, fp, vm->curIp, CH_ITER_OP_BAD_RESULT, *out, 0u, out);
        }
        return st;
    }
    if (fp != NULL && argc >= 2u && ch_interp_native_kind(vm, args[1]) == CH_NATIVE_FAST_GEN_NEXT) {
        uint32_t mode = 0u;
        const uint64_t arg = argc > 2u ? args[2] : CH_ETAG_UNDEFINED;
        const int32_t st = ch_interp_gen_resume(vm, fp, vm->curIp, args[0], 0u, arg, &mode, out);
        if (st != CH_DISPATCH_FALLBACK) return st;
    }
    return ch_an_iteration(CH_AN_ARGS);
}

/* `[]` in a destructuring pattern, a spread, or `for of`: the iterator of an array, else all iterables. */
static int32_t ch_an_get_iter(CH_AN_PARAMS) {
    const uint32_t savedNP = vm->nurseryPtr;
    const int ok = argc >= 1u && ch_interp_get_array_iter(vm, args[0], out);
    if (vm->nurseryPtr != savedNP) CH_MARK_DIRECT_UNSTAMPED(vm);
    return __builtin_expect(ok, 1) ? CH_DISPATCH_OK : ch_an_iteration(CH_AN_ARGS);
}

static int32_t ch_an_iter_close(CH_AN_PARAMS) {
    if (argc < 1u || !ch_interp_array_iter_close(vm, args[0])) return ch_an_iteration(CH_AN_ARGS);
    *out = CH_ETAG_UNDEFINED;
    return CH_DISPATCH_OK;
}

static int32_t ch_an_spread_new(CH_AN_PARAMS) {
    const uint32_t savedNP = vm->nurseryPtr;
    const int ok = argc >= 2u && ch_interp_spread_new(vm, args[0], args[1], out);
    if (vm->nurseryPtr != savedNP) CH_MARK_DIRECT_UNSTAMPED(vm);
    return __builtin_expect(ok, 1) ? CH_DISPATCH_OK : ch_an_iteration(CH_AN_ARGS);
}

/* The most frequent argument is the result. */
#define CH_AN_SAME(name, test) \
    static int32_t name(CH_AN_PARAMS) { \
        if (__builtin_expect(argc == 0u, 0)) return ch_an_leaf(CH_AN_ARGS); \
        const uint64_t v = args[0]; \
        if (__builtin_expect(!(test), 0)) return ch_an_leaf(CH_AN_ARGS); \
        *out = v; \
        return CH_DISPATCH_OK; \
    }
CH_AN_SAME(ch_an_if_string, ch_is_string(v))
CH_AN_SAME(ch_an_if_number_or_string, ch_is_number(v) || ch_is_string(v))
#undef CH_AN_SAME

static int32_t ch_an_regexp_literal(CH_AN_PARAMS) {
    if (__builtin_expect(argc >= 2u && ch_aot_regexp_literal_fast(vm, args[0], args[1], out), 1)) return CH_DISPATCH_OK;
    return ch_an_leaf(CH_AN_ARGS);
}

static int32_t ch_an_plain_array(CH_AN_PARAMS) {
    (void)fp; (void)fnOff; (void)thisVal;
    *out = argc >= 1u && ch_interp_plain_array(vm, args[0]) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return CH_DISPATCH_OK;
}

static int32_t ch_an_is_array(CH_AN_PARAMS) {
    if (__builtin_expect(argc == 0u, 0)) return ch_an_leaf(CH_AN_ARGS);
    const uint64_t v = args[0];
    if (ch_is_object(v)) {
        if (__builtin_expect(ch_as_ptr(v) == 0u || vm->cageBase[ch_as_ptr(v)] != CH_CELL_ARRAY, 0)) return ch_an_leaf(CH_AN_ARGS);
        *out = CH_ETAG_TRUE;
        return CH_DISPATCH_OK;
    }
    *out = CH_ETAG_FALSE;
    return CH_DISPATCH_OK;
}

#define CH_AN_MATH1(name, expr) \
    static int32_t name(CH_AN_PARAMS) { \
        if (__builtin_expect(argc == 0u || !ch_is_number(args[0]), 0)) return ch_an_leaf(CH_AN_ARGS); \
        const double x = ch_u64_to_f64(args[0]); \
        *out = ch_f64_to_u64(expr); \
        return CH_DISPATCH_OK; \
    }
CH_AN_MATH1(ch_an_math_floor, floor(x))
CH_AN_MATH1(ch_an_math_ceil, ceil(x))
CH_AN_MATH1(ch_an_math_trunc, trunc(x))
CH_AN_MATH1(ch_an_math_abs, fabs(x))
CH_AN_MATH1(ch_an_math_sqrt, sqrt(x))
CH_AN_MATH1(ch_an_math_round, ch_js_math_round(x))
#undef CH_AN_MATH1

#define CH_AN_MATH_MINMAX(name, fn) \
    static int32_t name(CH_AN_PARAMS) { \
        if (__builtin_expect(argc == 0u || !ch_is_number(args[0]), 0)) return ch_an_leaf(CH_AN_ARGS); \
        double x = ch_u64_to_f64(args[0]); \
        for (uint32_t i = 1u; i < argc; i++) { \
            if (__builtin_expect(!ch_is_number(args[i]), 0)) return ch_an_leaf(CH_AN_ARGS); \
            x = fn(x, ch_u64_to_f64(args[i])); \
        } \
        *out = ch_f64_to_u64(x); \
        return CH_DISPATCH_OK; \
    }
CH_AN_MATH_MINMAX(ch_an_math_min, ch_js_math_min2)
CH_AN_MATH_MINMAX(ch_an_math_max, ch_js_math_max2)
#undef CH_AN_MATH_MINMAX

/* f.call(thisArg, ...args): the arguments are already one after the other, after `thisArg`. */
static int32_t ch_an_fn_call(CH_AN_PARAMS) {
    const uint32_t target = ch_as_ptr(thisVal);
    const uint64_t callThis = argc != 0u ? args[0] : CH_ETAG_UNDEFINED;
    const uint64_t *const rest = argc != 0u ? args + 1 : args;
    const uint32_t restN = argc != 0u ? argc - 1u : 0u;
    if (__builtin_expect(target != 0u && ch_an_can_nest(vm, fp), 1)) {
        if (ch_is_closure(thisVal)) {
            return chamois_aot_call_closure(vm, fp, vm->funcs[fp->fnId].numRegs, target, callThis, rest, restN, out);
        }
        if (ch_is_object(thisVal)) {
            ChCellHeader th;
            memcpy(&th, vm->cageBase + target, sizeof(th));
            if (th.kind == CH_CELL_NATIVE_FN && (th.flags & CH_FLAG_JSI_HOST_FN) == 0u) {
                return chamois_aot_native_table[th.aux & 0xffu](vm, fp, target, callThis, rest, restN, out);
            }
        }
    }
    return ch_an_leaf(CH_AN_ARGS);
}

/* f.apply(thisArg, list) and Reflect.apply(f, thisArg, list). */
static int32_t ch_an_fn_apply(CH_AN_PARAMS) {
    const uint32_t kind = ch_an_kind(vm, fnOff);
    uint64_t target, thisArg, list;
    const uint64_t *raw;
    uint32_t rawN;
    if (ch_an_can_nest(vm, fp) && ch_interp_apply_parts(kind, thisVal, args, argc, &target, &thisArg, &list, &raw, &rawN)) {
        const uint32_t fnId = ch_aot_ready_closure_fn(vm, target, CH_FLAG_CLASS_CTOR);
        if (fnId == UINT32_MAX) return ch_an_leaf(CH_AN_ARGS);
        uint64_t *const base = fp->regs + vm->funcs[fp->fnId].numRegs;
        if (fp + 1 < vm->frameEnd && base < vm->regEnd) {
            const size_t room = (size_t)(vm->regEnd - base);
            const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
            const uint32_t numRegs = vm->funcs[fnId].numRegs;
            uint32_t n = rawN;
            if (raw != NULL ? rawN <= cap : ch_interp_list_elems(vm, list, base, cap, &n)) {
                const uint32_t extra = n > numRegs ? n : 0u;
                if (base + extra + numRegs <= vm->regEnd) {
                    return ch_interp_call_closure_nested(vm, ch_as_ptr(target), fnId, thisArg, raw != NULL ? raw : base, n, out);
                }
            }
        }
    }
    return ch_an_swift(CH_AN_ARGS);
}

static int32_t ch_an_bound(CH_AN_PARAMS) {
    if (ch_an_can_nest(vm, fp) && vm->boundFnShape != 0) {
        const uint8_t *cage = vm->cageBase;
        uint32_t propsOff;
        memcpy(&propsOff, cage + fnOff + offsetof(ChNativeFnCell, hostId), sizeof(propsOff));
        if (propsOff != 0) {
            ChCellHeader ph;
            memcpy(&ph, cage + propsOff, sizeof(ph));
            if (ph.kind == CH_CELL_OBJECT && ph.extra == vm->boundFnShape && ph.aux > CH_BOUND_SLOT_ARGS) {
                uint32_t sv[3];
                memcpy(sv, cage + propsOff + sizeof(ChObjectCell), sizeof(sv));
                const uint64_t target = ch_unpack_sv(cage, sv[CH_BOUND_SLOT_TARGET]);
                const uint32_t fnId = ch_aot_ready_closure_fn(vm, target, CH_FLAG_CLASS_CTOR);
                uint64_t *const base = fp->regs + vm->funcs[fp->fnId].numRegs;
                if (fnId != UINT32_MAX && fp + 1 < vm->frameEnd && base < vm->regEnd) {
                    const size_t room = (size_t)(vm->regEnd - base);
                    const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
                    uint32_t nb = 0;
                    if (ch_interp_list_elems(vm, ch_unpack_sv(cage, sv[CH_BOUND_SLOT_ARGS]), base, cap, &nb) && argc <= cap - nb) {
                        const uint32_t totalN = nb + argc;
                        const uint32_t numRegs = vm->funcs[fnId].numRegs;
                        const uint32_t extra = totalN > numRegs ? totalN : 0u;
                        if (base + extra + numRegs <= vm->regEnd) {
                            for (uint32_t i = 0; i < argc; i++) base[nb + i] = args[i];
                            return ch_interp_call_closure_nested(vm, ch_as_ptr(target), fnId, ch_unpack_sv(cage, sv[CH_BOUND_SLOT_THIS]), base, totalN, out);
                        }
                    }
                }
            }
        }
    }
    return ch_an_swift(CH_AN_ARGS);
}

static int32_t ch_aot_construct_closure(ChVmState *vm, ChCallFrame *fp, uint64_t target, uint64_t newTarget, const uint64_t *args, uint32_t argc, uint64_t *outRet);

/* `super(...)` and Reflect.construct(...). */
static int32_t ch_an_construct(CH_AN_PARAMS) {
    const uint32_t kind = ch_an_kind(vm, fnOff);
    if (fp != NULL && vm->hasFuelLimit == 0 && vm->gcStress == 0 && vm->hostCallDepth < vm->hostCallDepthMax && argc >= 2u) {
        int32_t st = CH_DISPATCH_FALLBACK;
        if (kind == CH_NATIVE_FAST_CONSTRUCT_FORWARD) {
            st = ch_aot_construct_closure(vm, fp, args[0], args[1], fp->argPtr, fp->argc, out);
        } else if (kind == CH_NATIVE_FAST_CONSTRUCT_ARGS) {
            st = ch_aot_construct_closure(vm, fp, args[0], args[1], argc > 2u ? &args[2] : NULL, argc - 2u, out);
        } else if (ch_is_object(args[1])) {
            uint64_t *const base = fp->regs + vm->funcs[fp->fnId].numRegs;
            if (fp + 1 < vm->frameEnd && base < vm->regEnd) {
                const size_t room = (size_t)(vm->regEnd - base);
                const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
                uint32_t n = 0;
                if (ch_interp_list_elems(vm, args[1], base, cap, &n)) {
                    st = ch_aot_construct_closure(vm, fp, args[0], argc >= 3u ? args[2] : args[0], base, n, out);
                }
            }
        }
        if (st != CH_DISPATCH_FALLBACK) return st;
    }
    return ch_an_swift(CH_AN_ARGS);
}

/* The kinds that run script code or can run a GC. CH_DISPATCH_FALLBACK = nothing is done.
 * `allocates` = the function makes cells without vm->allocFlags. */
#define CH_AN_RUN(name, allocates, call) \
    static int32_t name(CH_AN_PARAMS) { \
        if (__builtin_expect(fp != NULL, 1)) { \
            if (allocates) CH_MARK_DIRECT_UNSTAMPED(vm); \
            const int32_t st = (call); \
            if (st != CH_DISPATCH_FALLBACK) return st; \
        } \
        return ch_an_swift(CH_AN_ARGS); \
    }
CH_AN_RUN(ch_an_gen_method, 1, ch_interp_gen_method(vm, fp, NULL, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_RUN(ch_an_async_gen_next, 1, ch_interp_async_gen_next(vm, fp, NULL, thisVal, args, argc, out))
CH_AN_RUN(ch_an_async_gen_resume, 1, ch_interp_async_gen_resume(vm, fp, NULL, args, argc, out))
CH_AN_RUN(ch_an_async_call_method, 1, ch_interp_async_call_method(vm, fp, NULL, args, argc, out))
CH_AN_RUN(ch_an_array_iter, 1, ch_interp_array_iter(vm, fp, NULL, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_RUN(ch_an_array_sort, 0, ch_interp_array_sort(vm, fp, NULL, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_RUN(ch_an_coll_for_each, 0, ch_interp_coll_for_each(vm, fp, vm->curIp, ch_an_kind(vm, fnOff), thisVal, args, argc, out))
CH_AN_RUN(ch_an_json, 0, ch_interp_json_builtin(vm, fp, vm->curIp, ch_an_kind(vm, fnOff), args, argc, out) ? CH_DISPATCH_OK : CH_DISPATCH_FALLBACK)
#undef CH_AN_RUN

#define L ch_an_leaf
#define L8 L, L, L, L, L, L, L, L
#define L64 L8, L8, L8, L8, L8, L8, L8, L8
_Static_assert(CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT < 256u, "chamois_aot_native_table has one entry for each kind");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winitializer-overrides"
const ChAotNativeFn chamois_aot_native_table[256] = {
    L64, L64, L64, L64,
    [CH_NATIVE_FAST_NONE] = ch_an_swift,
    /* A kind that runs script code, pushes a frame, or can run a GC needs an entry here. */
    [CH_NATIVE_FAST_GEN_NEXT] = ch_an_gen_method,
    [CH_NATIVE_FAST_GEN_RETURN] = ch_an_gen_method,
    [CH_NATIVE_FAST_GEN_THROW] = ch_an_gen_method,
    [CH_NATIVE_FAST_ASYNC_GEN_NEXT] = ch_an_async_gen_next,
    [CH_NATIVE_FAST_ASYNC_GEN_RESUME] = ch_an_async_gen_resume,
    [CH_NATIVE_FAST_ASYNC_CALL_METHOD] = ch_an_async_call_method,
    [CH_NATIVE_FAST_ARRAY_FOR_EACH] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_MAP] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FILTER] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_SOME] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_EVERY] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FIND] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FIND_INDEX] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FIND_LAST] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_REDUCE] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_FLAT_MAP] = ch_an_array_iter,
    [CH_NATIVE_FAST_ARRAY_SORT] = ch_an_array_sort,
    [CH_NATIVE_FAST_ARRAY_TO_SORTED] = ch_an_array_sort,
    [CH_NATIVE_FAST_MAP_FOR_EACH] = ch_an_coll_for_each,
    [CH_NATIVE_FAST_SET_FOR_EACH] = ch_an_coll_for_each,
    [CH_NATIVE_FAST_JSON_PARSE] = ch_an_json,
    [CH_NATIVE_FAST_JSON_STRINGIFY] = ch_an_json,
    [CH_NATIVE_FAST_FN_CALL] = ch_an_fn_call,
    [CH_NATIVE_FAST_FN_APPLY] = ch_an_fn_apply,
    [CH_NATIVE_FAST_REFLECT_APPLY] = ch_an_fn_apply,
    [CH_NATIVE_FAST_BOUND] = ch_an_bound,
    [CH_NATIVE_FAST_CONSTRUCT_ARGS] = ch_an_construct,
    [CH_NATIVE_FAST_CONSTRUCT_FORWARD] = ch_an_construct,
    [CH_NATIVE_FAST_REFLECT_CONSTRUCT] = ch_an_construct,
    [CH_NATIVE_FAST_GET_ITER] = ch_an_get_iter,
    [CH_NATIVE_FAST_ITER_STEP] = ch_an_iter_step,
    [CH_NATIVE_FAST_ITER_STEP_ARG] = ch_an_iter_step,
    [CH_NATIVE_FAST_SPREAD_INTO] = ch_an_iteration,
    [CH_NATIVE_FAST_SPREAD_NEW] = ch_an_spread_new,
    [CH_NATIVE_FAST_OBJ_SPREAD] = ch_an_object_spread,
    [CH_NATIVE_FAST_OBJ_REST] = ch_an_object_rest,
    [CH_NATIVE_FAST_ARRAY_FROM] = ch_an_iteration,
    [CH_NATIVE_FAST_MAKE_GENERATOR] = ch_an_iteration,
    /* Functions without a safepoint. */
    [CH_NATIVE_FAST_MATH_FLOOR] = ch_an_math_floor,
    [CH_NATIVE_FAST_MATH_CEIL] = ch_an_math_ceil,
    [CH_NATIVE_FAST_MATH_TRUNC] = ch_an_math_trunc,
    [CH_NATIVE_FAST_MATH_ABS] = ch_an_math_abs,
    [CH_NATIVE_FAST_MATH_SQRT] = ch_an_math_sqrt,
    [CH_NATIVE_FAST_MATH_ROUND] = ch_an_math_round,
    [CH_NATIVE_FAST_MATH_MIN] = ch_an_math_min,
    [CH_NATIVE_FAST_MATH_MAX] = ch_an_math_max,
    [CH_NATIVE_FAST_NUMBER_CTOR] = ch_an_number_ctor,
    [CH_NATIVE_FAST_TO_STRING] = ch_an_if_string,
    [CH_NATIVE_FAST_TPL_PRIM] = ch_an_if_number_or_string,
    [CH_NATIVE_FAST_TO_PROP_KEY] = ch_an_if_string,
    [CH_NATIVE_FAST_TEMPLATE_CONCAT] = ch_an_tpl_concat,
    [CH_NATIVE_FAST_REGEXP_LITERAL] = ch_an_regexp_literal,
    [CH_NATIVE_FAST_REGEXP_TEST] = ch_an_regexp,
    [CH_NATIVE_FAST_REGEXP_EXEC] = ch_an_regexp,
    [CH_NATIVE_FAST_STR_REPLACE] = ch_an_str_replace,
    [CH_NATIVE_FAST_STR_SLICE] = ch_an_str_slice,
    [CH_NATIVE_FAST_STR_SUBSTRING] = ch_an_str_slice,
    [CH_NATIVE_FAST_STR_SUBSTR] = ch_an_str_slice,
    [CH_NATIVE_FAST_STR_STARTS_WITH] = ch_an_str_match,
    [CH_NATIVE_FAST_STR_ENDS_WITH] = ch_an_str_match,
    [CH_NATIVE_FAST_STR_INCLUDES] = ch_an_str_match,
    [CH_NATIVE_FAST_STR_INDEX_OF] = ch_an_str_match,
    [CH_NATIVE_FAST_STR_TRIM] = ch_an_str_trim,
    [CH_NATIVE_FAST_STR_TO_UPPER] = ch_an_str_case,
    [CH_NATIVE_FAST_STR_TO_LOWER] = ch_an_str_case,
    [CH_NATIVE_FAST_ARRAY_IS_ARRAY] = ch_an_is_array,
    [CH_NATIVE_FAST_PLAIN_ARRAY] = ch_an_plain_array,
    [CH_NATIVE_FAST_ARRAY_PUSH] = ch_an_array_push,
    [CH_NATIVE_FAST_ARRAY_POP] = ch_an_array_pop,
    [CH_NATIVE_FAST_ARRAY_SHIFT] = ch_an_array_shift,
    [CH_NATIVE_FAST_ARRAY_SLICE] = ch_an_array_slice,
    [CH_NATIVE_FAST_ARRAY_CONCAT] = ch_an_array_concat,
    [CH_NATIVE_FAST_ARRAY_JOIN] = ch_an_array_join,
    [CH_NATIVE_FAST_ARRAY_INDEX_OF] = ch_an_array_index_of,
    [CH_NATIVE_FAST_ARRAY_INCLUDES] = ch_an_array_includes,
    [CH_NATIVE_FAST_HAS_OWN_PROPERTY] = ch_an_has_own_property,
    [CH_NATIVE_FAST_OBJECT_HAS_OWN] = ch_an_object_has_own,
    [CH_NATIVE_FAST_OBJECT_KEYS] = ch_an_object_keys,
    [CH_NATIVE_FAST_OBJECT_ASSIGN] = ch_an_object_assign,
    [CH_NATIVE_FAST_OBJECT_DEFINE_PROPERTY] = ch_an_object_define_property,
    [CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY] = ch_an_reflect_define_property,
    [CH_NATIVE_FAST_OBJECT_VALUES] = ch_an_object_values,
    [CH_NATIVE_FAST_OBJECT_ENTRIES] = ch_an_object_entries,
    [CH_NATIVE_FAST_OBJECT_TO_STRING] = ch_an_object_to_string,
    [CH_NATIVE_FAST_IN] = ch_an_in,
    [CH_NATIVE_FAST_FOR_IN_HAS] = ch_an_for_in_has,
    [CH_NATIVE_FAST_ITER_CLOSE] = ch_an_iter_close,
    [CH_NATIVE_FAST_MAP_ITER_NEXT] = ch_an_iter_next,
    [CH_NATIVE_FAST_SET_ITER_NEXT] = ch_an_iter_next,
    [CH_NATIVE_FAST_STRING_ITER_NEXT] = ch_an_iter_next,
    [CH_NATIVE_FAST_MAP_GET] = ch_an_coll,
    [CH_NATIVE_FAST_MAP_HAS] = ch_an_coll,
    [CH_NATIVE_FAST_MAP_SET] = ch_an_coll,
    [CH_NATIVE_FAST_MAP_DELETE] = ch_an_coll,
    [CH_NATIVE_FAST_SET_HAS] = ch_an_coll,
    [CH_NATIVE_FAST_SET_ADD] = ch_an_coll,
    [CH_NATIVE_FAST_SET_DELETE] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKMAP_GET] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKMAP_HAS] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKMAP_SET] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKMAP_DELETE] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKSET_HAS] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKSET_ADD] = ch_an_coll,
    [CH_NATIVE_FAST_WEAKSET_DELETE] = ch_an_coll,
};
#pragma clang diagnostic pop
#undef L
#undef L8
#undef L64

/* ChVmState.aotCallNative: a call of any value. */
static int32_t chamois_aot_call_native_c(ChVmState *vm, ChCallFrame *fp, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    const uint32_t off = ch_as_ptr(callee);
    if (ch_is_object(callee) && off != 0u) {
        ChCellHeader hdr;
        memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_NATIVE_FN) {
            if ((hdr.flags & CH_FLAG_JSI_HOST_FN) == 0) {
                return chamois_aot_native_table[hdr.aux & 0xffu](vm, fp, off, thisVal, args, argc, outRet);
            }
            if (vm->jsiHostCallFast != NULL && hdr.aux != CH_JSI_FN_AUX_CLASS && hdr.extra < vm->jsiHostFnCount) {
                void *ctx = vm->jsiHostFnCtxs[hdr.extra];
                if (ctx != NULL) return vm->jsiHostCallFast(vm, ctx, thisVal, args, argc, outRet);
            }
        }
    } else if (ch_is_closure(callee) && ch_an_can_nest(vm, fp)) {
        const uint32_t fnId = ch_aot_ready_closure_fn(vm, callee, CH_FLAG_CLASS_CTOR);
        if (fnId != UINT32_MAX) {
            const uint32_t numRegs = vm->funcs[fnId].numRegs;
            const uint32_t extra = argc > numRegs ? argc : 0u;
            const uint64_t *const base = fp->regs + vm->funcs[fp->fnId].numRegs;
            if (fp + 1 < vm->frameEnd && base + extra + numRegs <= vm->regEnd) {
                return ch_interp_call_closure_nested(vm, off, fnId, thisVal, args, argc, outRet);
            }
        }
    }
    return vm->ops.callNative(vm, callee, thisVal, args, argc, outRet);
}

/* ch_an_eval_getter works for functions with at most this many words of code. */
#define CH_AN_GETTER_MAX_WORDS 6u

/* The value of a small getter without a frame: `return this.x`, and the getters of module exports (`() => variable`,
 * for captured and global variables). Returns 0, with nothing done, when the caller must call the getter. */
static int ch_an_eval_getter(const ChVmState *vm, uint64_t getterVal, uint64_t recv, uint64_t *outVal) {
    if (ch_interp_eval_getter(vm, getterVal, recv, outVal)) return 1;
    const uint8_t *const cage = vm->cageBase;
    if (__builtin_expect(vm->hasFuelLimit != 0u || (vm->debugFlags & 3u) != 0u || !ch_is_closure(getterVal), 0)) {
        return 0;
    }
    const uint32_t clOff = ch_as_ptr(getterVal);
    if (__builtin_expect(clOff == 0u, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + clOff, sizeof(hdr));
    if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0u ||
                         (hdr.extra & CH_UNMAT_FN_BIT) != 0u ||
                         hdr.extra >= vm->numFuncs, 0)) {
        return 0;
    }
    const ChFuncMeta *gfm = &vm->funcs[hdr.extra];
    if (__builtin_expect(gfm->pad1 != (uint16_t)vm->padFast ||
                         gfm->code == NULL ||
                         (gfm->pad0 & CH_FUNC_FLAG_COLD) != 0u ||
                         gfm->codeLen < 2u || gfm->codeLen > CH_AN_GETTER_MAX_WORDS, 0)) {
        return 0;
    }
    const uint32_t *code = gfm->code;
    const uint32_t w0 = code[0];
    const uint32_t op0 = w0 & 0xffu;
    if (op0 == CH_OP_GET_UPVAL) {
        const uint32_t uvIdx = (w0 >> 16) & 0xffu;
        if (uvIdx >= hdr.aux) return 0;
        const uint32_t dst0 = (w0 >> 8) & 0xffu;
        const uint32_t w1 = code[1];
        const uint32_t op1 = w1 & 0xffu;
        if (op1 == CH_OP_RET && ((w1 >> 8) & 0xffu) == dst0) {
            uint32_t sv;
            memcpy(&sv, cage + clOff + sizeof(ChClosureCell) + (size_t)uvIdx * 4u, 4);
            *outVal = ch_aot_unpack_sv(cage, sv);
            return 1;
        }
        if (gfm->codeLen >= 3u && op1 == CH_OP_LOAD_CELL && ((w1 >> 16) & 0xffu) == dst0) {
            const uint32_t w2 = code[2];
            if ((w2 & 0xffu) == CH_OP_RET && ((w2 >> 8) & 0xffu) == ((w1 >> 8) & 0xffu)) {
                uint32_t uvSv;
                memcpy(&uvSv, cage + clOff + sizeof(ChClosureCell) + (size_t)uvIdx * 4u, 4);
                if (__builtin_expect((uvSv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
                    const uint32_t cellOff = uvSv & ~7u;
                    if (cellOff != 0u) {
                        uint32_t slotSv;
                        memcpy(&slotSv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
                        if (__builtin_expect(slotSv != CH_SV_EMPTY, 1)) {
                            *outVal = ch_aot_unpack_sv(cage, slotSv);
                            return 1;
                        }
                    }
                }
            }
        }
        return 0;
    }
    if (op0 == CH_XOP_UPVAL_LOAD_CELL && gfm->codeLen >= 3u) {
        const uint32_t uvIdx = (w0 >> 16) & 0xffu;
        if (uvIdx >= hdr.aux) return 0;
        const uint32_t w1 = code[1];
        const uint32_t w2 = code[2];
        if ((w2 & 0xffu) == CH_OP_RET && ((w2 >> 8) & 0xffu) == ((w1 >> 8) & 0xffu)) {
            uint32_t uvSv;
            memcpy(&uvSv, cage + clOff + sizeof(ChClosureCell) + (size_t)uvIdx * 4u, 4);
            if (__builtin_expect((uvSv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
                const uint32_t cellOff = uvSv & ~7u;
                if (cellOff != 0u) {
                    uint32_t slotSv;
                    memcpy(&slotSv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
                    if (__builtin_expect(slotSv != CH_SV_EMPTY, 1)) {
                        *outVal = ch_aot_unpack_sv(cage, slotSv);
                        return 1;
                    }
                }
            }
        }
        return 0;
    }
    if (op0 == CH_OP_GET_GLOBAL && gfm->codeLen >= 3u && gfm->ics != NULL) {
        const uint32_t dst0 = (w0 >> 8) & 0xffu;
        const uint32_t w2 = code[2];
        if ((w2 & 0xffu) == CH_OP_RET && ((w2 >> 8) & 0xffu) == dst0) {
            const uint32_t gic = code[1] >> 16;
            if (gic < gfm->numIcs) {
                return ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &gfm->ics[gic], outVal);
            }
        }
    }
    return 0;
}

/* The value that the JS getter `getter` gives for `recv`, for a property read of compiled code. ch_an_eval_getter
 * needs the bytecode of the getter, and a getter that so far ran only as native code has none: a small one gets it
 * here, for the next reads.
 * @ref LLP 0003#getters -- which getters run without a frame, and where */
int32_t chamois_aot_call_getter(ChVmState *vm, ChCallFrame *fp, uint64_t getter, uint64_t recv, uint64_t *outVal) {
    if (!ch_is_closure(getter) || !ch_an_can_nest(vm, fp)) return chamois_aot_call_native_c(vm, fp, getter, recv, NULL, 0u, outVal);
    uint32_t fnId;
    memcpy(&fnId, vm->cageBase + ch_as_ptr(getter) + offsetof(ChCellHeader, extra), 4);
    if (fnId < vm->numFuncs && vm->funcs[fnId].codeLen <= CH_AN_GETTER_MAX_WORDS) {
        if (ch_an_eval_getter(vm, getter, recv, outVal)) return CH_DISPATCH_OK;
        if (vm->funcs[fnId].aotFn != NULL && vm->funcs[fnId].code == chamois_interp_prep_stub_ptr() && vm->funcs[fnId].pad1 == (uint16_t)vm->padFast) {
            // @ref LLP 0002#jit-helper-arguments -- a helper argument is a copy that the GC does not update
            uint64_t roots[2] = { getter, recv };
            ChRootBlock block = { vm->cRootChain, roots, 2u, 0u };
            vm->cRootChain = &block;
            const int32_t st = vm->ops.prepareFunc(vm, fnId, 1u);
            vm->cRootChain = block.prev;
            if (st != CH_DISPATCH_OK) return st;
            getter = roots[0];
            recv = roots[1];
        }
    }
    return chamois_aot_call_closure(vm, fp, vm->funcs[fp->fnId].numRegs, ch_as_ptr(getter), recv, NULL, 0u, outVal);
}

/* The getters `Map.prototype.size` and `Set.prototype.size`, for the property reads of compiled code. */
int chamois_coll_size(const ChVmState *vm, uint32_t getterId, uint64_t recv, uint64_t *out) {
    return ch_interp_coll_size(vm, getterId, recv, out);
}

#undef CH_AN_PARAMS
#undef CH_AN_ARGS
#undef CH_AN_CALLEE
