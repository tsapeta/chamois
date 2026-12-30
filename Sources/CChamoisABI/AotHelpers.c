/*
 * Chamois Shared Out-of-Line AOT Helpers (AotHelpers.c)
 *
 * Compiled once as part of CChamoisABI (-O3 -ffp-contract=off -fno-fast-math)
 * and exposed to generated AOT dylibs via ChVmState.aotHelpers.
 *
 * Keeps cold PIC / megamorphic / element / collection / string / instanceof
 * helpers and generic CALL / CONSTRUCT / GET_PROP / SET_PROP slow dispatchers
 * out of every emitted AOT .c and .dylib, cutting emitted C11 size, dylib
 * footprint, and Clang compile time while keeping hot inline paths intact.
 */

#include "DispatchABI.h"
#include "ShapeStore.h"
#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif
#include <stdatomic.h>
#include <stdlib.h>

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_get_global_cold_impl(
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    return ch_pic_get_global_fast(cage, epoch, globalOff, globalLexOff, ic, outVal);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_concat_str_fast_impl(
    ChVmState *vm,
    uint64_t lhs,
    uint64_t rhs,
    uint64_t *outVal
) {
    return ch_concat_str_fast(vm, lhs, rhs, outVal);
}

/* Calls the function in bytecode at `clOff` with `args` on a new frame above `fp`, whose function has
 * `nregs` registers. `args` stay the arguments that the callee can read, so they are registers of `fp`. */
static inline __attribute__((always_inline)) int32_t ch_aot_closure_call(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint32_t clOff,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + clOff, sizeof(hdr));
    uint32_t calleeFnId = hdr.extra;
    if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0 ||
                         (calleeFnId & CH_UNMAT_FN_BIT) != 0 ||
                         calleeFnId >= vm->numFuncs ||
                         vm->funcs[calleeFnId].pad1 != (uint16_t)vm->padFast, 0)) {
        vm->fp = fp;
        calleeFnId = chamois_aot_prepare_callee(vm, &clOff, &thisVal);
        if (calleeFnId == UINT32_MAX) {
            return ch_slow_call_native(vm, CH_PTAG_CLOSURE | (uint64_t)clOff, thisVal, args, argc, outRet);
        }
    }
    ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    ChCallFrame *nxt = fp + 1;
    uint64_t *newRegs = fp->regs + nregs;
    if (__builtin_expect(nxt >= vm->frameEnd || newRegs + cfm->numRegs > vm->regEnd, 0)) {
        vm->fp = fp;
        return vm->ops.stackOverflow(vm);
    }
    ChAotRegFn rfn = vm->funcAotRegFns != NULL ? vm->funcAotRegFns[calleeFnId] : NULL;
    if (rfn != NULL && argc <= 4u && __builtin_expect(vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {
        vm->fp = fp;
        uint64_t a0 = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
        uint64_t a1 = argc > 1u ? args[1] : CH_ETAG_UNDEFINED;
        uint64_t a2 = argc > 2u ? args[2] : CH_ETAG_UNDEFINED;
        uint64_t a3 = argc > 3u ? args[3] : CH_ETAG_UNDEFINED;
        ChAotRegRet rr = rfn(
            vm,
            newRegs,
            ((uint64_t)calleeFnId << 32) | (uint64_t)clOff,
            thisVal,
            a0, a1, a2, a3
        );
        *outRet = rr.val;
        return rr.status;
    }
    uint32_t copyN = argc < cfm->numRegs ? argc : cfm->numRegs;
    for (uint32_t i = 0; i < copyN; i++) {
        newRegs[i] = args[i];
    }
    if (cfm->numRegs > copyN) {
        ch_fill_undefined_regs(newRegs + copyN, cfm->numRegs - copyN);
    }
    nxt->regs = newRegs;
    nxt->argPtr = args;
    nxt->fnId = calleeFnId;
    nxt->closure = clOff;
    nxt->thisVal = thisVal;
    nxt->newTarget = CH_ETAG_UNDEFINED;
    nxt->argc = (uint16_t)argc;
    nxt->tryDepth = 0;
    nxt->pad = 0;
    nxt->savedIp = NULL;
    vm->fp = nxt;
    int32_t st;
    if (cfm->aotFn == NULL && __builtin_expect(vm->jitEnabled != 0u, 0)) {
        chamois_jit_record_event(vm, calleeFnId, CH_DEBUG_EVENT_CALL);
        cfm = &vm->funcs[calleeFnId];
    }
    if (cfm->aotFn != NULL && __builtin_expect(vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {
        vm->aotDepth++;
        st = cfm->aotFn(vm, nxt, outRet);
        vm->aotDepth--;
    } else {
        st = ch_slow_dispatch_interpreted(vm, nxt, outRet);
    }
    vm->fp = fp;
    return st;
}

CH_NOINLINE int32_t chamois_aot_call_closure(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint32_t clOff,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    return ch_aot_closure_call(vm, fp, nregs, clOff, thisVal, args, argc, outRet);
}

/* A call of any value: a closure, a native function, or a value that is not a function. */
static inline __attribute__((always_inline)) int32_t ch_aot_value_call(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint64_t callee,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    const uint32_t off = ch_as_ptr(callee);
    if (__builtin_expect(ch_is_closure(callee), 1)) {
        return ch_aot_closure_call(vm, fp, nregs, off, thisVal, args, argc, outRet);
    }
    if (__builtin_expect(ch_is_object(callee) && off != 0u, 1)) {
        ChCellHeader hdr;
        memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
        if (__builtin_expect(hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0u, 1)) {
            return chamois_aot_native_table[hdr.aux & 0xffu](vm, fp, off, thisVal, args, argc, outRet);
        }
    }
    return vm->aotCallNative(vm, fp, callee, thisVal, args, argc, outRet);
}

static CH_NOINLINE CH_PRESERVE_MOST int32_t ch_aot_call_generic_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint64_t callee,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    return ch_aot_value_call(vm, fp, nregs, callee, thisVal, args, argc, outRet);
}

static CH_NOINLINE CH_PRESERVE_MOST int32_t ch_aot_construct_generic_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    uint32_t nregs,
    uint64_t ctor,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outRet
) {
    if (__builtin_expect(ch_is_closure(ctor) && vm->hasFuelLimit == 0 &&
                         vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {
        uint32_t clOff = ch_as_ptr(ctor);
        if (__builtin_expect(clOff != 0, 1)) {
            uint8_t *cage = vm->cageBase;
            ChClosureCell cl;
            memcpy(&cl, cage + clOff, sizeof(cl));
            if (__builtin_expect((cl.header.flags & CH_FLAG_NON_CTOR) == 0 &&
                                 (cl.header.extra & CH_UNMAT_FN_BIT) == 0 &&
                                 cl.header.extra < vm->numFuncs, 1)) {
                uint32_t calleeFnId = cl.header.extra;
                const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
                if (__builtin_expect(cfm->pad1 == (uint16_t)vm->padFast, 1)) {
                    const int isDerived = (cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0;
                    if (isDerived || (vm->gcStress == 0 && cl.env != 0)) {
                        uint32_t cRegs = cfm->numRegs;
                        uint32_t extra = argc > cRegs ? argc : 0u;
                        ChCallFrame *nxt = fp + 1;
                        uint64_t *base = fp->regs + nregs;
                        uint64_t *newRegs = base + extra;
                        uint32_t cap = isDerived ? 0u : ch_ctor_inline_cap(vm, cfm, clOff);
                        uint32_t objSize = isDerived ? 0u : (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
                        uint32_t objOff = vm->nurseryPtr;
                        if (__builtin_expect(nxt < vm->frameEnd &&
                                             newRegs + cRegs <= vm->regEnd &&
                                             (isDerived || (objOff + objSize <= vm->nurseryEnd &&
                                                            objOff + objSize >= objOff)), 1)) {
                            if (!isDerived) {
                                vm->nurseryPtr = objOff + objSize;
                                ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, cl.env };
                                memcpy(cage + objOff, &oc, sizeof(oc));
                                ch_fill_undefined_slots(cage + objOff + sizeof(ChObjectCell), cap);
                            }
                            if (__builtin_expect(extra != 0, 0)) {
                                for (uint32_t i = 0; i < argc; i++) base[i] = args[i];
                            }
                            uint32_t copyN = argc < cRegs ? argc : cRegs;
                            for (uint32_t i = 0; i < copyN; i++) newRegs[i] = args[i];
                            if (cRegs > copyN) ch_fill_undefined_regs(newRegs + copyN, cRegs - copyN);
                            nxt->regs = newRegs;
                            nxt->argPtr = extra != 0 ? base : (argc > 0 ? args : newRegs);
                            nxt->fnId = calleeFnId;
                            nxt->closure = clOff;
                            nxt->thisVal = isDerived ? CH_ETAG_UNDEFINED : (CH_PTAG_OBJECT | (uint64_t)objOff);
                            nxt->newTarget = ctor;
                            nxt->argc = (uint16_t)argc;
                            nxt->tryDepth = 0;
                            nxt->pad = 0;
                            nxt->savedIp = NULL;
                            vm->fp = nxt;
                            uint64_t ret = CH_ETAG_UNDEFINED;
                            int32_t st;
                            if (cfm->aotFn == NULL && __builtin_expect(vm->jitEnabled != 0u, 0)) {
                                chamois_jit_record_event(vm, calleeFnId, CH_DEBUG_EVENT_CALL);
                                cfm = &vm->funcs[calleeFnId];
                            }
                            if (cfm->aotFn != NULL) {
                                vm->aotDepth++;
                                st = cfm->aotFn(vm, nxt, &ret);
                                vm->aotDepth--;
                            } else {
                                st = ch_slow_dispatch_interpreted(vm, nxt, &ret);
                            }
                            uint64_t instVal = nxt->thisVal;
                            vm->fp = fp;
                            if (__builtin_expect(st == CH_DISPATCH_OK, 1)) {
                                if (ch_is_object(ret) || ch_is_closure(ret)) {
                                    *outRet = ret;
                                } else if (isDerived) {
                                    return vm->ops.derivedCtorReturn(vm, ret);
                                } else {
                                    *outRet = instVal;
                                }
                            }
                            return st;
                        }
                    }
                }
            }
        }
    } else if (ch_is_object(ctor) && vm->hasFuelLimit == 0 && vm->gcStress == 0) {
        uint32_t cOff = ch_as_ptr(ctor);
        if (cOff != 0) {
            uint8_t *cage = vm->cageBase;
            ChCellHeader hdr;
            memcpy(&hdr, cage + cOff, sizeof(hdr));
            const int isNative = hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0;
            if (isNative && hdr.aux == CH_NATIVE_FAST_PROMISE_CTOR) {
                const int32_t st = ch_promise_construct(vm, fp, cOff, args, argc, outRet);
                if (st != CH_DISPATCH_FALLBACK) return st;
            } else if (isNative && hdr.aux != CH_NATIVE_FAST_NONE && ch_coll_construct(vm, hdr.aux, cOff, args, argc, outRet)) {
                return CH_DISPATCH_OK;
            }
            if (isNative && hdr.extra == vm->arrayCtorNativeId && vm->arrayProto != 0 && vm->arrayCtorNativeId != UINT32_MAX && argc <= 1u) {
                uint32_t initLen = 0u, cap = 4u;
                int ok = 1;
                if (argc == 1u) {
                    if (ch_is_number(args[0])) {
                        double d = ch_u64_to_f64(args[0]);
                        if (d >= 0.0 && d <= 1024.0 && (double)(uint32_t)d == d) {
                            initLen = (uint32_t)d;
                            cap = initLen > 4u ? initLen : 4u;
                        } else {
                            ok = 0;
                        }
                    } else {
                        ok = 0;
                    }
                }
                if (ok) {
                    uint32_t arrSize = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
                    uint32_t storSize = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~7u);
                    uint32_t totalSize = arrSize + storSize;
                    uint32_t arrOff = vm->nurseryPtr;
                    if (arrOff + totalSize <= vm->nurseryEnd && arrOff + totalSize >= arrOff) {
                        uint32_t storOff = arrOff + arrSize;
                        vm->nurseryPtr = arrOff + totalSize;
                        uint8_t aFlags = vm->allocFlags;
                        ChArrayCell ac = { { CH_CELL_ARRAY, aFlags, CH_ELEM_PACKED_SV, initLen }, storOff, vm->arrayProto };
                        memcpy(cage + arrOff, &ac, sizeof(ac));
                        ChSmallValueArrayCell sc = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, initLen, 0 };
                        memcpy(cage + storOff, &sc, sizeof(sc));
                        const uint32_t empty = CH_SV_EMPTY;
                        uint8_t *slotBase = cage + storOff + sizeof(ChSmallValueArrayCell);
                        for (uint32_t i = 0; i < cap; i++) {
                            memcpy(slotBase + (size_t)i * 4u, &empty, 4);
                        }
                        *outRet = CH_PTAG_OBJECT | (uint64_t)arrOff;
                        return CH_DISPATCH_OK;
                    }
                }
            }
        }
    }
    return ch_slow_construct(vm, ctor, args, argc, outRet);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_MOST int32_t ch_aot_get_prop_slow_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    int hit,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint32_t accFn,
    uint64_t *outVal
) {
    if (hit == 3) {
        const uint64_t getter = *outVal;
        if (ch_is_closure(getter) && vm->hasFuelLimit == 0u && vm->hostCallDepth < vm->hostCallDepthMax) {
            return chamois_aot_call_closure(vm, fp, vm->funcs[fp->fnId].numRegs, ch_as_ptr(getter), objVal, NULL, 0u, outVal);
        }
        return ch_slow_call_native(vm, getter, objVal, NULL, 0, outVal);
    }
    if (hit == 2) {
        if (chamois_coll_size(vm, accFn, objVal, outVal)) return CH_DISPATCH_OK;
        return ch_slow_call_native_id(vm, accFn, objVal, NULL, 0, outVal);
    }
    return ch_slow_get_prop(vm, objVal, atomId, ic, outVal);
}

/* The same for `length`, which has no property cache. */
static CH_NOINLINE CH_COLD CH_PRESERVE_MOST int32_t ch_aot_get_length_slow_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    int hit,
    uint64_t objVal,
    uint64_t *outVal
) {
    if (hit == 3) return ch_aot_get_prop_slow_impl(vm, fp, hit, objVal, vm->lengthAtom, NULL, 0u, outVal);
    return vm->ops.getLength(vm, objVal, outVal);
}

/* The part of ch_aot_call_method_impl for all receivers, property caches, and values. */
static CH_NOINLINE int32_t ch_aot_call_method_general(
    ChVmState *vm,
    ChCallFrame *fp,
    uint64_t thisVal,
    uint32_t atomId,
    ChPic4 *ic,
    const uint64_t *args,
    uint32_t shape,
    uint64_t *outRet
) {
    if (__builtin_expect(vm->hasFuelLimit != 0u && (shape & CH_AOT_CALL_COUNTED) == 0u, 0)) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) return CH_DISPATCH_BUDGET;
    }
    const uint8_t *cage = vm->cageBase;
    uint64_t callee = CH_ETAG_UNDEFINED;
    uint32_t accFn = 0;
    const int hit = ch_aot_get_method_mega(vm, &vm->funcs[fp->fnId], cage, vm->picEpoch, thisVal, atomId, ic, &callee, &accFn);
    if (__builtin_expect(hit != 1, 0)) {
        /* The slow lookup can run a getter or a proxy trap, and thus a GC that moves the receiver. */
        // @ref LLP 0002#jit-helper-arguments -- a helper argument is a copy that the GC does not update
        ChRootBlock block = { vm->cRootChain, &thisVal, 1u, 0 };
        vm->cRootChain = &block;
        const int32_t st = ch_aot_get_prop_slow_impl(vm, fp, hit, thisVal, atomId, ic, accFn, &callee);
        vm->cRootChain = block.prev;
        if (st != CH_DISPATCH_OK) return st;
    } else if (ch_is_object(thisVal) && ch_as_ptr(thisVal) != 0u && (ic->entries[0].kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) {
        /* `Math` and other built-in objects can get a new shape after the site filled its first entry,
         * and only the first entry has the fast path for a function of a namespace. */
        ChCellHeader hdr;
        memcpy(&hdr, cage + ch_as_ptr(thisVal), sizeof(hdr));
        for (uint32_t i = 1u; i < 4u && hdr.kind == CH_CELL_OBJECT && ic->entries[0].shapeId != hdr.extra; i++) {
            if (ic->entries[i].shapeId == hdr.extra && (ic->entries[i].kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) {
                const ChPicEntry first = ic->entries[0];
                ic->entries[0] = ic->entries[i];
                ic->entries[i] = first;
            }
        }
    }
    return ch_aot_value_call(vm, fp, (shape >> 8) & 0xffffu, callee, thisVal, args, shape & 0xffu, outRet);
}

/*
 * A method call of compiled code: finds the method through the first entry of the property cache of
 * the site and calls it. `shape` = the number of arguments, the number of registers of the caller
 * (from bit 8), and CH_AOT_CALL_COUNTED when the site did the fuel accounting. The caller has written
 * all live registers and the arguments to its frame.
 */
// @ref LLP 0003#calls-of-builtins-from-compiled-code -- all paths are tail calls: no value stays here across a GC
static CH_NOINLINE int32_t ch_aot_call_method_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    uint64_t thisVal,
    uint32_t atomId,
    ChPic4 *ic,
    const uint64_t *args,
    uint32_t shape,
    uint64_t *outRet
) {
#define CH_AOT_CALL_GENERAL() return ch_aot_call_method_general(vm, fp, thisVal, atomId, ic, args, shape, outRet)
    const uint8_t *const cage = vm->cageBase;
    const ChPicEntry *const e0 = &ic->entries[0];
    const uint32_t off = ch_as_ptr(thisVal);
    if (__builtin_expect(vm->hasFuelLimit != 0u || off == 0u, 0)) CH_AOT_CALL_GENERAL();
    uint32_t kind = e0->kindEpoch ^ (vm->picEpoch << 8);
    uint32_t holder, sv;
    /* An own slot needs no epoch: the shape alone decides where it is. */
    if ((e0->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) kind = CH_PIC_OWN_INLINE;
    switch (kind) {
    case CH_PIC_PROTO_METHOD:
    case CH_PIC_PROTO_INLINE:
    case CH_PIC_OWN_INLINE: {
        if (__builtin_expect(!ch_is_object(thisVal), 0)) CH_AOT_CALL_GENERAL();
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || oc.header.extra != e0->shapeId, 0)) CH_AOT_CALL_GENERAL();
        if (kind == CH_PIC_OWN_INLINE) {
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            goto L_call;
        }
        if (__builtin_expect(oc.proto == 0u || oc.proto != e0->aux, 0)) CH_AOT_CALL_GENERAL();
        if (kind == CH_PIC_PROTO_METHOD) {
            sv = e0->slot | CH_STAG_CLOSURE;
            goto L_call;
        }
        memcpy(&sv, cage + oc.proto + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        /* The general lookup changes the entry of a closure to CH_PIC_PROTO_METHOD. */
        if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) CH_AOT_CALL_GENERAL();
        goto L_call;
    }
    case CH_PIC_OWN_OVERFLOW: {
        /* A function of a namespace object with many properties. The entry has the index in the array. */
        if (__builtin_expect(!ch_is_object(thisVal), 0)) CH_AOT_CALL_GENERAL();
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || oc.header.extra != e0->shapeId || oc.overflow == 0u, 0)) CH_AOT_CALL_GENERAL();
        uint32_t olen;
        memcpy(&olen, cage + oc.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(e0->slot >= olen, 0)) CH_AOT_CALL_GENERAL();
        memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
        goto L_call;
    }
    case CH_PIC_ARRAY_PROTO_INLINE: {
        if (__builtin_expect(!ch_is_object(thisVal), 0)) CH_AOT_CALL_GENERAL();
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u, 0)) CH_AOT_CALL_GENERAL();
        holder = ac.proto;
        break;
    }
    case CH_PIC_STRING_PROTO_INLINE:
        if (__builtin_expect(!ch_is_string(thisVal), 0)) CH_AOT_CALL_GENERAL();
        holder = vm->stringProto;
        break;
    case CH_PIC_FN_OWN_INLINE: {
        if (ch_is_closure(thisVal)) {
            /* A static method of a class. */
            memcpy(&holder, cage + off + offsetof(ChClosureCell, pad), 4);
            if (__builtin_expect(holder == 0u, 0)) CH_AOT_CALL_GENERAL();
            goto L_holder;
        }
        /* A static function of a native constructor (Object.keys, Array.isArray, ...). */
        if (__builtin_expect(!ch_is_object(thisVal), 0)) CH_AOT_CALL_GENERAL();
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN || (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u || nf.hostId == 0u, 0)) {
            CH_AOT_CALL_GENERAL();
        }
        holder = nf.hostId;
        goto L_holder;
    }
    case CH_PIC_CLOSURE_PROTO_INLINE: {
        /* call, apply, and bind of a function that has no other properties. */
        if (__builtin_expect(!ch_is_closure(thisVal), 0)) CH_AOT_CALL_GENERAL();
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (__builtin_expect(cl.pad != 0u || (cl.header.extra & CH_UNMAT_FN_BIT) != 0u || cl.header.extra >= vm->numFuncs, 0)) CH_AOT_CALL_GENERAL();
        const ChFuncMeta *const cfm = &vm->funcs[cl.header.extra];
        if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
                             (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast, 0)) {
            CH_AOT_CALL_GENERAL();
        }
        holder = vm->functionProto;
        break;
    }
    default:
        CH_AOT_CALL_GENERAL();
    }
    if (__builtin_expect(holder == 0u || holder != e0->aux, 0)) CH_AOT_CALL_GENERAL();
L_holder:;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) CH_AOT_CALL_GENERAL();
    if (__builtin_expect(e0->slot < ho.header.aux, 1)) {
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    } else {
        const uint32_t idx = e0->slot - ho.header.aux;
        if (__builtin_expect(ho.overflow == 0u, 0)) CH_AOT_CALL_GENERAL();
        uint32_t olen;
        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(idx >= olen, 0)) CH_AOT_CALL_GENERAL();
        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
    }
L_call:
    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
        const uint32_t clOff = sv & ~7u;
        if (__builtin_expect(clOff == 0u, 0)) CH_AOT_CALL_GENERAL();
        return chamois_aot_call_closure(vm, fp, (shape >> 8) & 0xffffu, clOff, thisVal, args, shape & 0xffu, outRet);
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == 0u, 0)) CH_AOT_CALL_GENERAL();
    ChCellHeader fh;
    memcpy(&fh, cage + sv, sizeof(fh));
    if (__builtin_expect(fh.kind != CH_CELL_NATIVE_FN || (fh.flags & CH_FLAG_JSI_HOST_FN) != 0u, 0)) CH_AOT_CALL_GENERAL();
    return chamois_aot_native_table[fh.aux & 0xffu](vm, fp, sv, thisVal, args, shape & 0xffu, outRet);
#undef CH_AOT_CALL_GENERAL
}

static CH_NOINLINE CH_COLD CH_PRESERVE_MOST int32_t ch_aot_set_prop_slow_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    int hit,
    uint64_t objVal,
    uint32_t rawAtom,
    uint64_t val,
    ChPic4 *ic,
    uint32_t accFn
) {
    (void)fp;
    if (hit == 3) {
        uint64_t fn = ch_aot_unpack_sv(vm->cageBase, accFn);
        uint64_t v = val;
        uint64_t ign = CH_ETAG_UNDEFINED;
        return ch_slow_call_native(vm, fn, objVal, &v, 1, &ign);
    }
    if (hit == 2) {
        uint64_t v = val;
        uint64_t ign = CH_ETAG_UNDEFINED;
        return ch_slow_call_native_id(vm, accFn, objVal, &v, 1, &ign);
    }
    if (hit == 0 && ch_is_object(objVal) && vm->megaSetCache != NULL &&
        fp != NULL && fp->fnId < vm->numFuncs) {
        const ChFuncMeta *fm = &vm->funcs[fp->fnId];
        const uint32_t localAtom = rawAtom & 0x7fffffffu;
        const uint32_t globalAtom = localAtom < fm->atomMapCount ? fm->atomMap[localAtom] : localAtom;
        if (globalAtom != 0u) {
            ChPic4 *backfillIc = (ic != NULL && ic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL) ? NULL : ic;
            if (ch_mega_set_fast(vm, objVal, globalAtom, val, 0, backfillIc)) {
                if (ic != NULL && ic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL &&
                    (ic->entries[3].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                    (ic->entries[3].kindEpoch >> 8) == vm->picEpoch) {
                    ic->entries[0].shapeId = CH_PIC_MEGA_SENTINEL;
                    ic->entries[0].slot = globalAtom;
                    ic->entries[0].kindEpoch = (vm->picEpoch << 8) | CH_PIC_OWN_INLINE;
                }
                return CH_DISPATCH_OK;
            }
        }
    }
    return ch_slow_set_prop(vm, objVal, rawAtom, val, ic);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_get_global_ol_impl(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    return ch_aot_get_global(vm, cage, epoch, globalOff, globalLexOff, ic, outVal);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_set_global_ol_impl(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t val,
    const ChPic4 *ic
) {
    return ch_aot_set_global(vm, epoch, val, ic);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_get_prop_mega_ol_impl(
    const ChVmState *vm,
    const ChFuncMeta *fm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    uint32_t atomId,
    ChPic4 *ic,
    uint64_t *outVal,
    uint32_t *outAccFnId
) {
    return ch_aot_get_prop_mega(vm, fm, cage, epoch, objVal, atomId, ic, outVal, outAccFnId);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_set_prop_ol_impl(
    ChVmState *vm,
    uint32_t epoch,
    uint64_t objVal,
    uint64_t val,
    const ChPic4 *ic,
    uint32_t *outAccFnId
) {
    return ch_aot_set_prop(vm, epoch, objVal, val, ic, outAccFnId);
}

static CH_NOINLINE CH_COLD CH_PRESERVE_MOST void ch_aot_init_reg_frame_impl(
    ChVmState *vm,
    ChCallFrame *fp,
    uint64_t *fregs,
    uint32_t nregs,
    uint32_t fnId,
    uint32_t clOff,
    uint64_t thisVal
) {
    if (nregs > 0u) {
        ch_fill_undefined_regs(fregs, nregs);
    }
    fp->regs = fregs;
    fp->argPtr = NULL;
    fp->fnId = fnId;
    fp->closure = clOff;
    fp->thisVal = thisVal;
    fp->newTarget = CH_ETAG_UNDEFINED;
    fp->argc = 0;
    fp->tryDepth = 0;
    fp->pad = 0;
    fp->savedIp = NULL;
    vm->aotDepth++;
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_get_elem_ol_impl(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t *outVal
) {
    return ch_aot_get_elem(vm, cage, objVal, keyVal, outVal);
}

static CH_NOINLINE CH_PRESERVE_MOST int ch_aot_set_elem_ol_impl(
    ChVmState *vm,
    uint64_t objVal,
    uint64_t keyVal,
    uint64_t val
) {
    return ch_aot_set_elem(vm, objVal, keyVal, val);
}

static CH_NOINLINE CH_PRESERVE_MOST uint32_t ch_aot_format_number_impl(double d, uint8_t *out) {
    return chamois_ecma_number_to_ascii(d, out);
}

/* Outlined cold paths for FastLeaf property/method helpers so hot always_inline leaves
 * stay compact in L1 I-cache and preserve caller-saved registers via CH_PRESERVE_MOST.
 * Returns CH_ETAG_EMPTY on miss so callers never pass stack pointers (`&outVal`) across
 * an external call boundary (preserving full Clang SROA on local registers). */
CH_NOINLINE CH_PRESERVE_MOST uint64_t ch_aot_leaf_get_prop_known_obj_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t off,
    uint32_t sh,
    const ChPic4 *ic
) {
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChPicEntry *e = &ic->entries[0];
    uint32_t sv;
    uint64_t outVal = CH_ETAG_EMPTY;
    if (e->shapeId != sh) {
        if (e->shapeId == CH_PIC_MEGA_SENTINEL && (e->kindEpoch >> 8) == epoch) {
            const uint32_t gAtom = e->slot;
            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
            if (__builtin_expect(me->shapeId == sh && me->atomId == gAtom, 1)) {
                if (__builtin_expect(me->kindEpoch == ownKE, 1)) {
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                    return ch_aot_leaf_unpack_sv(cage, sv, &outVal) ? outVal : CH_ETAG_EMPTY;
                }
                if (me->kindEpoch == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
                    uint32_t objProto;
                    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
                    if (__builtin_expect(objProto != 0u && objProto == me->aux, 1)) {
                        ChCellHeader hh;
                        memcpy(&hh, cage + objProto, sizeof(hh));
                        if (__builtin_expect(hh.kind == CH_CELL_OBJECT && hh.extra == me->holderShape, 1)) {
                            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                            return ch_aot_leaf_unpack_sv(cage, sv, &outVal) ? outVal : CH_ETAG_EMPTY;
                        }
                    }
                }
            }
            return CH_ETAG_EMPTY;
        }
        const ChPicEntry *end = &ic->entries[4];
        ++e;
        while (e != end) {
            if (e->shapeId == sh) goto found_lp_cold;
            if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return CH_ETAG_EMPTY;
            ++e;
        }
        return CH_ETAG_EMPTY;
    }
found_lp_cold:;
    const uint32_t ke = e->kindEpoch;
    const uint32_t slot = e->slot;
    if (ke == ownKE) {
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        return ch_aot_leaf_unpack_sv(cage, sv, &outVal) ? outVal : CH_ETAG_EMPTY;
    }
    if (ke == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto != 0u && objProto == e->aux, 1)) {
            memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
            return ch_aot_leaf_unpack_sv(cage, sv, &outVal) ? outVal : CH_ETAG_EMPTY;
        }
    } else if (ke == ((epoch << 8) | CH_PIC_OWN_OVERFLOW)) {
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff != 0u, 1)) {
            memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
            return ch_aot_leaf_unpack_sv(cage, sv, &outVal) ? outVal : CH_ETAG_EMPTY;
        }
    }
    return CH_ETAG_EMPTY;
}

CH_NOINLINE CH_PRESERVE_MOST uint64_t ch_aot_leaf_get_method_cold(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic
) {
    if (!ch_is_object(objVal)) {
        if (ch_is_closure(objVal)) {
            uint32_t off = ch_as_ptr(objVal);
            if (__builtin_expect(off != 0u, 1)) {
                uint32_t holder;
                memcpy(&holder, cage + off + offsetof(ChClosureCell, pad), 4);
                if (__builtin_expect(holder != 0u, 1)) {
                    ChObjectCell ho;
                    memcpy(&ho, cage + holder, sizeof(ho));
                    if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT, 1)) {
                        const uint32_t hSh = ho.header.extra;
                        const uint32_t fnOwnKE = (epoch << 8) | CH_PIC_FN_OWN_INLINE;
                        for (int k = 0; k < 4; k++) {
                            const ChPicEntry *fe = &ic->entries[k];
                            if (fe->shapeId == hSh && fe->kindEpoch == fnOwnKE) {
                                uint32_t slot = fe->slot;
                                uint32_t sv;
                                if (slot < ho.header.aux) {
                                    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                                } else if (__builtin_expect(ho.overflow != 0u, 1)) {
                                    uint32_t oi = slot - ho.header.aux;
                                    uint32_t olen;
                                    memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                                    if (__builtin_expect(oi >= olen, 0)) return CH_ETAG_EMPTY;
                                    memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                                } else {
                                    return CH_ETAG_EMPTY;
                                }
                                if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
                                    return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                                }
                                return CH_ETAG_EMPTY;
                            }
                            if ((fe->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;
                        }
                    }
                }
            }
        }
        return CH_ETAG_EMPTY;
    }
    const uint32_t off = ch_as_ptr(objVal);
    if (off == 0u) return CH_ETAG_EMPTY;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT) return CH_ETAG_EMPTY;
    const uint32_t sh = oc.header.extra;
    const uint32_t objProto = oc.proto;
    const uint32_t pmKE = (epoch << 8) | CH_PIC_PROTO_METHOD;
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChPicEntry *e = &ic->entries[0];
    if (e->shapeId == CH_PIC_MEGA_SENTINEL) {
        if ((e->kindEpoch >> 8) == epoch && vm->megaGetCache != NULL) {
            const uint32_t gAtom = e->slot;
            const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh, gAtom)];
            if (me->shapeId == sh && me->atomId == gAtom) {
                if (me->kindEpoch == pmKE && me->aux == objProto) {
                    return CH_PTAG_CLOSURE | (uint64_t)me->slot;
                }
                if (me->kindEpoch == ownKE) {
                    uint32_t sv;
                    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                        return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                    }
                    return CH_ETAG_EMPTY;
                }
            }
            if (objProto != 0u) {
                const ChMegaGetEntry *me2 = &vm->megaGetCache[CH_MEGA_GET_INDEX(sh ^ objProto, gAtom)];
                if (me2->shapeId == sh && me2->atomId == gAtom && me2->kindEpoch == pmKE && me2->aux == objProto) {
                    return CH_PTAG_CLOSURE | (uint64_t)me2->slot;
                }
            }
        }
        return CH_ETAG_EMPTY;
    }
    const uint32_t piKE = (epoch << 8) | CH_PIC_PROTO_INLINE;
    for (int k = 0; k < 4; k++) {
        const ChPicEntry *ek = &ic->entries[k];
        if (ek->shapeId == sh) {
            if (ek->kindEpoch == pmKE && ek->aux == objProto) {
                return CH_PTAG_CLOSURE | (uint64_t)ek->slot;
            }
            if (ek->kindEpoch == ownKE) {
                uint32_t sv;
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)ek->slot * 4u, 4);
                if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                    return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                }
                return CH_ETAG_EMPTY;
            }
            if (ek->kindEpoch == piKE && objProto != 0u && objProto == ek->aux) {
                uint32_t sv;
                memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)ek->slot * 4u, 4);
                if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
                    return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
                }
                return CH_ETAG_EMPTY;
            }
        } else if ((ek->kindEpoch & 0xffu) == CH_PIC_EMPTY) {
            return CH_ETAG_EMPTY;
        }
    }
    return CH_ETAG_EMPTY;
}

/* Pure-C planned multi-field shape-view verifier: validates every (atom, icIdx, expectedSlot, isWrite)
 * entry against the function's warmed ChPic4s (or megaGetCache/megaSetCache on saturated sites, or
 * ChShapeStore for unexecuted/shadowed ICs on plain writable slots) and records verified shared
 * shapeIds in vm->shapeViewCache (2-way per siteKey). */
CH_NOINLINE CH_PRESERVE_MOST int ch_aot_verify_shape_view_cold(
    ChVmState *vm,
    const ChFuncMeta *fm,
    ChPic4 *ics,
    uint32_t epoch,
    uint32_t siteKey,
    uint32_t objOff,
    uint32_t shapeId,
    uint32_t inlineCap,
    const uint64_t *icSlotsPacked,
    uint32_t count
) {
    if (ics == NULL || count == 0u || shapeId == 0u || CH_SHAPE_IS_DICT(shapeId)) return 0;
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    const ChShapeDesc *sd = NULL;
    int sdChecked = 0;
    for (uint32_t i = 0u; i < count; i++) {
        const uint64_t packed = icSlotsPacked[i];
        const uint32_t localAtom = (uint32_t)(packed >> 32);
        const uint32_t icIdx = (uint32_t)(packed >> 16) & 0xffffu;
        const uint32_t expectedSlot = (uint32_t)packed & CH_SHAPE_VIEW_SLOT_MASK;
        const int isWrite = ((uint32_t)packed & CH_SHAPE_VIEW_WRITE_BIT) != 0u;
        if (expectedSlot >= inlineCap || (fm != NULL && icIdx >= fm->numIcs)) return 0;
        ChPic4 *pic = &ics[icIdx];
        int matched = 0;
        if (pic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL) {
            if ((pic->entries[0].kindEpoch >> 8) == epoch) {
                const uint32_t gAtom = pic->entries[0].slot;
                if (isWrite) {
                    if (vm->megaSetCache != NULL) {
                        const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(shapeId, gAtom)];
                        if (me->shapeId == shapeId && me->atomId == gAtom &&
                            me->kindEpoch == ownKE && me->slot == expectedSlot) {
                            matched = 1;
                        }
                    }
                } else {
                    if (vm->megaGetCache != NULL) {
                        const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId, gAtom)];
                        if (me->shapeId == shapeId && me->atomId == gAtom &&
                            me->kindEpoch == ownKE && me->slot == expectedSlot) {
                            matched = 1;
                        }
                    }
                }
            }
        } else {
            for (int k = 0; k < 4; k++) {
                const ChPicEntry *e = &pic->entries[k];
                if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;
                if (e->shapeId == shapeId && e->kindEpoch == ownKE && e->slot == expectedSlot) {
                    matched = 1;
                    break;
                }
            }
        }
        if (!matched && vm->shapeStore != NULL && objOff != 0u &&
            objOff != vm->globalObj && objOff != vm->arrayProto) {
            if (!sdChecked) {
                sdChecked = 1;
                if ((vm->cageBase[objOff + offsetof(ChCellHeader, flags)] & CH_FLAG_PROTO_HOLDER) == 0u) {
                    const ChShapeDesc *cand = ch_shape_desc(vm->shapeStore, shapeId);
                    if (cand != NULL && cand->special == 0u) sd = cand;
                }
            }
            if (sd != NULL) {
                uint32_t gAtom = 0u;
                if (fm != NULL && fm->atomMap != NULL) {
                    if (localAtom < fm->atomMapCount) gAtom = fm->atomMap[localAtom];
                } else {
                    gAtom = localAtom;
                }
                if (gAtom != 0u) {
                    const ChPropEntry *pe = ch_shape_find(vm->shapeStore, sd, gAtom);
                    if (pe != NULL && pe->slot == expectedSlot && (pe->attrs & CH_PROP_WRITABLE) != 0u) {
                        uint32_t sv;
                        memcpy(&sv, vm->cageBase + objOff + sizeof(ChObjectCell) + (size_t)expectedSlot * 4u, 4);
                        if (sv != CH_SV_EMPTY &&
                            !((sv & CH_STAG_MASK) == CH_STAG_OBJECT && sv != 0u && vm->cageBase[sv] == CH_CELL_ACCESSOR)) {
                            matched = 1;
                            /* Backfill the verified own-inline entry into fm->ics[icIdx] so SRA/FastLeaf
                             * helpers sharing fm->ics warm immediately instead of seeing CH_PIC_EMPTY. */
                            if (pic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
                                if ((pic->entries[0].kindEpoch & 0xffu) == CH_PIC_EMPTY ||
                                    (pic->entries[0].kindEpoch >> 8) != epoch) {
                                    pic->entries[0].shapeId = shapeId;
                                    pic->entries[0].aux = 0u;
                                    pic->entries[0].slot = expectedSlot;
                                    pic->entries[0].kindEpoch = ownKE;
                                    pic->entries[1].kindEpoch = CH_PIC_EMPTY;
                                    pic->entries[2].kindEpoch = CH_PIC_EMPTY;
                                    pic->entries[3].kindEpoch = CH_PIC_EMPTY;
                                } else {
                                    for (int k = 1; k < 4; k++) {
                                        const uint32_t ke = pic->entries[k].kindEpoch;
                                        if ((ke & 0xffu) == CH_PIC_EMPTY || (ke >> 8) != epoch) {
                                            pic->entries[k].shapeId = shapeId;
                                            pic->entries[k].aux = 0u;
                                            pic->entries[k].slot = expectedSlot;
                                            pic->entries[k].kindEpoch = ownKE;
                                            if (k + 1 < 4) pic->entries[k + 1].kindEpoch = CH_PIC_EMPTY;
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if (!matched) return 0;
    }
    ChShapeViewEntry *svc = vm->shapeViewCache;
    if (svc == NULL) {
        svc = (ChShapeViewEntry *)calloc(CH_SHAPE_VIEW_CACHE_SIZE, sizeof(ChShapeViewEntry));
        if (svc == NULL) return 1; /* Verified for this call even if cache alloc fails */
        vm->shapeViewCache = svc;
    }
    ChShapeViewEntry *entry = &svc[CH_SHAPE_VIEW_INDEX(siteKey)];
    if (entry->siteKey == siteKey && entry->epoch == epoch) {
        if (entry->shapeId != shapeId) {
            entry->shapeId2 = shapeId;
        }
    } else {
        entry->siteKey = siteKey;
        entry->epoch = epoch;
        entry->shapeId = shapeId;
        entry->shapeId2 = 0u;
    }
    return 1;
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_array_join_fast(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outVal
) {
    return chamois_array_join_ascii(vm, thisVal, args, argc, outVal);
}

static const ChAotHelpers g_chamois_aot_helpers = {
    .allocBoxedOwnedCold = ch_aot_alloc_boxed_owned_cold,
    .getGlobalCold       = ch_aot_get_global_cold_impl,
    .setGlobalCold       = ch_aot_set_global_cold,
    .getPropCold         = ch_aot_get_prop_cold,
    .megaObjMiss         = ch_aot_mega_obj_miss,
    .setPropCold         = ch_aot_set_prop_cold,
    .getMethodCold       = ch_aot_get_method_cold,
    .getElemCold         = ch_aot_get_elem_cold,
    .setElemCold         = ch_aot_set_elem_cold,
    .getLengthCold       = ch_aot_get_length_cold,
    .collGetFast         = ch_aot_coll_get_fast,
    .collHasFast         = ch_aot_coll_has_fast,
    .collSetFast         = ch_aot_coll_set_fast,
    .collAddFast         = ch_aot_coll_add_fast,
    .instanceofFast      = ch_instanceof_fast,
    .concatStrFast       = ch_aot_concat_str_fast_impl,
    .callGeneric         = ch_aot_call_generic_impl,
    .constructGeneric    = ch_aot_construct_generic_impl,
    .getPropSlow         = ch_aot_get_prop_slow_impl,
    .setPropSlow         = ch_aot_set_prop_slow_impl,
    .getGlobalOl         = ch_aot_get_global_ol_impl,
    .setGlobalOl         = ch_aot_set_global_ol_impl,
    .getPropMegaOl       = ch_aot_get_prop_mega_ol_impl,
    .setPropOl           = ch_aot_set_prop_ol_impl,
    .getElemOl           = ch_aot_get_elem_ol_impl,
    .setElemOl           = ch_aot_set_elem_ol_impl,
    .arrayIndexOf        = ch_aot_array_index_of_fast,
    .arrayIncludes       = ch_aot_array_includes_fast,
    .regExpTest          = ch_aot_regexp_test_fast,
    .regExpExec          = ch_aot_regexp_exec_fast,
    .strReplace          = ch_aot_str_replace_fast,
    .initRegFrame        = ch_aot_init_reg_frame_impl,
    .formatNumber        = ch_aot_format_number_impl,
    .getPropMegaCold           = ch_aot_get_prop_mega_cold,
    .getMethodMegaCold         = ch_aot_get_method_mega_cold,
    .lookupCtorInitWrapperCold = ch_aot_lookup_ctor_init_wrapper_cold,
    .verifyShapeView           = ch_aot_verify_shape_view_cold,
    .arrayJoin                 = ch_aot_array_join_fast,
    .callMethod                = ch_aot_call_method_impl,
    .iterStep                  = chamois_iter_step,
    .leafGetPropCold           = ch_aot_leaf_get_prop_known_obj_cold,
    .leafGetMethodCold         = ch_aot_leaf_get_method_cold,
    .forOfNext                 = chamois_for_of_next,
    .getLengthSlow             = ch_aot_get_length_slow_impl,
};

const ChAotHelpers *chamois_aot_helpers_table(void) {
    return &g_chamois_aot_helpers;
}

/* -------------------------------------------------------------------------
 * Process-Wide Static AOT Module Registry (Zero-dlopen iOS / Embedded AOT)
 * ------------------------------------------------------------------------- */

#if defined(_WIN32)
static SRWLOCK g_static_aot_mutex = SRWLOCK_INIT;
#define CH_STATIC_AOT_LOCK()   AcquireSRWLockExclusive(&g_static_aot_mutex)
#define CH_STATIC_AOT_UNLOCK() ReleaseSRWLockExclusive(&g_static_aot_mutex)
#else
static pthread_mutex_t g_static_aot_mutex = PTHREAD_MUTEX_INITIALIZER;
#define CH_STATIC_AOT_LOCK()   pthread_mutex_lock(&g_static_aot_mutex)
#define CH_STATIC_AOT_UNLOCK() pthread_mutex_unlock(&g_static_aot_mutex)
#endif
static const ChAotModule **g_static_aot_mods = NULL;
static uint32_t g_static_aot_len = 0;
static uint32_t g_static_aot_cap = 0;
static _Atomic uint32_t g_static_aot_count = 0;

// @ref LLP 0004#static-aot-and-pgo -- Process-wide static AOT registry matched by bytecode contentHash
void chamois_register_static_aot_module(const ChAotModule *mod) {
    if (!mod) return;
    CH_STATIC_AOT_LOCK();
    for (uint32_t i = 0; i < g_static_aot_len; i++) {
        if (g_static_aot_mods[i] == mod) {
            CH_STATIC_AOT_UNLOCK();
            return;
        }
    }
    if (g_static_aot_len == g_static_aot_cap) {
        uint32_t nextCap = g_static_aot_cap == 0 ? 8u : g_static_aot_cap * 2u;
        const ChAotModule **nextBuf = (const ChAotModule **)realloc(
            g_static_aot_mods, (size_t)nextCap * sizeof(const ChAotModule *));
        if (!nextBuf) {
            CH_STATIC_AOT_UNLOCK();
            return;
        }
        g_static_aot_mods = nextBuf;
        g_static_aot_cap = nextCap;
    }
    g_static_aot_mods[g_static_aot_len++] = mod;
    atomic_store_explicit(&g_static_aot_count, g_static_aot_len, memory_order_release);
    CH_STATIC_AOT_UNLOCK();
}

void chamois_unregister_static_aot_module(const ChAotModule *mod) {
    if (!mod) return;
    CH_STATIC_AOT_LOCK();
    for (uint32_t i = 0; i < g_static_aot_len; i++) {
        if (g_static_aot_mods[i] == mod) {
            g_static_aot_mods[i] = g_static_aot_mods[g_static_aot_len - 1];
            g_static_aot_len--;
            atomic_store_explicit(&g_static_aot_count, g_static_aot_len, memory_order_release);
            break;
        }
    }
    CH_STATIC_AOT_UNLOCK();
}

const ChAotModule *chamois_find_static_aot_module(uint64_t moduleHash, uint32_t numFunctions) {
    if (atomic_load_explicit(&g_static_aot_count, memory_order_acquire) == 0u) {
        return NULL;
    }
    CH_STATIC_AOT_LOCK();
    const ChAotModule *found = NULL;
    for (uint32_t i = 0; i < g_static_aot_len; i++) {
        const ChAotModule *m = g_static_aot_mods[i];
        if (m && m->abiVersion == CH_AOT_ABI_VERSION && m->moduleHash == moduleHash &&
            (m->link != NULL ? m->link->sourceFunctionCount : m->numFunctions) == numFunctions) {
            found = m;
            break;
        }
    }
    CH_STATIC_AOT_UNLOCK();
    return found;
}

uint32_t chamois_list_static_aot_modules(const ChAotModule **out, uint32_t cap) {
    CH_STATIC_AOT_LOCK();
    uint32_t n = 0;
    for (uint32_t i = 0; i < g_static_aot_len && n < cap; i++) {
        if (g_static_aot_mods[i]->abiVersion == CH_AOT_ABI_VERSION) out[n++] = g_static_aot_mods[i];
    }
    CH_STATIC_AOT_UNLOCK();
    return n;
}

uint32_t chamois_static_aot_module_count(void) {
    return atomic_load_explicit(&g_static_aot_count, memory_order_acquire);
}
