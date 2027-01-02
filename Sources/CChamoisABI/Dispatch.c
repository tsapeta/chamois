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

/* Force-inline the shared CH_HOT_INLINE PIC / SmallValue helpers into the dispatch loop
 * (see DispatchABI.h). Only this translation unit sets it, so AOT codegen is unaffected. */
#define CH_INTERP_FORCE_INLINE 1
#include "include/DispatchABI.h"
#include "include/AtomStore.h"
#include "include/BigInt.h"
#include "include/ChamoisPlatform.h"
#include "include/Codecs.h"
#include "include/ObjectProperties.h"
#include "include/RegExpABI.h"
#include "include/ShapeStore.h"
#include "include/Strings.h"
#include "include/TypedArrays.h"
#include <stdlib.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#endif
#if defined(__ARM_FEATURE_JCVT)
#include <arm_acle.h>
#endif

/* 1 when `ip` is in the code that `fm` has now (the end of the code included).
 *
 * A function that becomes warm gets new code: a writable, fused copy (JSVM.prepareFunctionLocked).
 * A frame of that function that is already active does not move. It keeps its ip in the raw code
 * of the file-mapped .chbc module, which is read-only, until it returns or catches an exception.
 * For such a frame the cold flag of `fm` is clear, `ics` can be NULL or not, and this is 0. So:
 *   - Rewrite an instruction only through ch_interp_quicken.
 *   - Do not subtract fm->code from the ip of a frame without this check (see ch_frame_pc). */
// @ref LLP 0003#pic-invalidation-and-epochs -- a warm function can have frames that run read-only raw code
static inline __attribute__((always_inline)) int ch_ip_in_code(const ChFuncMeta *fm, const uint32_t *ip) {
    return (uintptr_t)ip - (uintptr_t)fm->code <= (uintptr_t)fm->codeLen * sizeof(uint32_t);
}

/* The index of `ip` in the code of the function of frame `fp`, also for a frame that stays in
 * raw code, or 0 for a function without code. Only for cold paths: the raw-code case calls Swift. */
static uint32_t ch_frame_pc(ChVmState *vm, const ChCallFrame *fp, const uint32_t *ip) {
    const ChFuncMeta *fm = &vm->funcs[fp->fnId];
    if (fm->code == NULL) return 0u;
    if (__builtin_expect(ch_ip_in_code(fm, ip), 1)) return (uint32_t)(ip - fm->code);
    return vm->ops.rawCodePc(vm, fp->fnId, ip);
}

static __attribute__((noinline)) int32_t ch_handle_debug_event(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint32_t eventKind
) {
    const uint32_t flags = vm->debugFlags;
    const uint32_t fnId = fp->fnId;
    if ((flags & CH_DEBUG_FLAG_JIT) != 0u) {
        chamois_jit_record_event(vm, fnId, eventKind);
        if (flags == CH_DEBUG_FLAG_JIT) {
            return CH_DISPATCH_OK;
        }
    }
    if ((flags & CH_DEBUG_FLAG_PROFILE) != 0u) {
        if (eventKind == CH_DEBUG_EVENT_CALL) {
            if (vm->profileCallCounts != NULL && fnId < vm->profileFuncCap) {
                vm->profileCallCounts[fnId]++;
            }
        } else if (eventKind == CH_DEBUG_EVENT_LOOP) {
            if (vm->profileBackEdges != NULL && fnId < vm->profileFuncCap) {
                vm->profileBackEdges[fnId]++;
            }
        }
        vm->profileTickAccum++;
        uint32_t stride = vm->profileTickStride;
        if (stride == 0u) stride = 256u;
        if ((vm->profileTickAccum & (uint64_t)(stride - 1u)) == 0u && vm->debugHook != NULL) {
            uint64_t now = ch_monotonic_ns();
            if (now >= vm->profileLastSampleNs + vm->profileIntervalNs) {
                vm->profileLastSampleNs = now;
                vm->fp = fp;
                vm->curIp = ip;
                int32_t st = vm->debugHook(vm, fp, CH_DEBUG_EVENT_SAMPLE, ch_frame_pc(vm, fp, ip));
                if (st != CH_DISPATCH_OK) return st;
            }
        }
    }

    if ((flags & CH_DEBUG_FLAG_DEBUGGER) != 0u && vm->debugHook != NULL) {
        vm->fp = fp;
        vm->curIp = ip;
        return vm->debugHook(vm, fp, eventKind, ch_frame_pc(vm, fp, ip));
    }

    return CH_DISPATCH_OK;
}

/* Reports a debugger marker (a CH_OP_NOP with operand A != 0) to the debugger hook.
 * `ip` is the instruction after the marker. The reported pc is the pc of the marker, which is
 * the pc that the source position table has for the statement. */
static __attribute__((noinline)) int32_t ch_handle_debug_marker(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint32_t marker
) {
    if (vm->debugHook == NULL) return CH_DISPATCH_OK;
    const uint32_t ipPc = ch_frame_pc(vm, fp, ip);
    const uint32_t pc = ipPc != 0u ? ipPc - 1u : 0u;
    vm->fp = fp;
    vm->curIp = ip;
    return vm->debugHook(
        vm, fp, marker == CH_NOP_DEBUGGER_STMT ? CH_DEBUG_EVENT_DEBUGGER : CH_DEBUG_EVENT_STATEMENT, pc);
}

/* Reports a thrown JS exception to the debugger hook before unwinding `fp`.
 * Roots `vm->exception` across the pause so evaluations and GC during the pause cannot
 * clobber or relocate the thrown value. */
static __attribute__((noinline)) void ch_handle_exception_debug_event(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip
) {
    if (vm->debugHook == NULL || vm->exceptionPauseMode == CH_DEBUG_EXC_NONE || vm->exceptionPauseReported != 0u) {
        return;
    }
    int caught = 0;
    if (fp != NULL) {
        const ChCallFrame *base = vm->frames;
        for (const ChCallFrame *f = fp; ; f--) {
            if (f->tryDepth > 0u) {
                caught = 1;
                break;
            }
            if (base == NULL || f <= base) break;
        }
    }
    if (caught && vm->exceptionPauseMode != CH_DEBUG_EXC_ALL) {
        return;
    }
    vm->exceptionPauseReported = 1u;
    const uint32_t ipPc = ch_frame_pc(vm, fp, ip);
    const uint32_t pc = ipPc != 0u ? ipPc - 1u : 0u;
    uint64_t savedExc = vm->exception;
    ChRootBlock rb = { vm->cRootChain, &savedExc, 1u, 0u };
    vm->cRootChain = &rb;
    vm->fp = fp;
    vm->curIp = ip;
    (void)vm->debugHook(
        vm,
        fp,
        caught ? CH_DEBUG_EVENT_EXCEPTION_CAUGHT : CH_DEBUG_EVENT_EXCEPTION_UNCAUGHT,
        pc
    );
    vm->cRootChain = rb.prev;
    vm->exception = savedExc;
    vm->exceptionPauseReported = 1u;
}

/* ---- Interpreter-only fast-path helpers (AOT code does not use them) ---- */

/* ECMAScript ToInt32 for the interpreter's bitwise fast paths (delegates to shared ch_f64_to_i32
 * which emits single-instruction FJCVTZS under __ARM_FEATURE_JCVT). */
static inline __attribute__((always_inline)) int32_t ch_interp_to_i32(double d) {
    return ch_f64_to_i32(d);
}

/* Converts a number key to an array index. Accepts exactly the keys that ch_get_elem_fast accepts:
 * integral values in [0, 2147483647), including -0.0 (index 0). */
static inline __attribute__((always_inline)) int ch_interp_array_index(double kd, uint32_t *outIdx) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
    /* FJCVTZS converts double -> int32_t and sets Z=1 iff exact (rejecting fractions, NaN, Inf,
     * out-of-range, and -0.0; -0.0 falls back cleanly to the slow path). Checking unsigned
     * (uint32_t)i <= 2147483646u rejects negatives and 0x7fffffff in one CCMP. */
    uint32_t i;
    uint32_t ok;
    __asm__("fjcvtzs %w0, %d2\n\t"
            "ccmp %w0, %w3, #2, eq\n\t"
            "cset %w1, ls"
            : "=&r"(i), "=&r"(ok)
            : "w"(kd), "r"(2147483646u)
            : "cc");
    if (__builtin_expect(!ok, 0)) return 0;
    *outIdx = i;
    return 1;
#elif defined(__aarch64__)
    /* FCVTZU saturates (NaN -> 0, negative -> 0, too large -> UINT64_MAX), so the round-trip
     * compare rejects every non-integral, negative, NaN, or infinite key without a range check
     * on the double; the integer compare then applies the upper bound. */
    uint64_t i = vcvtd_u64_f64(kd);
    if ((double)i != kd || i >= 2147483647u) return 0;
    *outIdx = (uint32_t)i;
    return 1;
#else
    if (!(kd >= 0.0 && kd < 2147483647.0)) return 0;
    uint32_t i = (uint32_t)kd;
    if ((double)i != kd) return 0;
    *outIdx = i;
    return 1;
#endif
}

/* Interpreter-private direct prototype leaf PIC kinds (written only in warm interpreter code when
 * vm->jitEnabled == 0; guarded by receiver (shapeId, protoOff) and vm->picEpoch). */
#define CH_PIC_PROTO_LEAF_PROP       32u
#define CH_PIC_PROTO_LEAF_CONST      33u
#define CH_PIC_PROTO_LEAF_SET_IMM    34u
#define CH_PIC_PROTO_LEAF_PROP_LEN   35u
#define CH_PIC_PROTO_LEAF_PROP_ELEM  36u
#define CH_PIC_PROTO_LEAF_FN         37u
#define CH_PIC_PROTO_LEAF_SET_ARG0   38u
#define CH_PIC_PROTO_LEAF_INC_PROP   39u
#define CH_PIC_PROTO_LEAF_BITOP_GLOB    40u
#define CH_PIC_PROTO_LEAF_MASK_OR_EQ    41u
#define CH_PIC_PROTO_LEAF_SET_GLOB      42u
#define CH_PIC_PROTO_LEAF_TERNARY       43u
#define CH_PIC_PROTO_LEAF_CMP_GLOB_PROP 44u
#define CH_PIC_PROTO_LEAF_DELEGATE      45u

/* Interpreter-only SmallValue unpack: all 8 tags stay inline so hot preserve_none handlers never
 * emit out-of-line ch_unpack_sv calls, and CH_STAG_BOXED_DOUBLE reads canonical bits directly
 * (LLP 0001 guarantees every CH_CELL_BOXED_DOUBLE write stores canonical NaN). */
static inline __attribute__((always_inline)) uint64_t ch_unpack_sv_hot(const uint8_t *cage, uint32_t sv) {
    const uint32_t tag = sv & CH_STAG_MASK;
    if (tag == CH_STAG_OBJECT) {
        return CH_PTAG_OBJECT | (uint64_t)sv;
    }
    if (tag == CH_STAG_SMI) {
        return ch_f64_to_u64_nonan((double)(((int32_t)sv) >> 3));
    }
    if (tag == CH_STAG_BOXED_DOUBLE) {
        uint64_t bits;
        memcpy(&bits, cage + (sv & ~7u) + 8u, sizeof(bits));
        return bits;
    }
    if (tag == CH_STAG_IMMEDIATE) {
        const uint64_t isTrue = (uint64_t)(sv == CH_SV_TRUE);
        return CH_ETAG_EMPTY + (((uint64_t)(sv >> 3) - isTrue) << 47) + isTrue;
    }
    if (tag == CH_STAG_STRING) {
        return CH_PTAG_STRING | (uint64_t)(sv & ~7u);
    }
    if (tag == CH_STAG_CLOSURE) {
        return CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
    }
    if (tag == CH_STAG_CELL) {
        return CH_PTAG_CELL | (uint64_t)(sv & ~7u);
    }
    return CH_ETAG_HOST_CAP | (uint64_t)(sv >> 3);
}

/* Interpreter-only CALL_METHOD callee read across the 4-entry PIC: matches (shapeId, protoOff)
 * for prototype-keyed entries so subclasses with identical shapes and distinct prototypes never
 * thrash, and also matches own inline slots. */
static inline __attribute__((always_inline)) int ch_interp_get_method_fast(const uint8_t *cage, uint32_t epoch, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) return 0;
    const uint32_t shapeId = oc.header.extra;
    const uint64_t wantKey = (uint64_t)shapeId | ((uint64_t)oc.proto << 32);
    const ChPicEntry *e0 = &ic->entries[0];
    uint64_t ek0;
    memcpy(&ek0, e0, 8);
    if (__builtin_expect(ek0 != wantKey, 0)) {
        const ChPicEntry *foundOwn = (e0->shapeId == shapeId && (e0->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE) ? e0 : NULL;
        const ChPicEntry *end = &ic->entries[4];
        ++e0;
#pragma clang loop unroll(disable)
        while (e0 != end) {
            uint64_t ek;
            memcpy(&ek, e0, 8);
            if (ek == wantKey) goto found;
            const uint32_t k = e0->kindEpoch & 0xffu;
            if (k == CH_PIC_EMPTY) break;
            if (foundOwn == NULL && e0->shapeId == shapeId && k == CH_PIC_OWN_INLINE) foundOwn = e0;
            ++e0;
        }
        if (foundOwn == NULL) return 0;
        e0 = foundOwn;
    }
found:;
    const uint32_t ke = e0->kindEpoch;
    uint32_t holder;
    uint32_t slot = e0->slot;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_METHOD), 1)) {
        if (__builtin_expect(oc.proto != e0->aux, 0)) return 0;
        *outVal = CH_PTAG_CLOSURE | (uint64_t)slot;
        return 1;
    }
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
        if (__builtin_expect(oc.proto == 0 || oc.proto != e0->aux, 0)) return 0;
        holder = oc.proto;
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE)) {
        if (__builtin_expect(oc.proto == 0 || oc.proto != e0->aux, 0)) return 0;
        uint32_t hops = slot >> 16;
        slot &= 0xffffu;
        holder = oc.proto;
        do {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0, 0)) return 0;
        } while (--hops > 0);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_OVERFLOW) && slot < 0x10000u) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + objProto + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0, 0)) return 0;
        uint32_t sv;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
        if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
            *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
        } else {
            *outVal = ch_unpack_sv_hot(cage, sv);
        }
        return 1;
    } else if ((ke & 0xffu) == CH_PIC_OWN_INLINE) {
        holder = off;
    } else {
        return 0;
    }
    uint32_t sv;
    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CLOSURE, 1)) {
        *outVal = CH_PTAG_CLOSURE | (uint64_t)(sv & ~7u);
    } else {
        *outVal = ch_unpack_sv_hot(cage, sv);
    }
    return 1;
}

/* Adds the atom of a mapped module that no code needed before. Returns 0 when Swift must do it. */
static CH_NOINLINE uint32_t ch_add_module_atom(ChVmState *vm, const ChFuncMeta *fm, uint32_t atomId) {
    if (fm->atomMap != vm->mappedAtomMap || vm->mappedAtomTable == NULL || atomId >= vm->mappedAtomCount) return 0u;
    uint32_t off, len;
    memcpy(&off, vm->mappedAtomTable + (size_t)atomId * 8u, 4);
    memcpy(&len, vm->mappedAtomTable + (size_t)atomId * 8u + 4u, 4);
    if ((uint64_t)off + (uint64_t)len > (uint64_t)vm->mappedUtf8BlobSize) return 0u;
    const uint32_t atom = ch_atom_intern(vm->atomStore, vm->mappedUtf8Blob + off, len);
    vm->mappedAtomMap[atomId] = atom;
    return atom;
}

/* The global atom of an atom operand, or 0 when Swift must add it. */
static inline uint32_t ch_module_atom(ChVmState *vm, const ChFuncMeta *fm, uint32_t atomId) {
    if (atomId >= fm->atomMapCount) return atomId;
    const uint32_t atom = fm->atomMap[atomId];
    return __builtin_expect(atom != 0u, 1) ? atom : ch_add_module_atom(vm, fm, atomId);
}

/* Inline megamorphic own + prototype property read through vm->megaGetCache (zero ChPic4 scan).
 * Used by CH_XOP_GET_PROP_MEGA once a warm GET_PROP site saturates its 4-entry PIC. */
static inline __attribute__((always_inline)) int ch_interp_mega_get_own_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    const ChFuncMeta *fm,
    uint64_t objVal,
    uint32_t atomId,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || (oc.header.flags & CH_FLAG_ARGUMENTS) != 0, 0)) return 0;
    if (__builtin_expect(vm->megaGetCache == NULL, 0)) return 0;
    const uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
    if (__builtin_expect(globalAtom == 0u, 0)) return 0;
    const uint32_t shapeId = oc.header.extra;
    const uint32_t epoch = vm->picEpoch;
    const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId, globalAtom)];
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    if (__builtin_expect(((me->shapeId ^ shapeId) | (me->atomId ^ globalAtom) | (me->kindEpoch ^ ownKE)) == 0u, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if (me->shapeId == shapeId && me->atomId == globalAtom && (me->kindEpoch >> 8) == epoch) {
        const uint32_t mk = me->kindEpoch & 0xffu;
        if (mk == CH_PIC_OWN_OVERFLOW) {
            if (__builtin_expect(oc.overflow == 0u, 0)) return 0;
            uint32_t sv;
            memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)me->slot * 4u, 4);
            if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
            *outVal = ch_unpack_sv_hot(cage, sv);
            return 1;
        }
        if (mk == CH_PIC_PROTO_INLINE && oc.proto != 0u && me->aux == oc.proto) {
            ChCellHeader hh;
            memcpy(&hh, cage + oc.proto, sizeof(hh));
            if (__builtin_expect(hh.kind == CH_CELL_OBJECT && hh.extra == me->holderShape, 1)) {
                uint32_t sv;
                memcpy(&sv, cage + oc.proto + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
                if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
                *outVal = ch_unpack_sv_hot(cage, sv);
                return 1;
            }
            return 0;
        }
    }
    const uint32_t objProto = oc.proto;
    if (__builtin_expect(objProto == 0u, 0)) return 0;
    const ChMegaGetEntry *pe = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId ^ objProto, globalAtom)];
    if (__builtin_expect(pe->shapeId != shapeId || pe->atomId != globalAtom || pe->aux != objProto, 0)) return 0;
    const uint32_t pke = pe->kindEpoch;
    if (__builtin_expect((pke >> 8) != epoch, 0)) return 0;
    const uint32_t pk = pke & 0xffu;
    if (pk == CH_PIC_PROTO_METHOD) {
        *outVal = CH_PTAG_CLOSURE | (uint64_t)pe->slot;
        return 1;
    }
    if (pk == CH_PIC_PROTO_INLINE) {
        ChCellHeader hh;
        memcpy(&hh, cage + objProto, sizeof(hh));
        if (__builtin_expect(hh.kind != CH_CELL_OBJECT || hh.extra != pe->holderShape, 0)) return 0;
        uint32_t sv;
        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)pe->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if (pk == CH_PIC_PROTO_DEEP_INLINE) {
        uint32_t hops = pe->slot >> 16;
        const uint32_t sl = pe->slot & 0xffffu;
        uint32_t holder;
        memcpy(&holder, cage + objProto + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(holder == 0u, 0)) return 0;
        while (--hops > 0u) {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0u, 0)) return 0;
        }
        uint32_t sv;
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)sl * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if (pk == CH_PIC_PROTO_OVERFLOW) {
        uint32_t hops = pe->slot >> 16;
        const uint32_t sl = pe->slot & 0xffffu;
        uint32_t holder = objProto;
        while (hops-- > 0u) {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0u, 0)) return 0;
        }
        uint32_t ovf;
        memcpy(&ovf, cage + holder + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovf == 0u, 0)) return 0;
        uint32_t sv;
        memcpy(&sv, cage + ovf + sizeof(ChSmallValueArrayCell) + (size_t)sl * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if (pk == CH_PIC_PROTO_ABSENT) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    return 0;
}

/* Inline megamorphic method closure lookup through vm->megaGetCache (zero ChPic4 scan).
 * Handles CH_PIC_PROTO_METHOD directly, and upgrades CH_PIC_PROTO_INLINE / DEEP_INLINE
 * entries in place when jitEnabled == 0 and the resolved closure lives in old gen. */
static inline __attribute__((always_inline)) int ch_interp_mega_method_closure_off(
    const ChVmState *vm,
    const uint8_t *cage,
    const ChFuncMeta *fm,
    uint64_t objVal,
    uint32_t atomId,
    uint32_t *outClOff
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || (oc.header.flags & CH_FLAG_ARGUMENTS) != 0, 0)) return 0;
    const uint32_t objProto = oc.proto;
    if (__builtin_expect(objProto == 0, 0)) return 0;
    if (__builtin_expect(vm->megaGetCache == NULL, 0)) return 0;
    const uint32_t globalAtom = (atomId < fm->atomMapCount) ? fm->atomMap[atomId] : atomId;
    if (__builtin_expect(globalAtom == 0u, 0)) return 0;
    ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(oc.header.extra ^ objProto, globalAtom)];
    const uint32_t epoch = vm->picEpoch;
    if (__builtin_expect(me->shapeId != oc.header.extra || me->atomId != globalAtom || me->aux != objProto, 0)) return 0;
    const uint32_t ke = me->kindEpoch;
    uint32_t slot = me->slot;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_METHOD), 1)) {
        *outClOff = slot;
        return 1;
    }
    uint32_t holder = objProto;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
        /* holder == objProto */
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE)) {
        uint32_t hops = slot >> 16;
        slot &= 0xffffu;
        do {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0, 0)) return 0;
        } while (--hops > 0);
    } else {
        return 0;
    }
    ChCellHeader hh;
    memcpy(&hh, cage + holder, sizeof(hh));
    if (__builtin_expect(hh.kind != CH_CELL_OBJECT || hh.extra != me->holderShape, 0)) return 0;
    uint32_t sv;
    memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) return 0;
    const uint32_t clOff = sv & ~7u;
    if (vm->jitEnabled == 0u && clOff != 0u) {
        ChCellHeader ch;
        memcpy(&ch, cage + clOff, sizeof(ch));
        if ((ch.flags & CH_FLAG_CLASS_CTOR) == 0u && (ch.extra & CH_UNMAT_FN_BIT) == 0u) {
            if ((ch.flags & CH_FLAG_OLD_GEN) == 0u) {
                ((ChVmState *)vm)->hasNurseryMethodInPIC = 1u;
            }
            me->slot = clOff;
            me->kindEpoch = (epoch << 8) | CH_PIC_PROTO_METHOD;
        }
    }
    *outClOff = clOff;
    return 1;
}

/* Closure-only variant of ch_interp_get_method_fast for the hot tail-call CALL_METHOD handler:
 * returns 1 and writes the raw closure cage offset (clOff) ONLY when the resolved property is a
 * CH_STAG_CLOSURE, avoiding CH_PTAG_CLOSURE tag/untag and ch_unpack_sv_hot bloat on the hot path.
 * Upgrades old-gen prototype method hits in place to CH_PIC_PROTO_METHOD when vm->jitEnabled == 0
 * so subsequent calls resolve directly from the receiver's 16-byte ChObjectCell header+proto. */
static inline __attribute__((always_inline)) int ch_interp_get_method_closure_off(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    ChPic4 *ic,
    uint32_t *outClOff
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) return 0;
    const uint32_t shapeId = oc.header.extra;
    const uint64_t wantKey = (uint64_t)shapeId | ((uint64_t)oc.proto << 32);
    ChPicEntry *e0 = &ic->entries[0];
    uint64_t ek0;
    memcpy(&ek0, e0, 8);
    if (__builtin_expect(ek0 != wantKey, 0)) {
        uint64_t ek;
        memcpy(&ek, &ic->entries[1], 8);
        if (ek == wantKey) {
            e0 = &ic->entries[1];
        } else if ((ic->entries[1].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (memcpy(&ek, &ic->entries[2], 8), ek == wantKey)) {
            e0 = &ic->entries[2];
        } else if ((ic->entries[1].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (ic->entries[2].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (memcpy(&ek, &ic->entries[3], 8), ek == wantKey)) {
            e0 = &ic->entries[3];
        } else {
            /* Rare own-inline closure method (entries keyed only by shapeId). */
            e0 = NULL;
            for (int i = 0; i < 4; i++) {
                const uint32_t ki = ic->entries[i].kindEpoch & 0xffu;
                if (ki == CH_PIC_EMPTY) break;
                if (ic->entries[i].shapeId == shapeId && ki == CH_PIC_OWN_INLINE) {
                    e0 = &ic->entries[i];
                    break;
                }
            }
            if (e0 == NULL) return 0;
        }
    }
    const uint32_t ke = e0->kindEpoch;
    uint32_t slot = e0->slot;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_METHOD), 1)) {
        *outClOff = slot;
        return 1;
    }
    uint32_t holder;
    uint32_t sv;
    int isProto = 1;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_INLINE), 1)) {
        const uint32_t objProto = oc.proto;
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        holder = objProto;
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE)) {
        const uint32_t objProto = oc.proto;
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        uint32_t hops = slot >> 16;
        slot &= 0xffffu;
        memcpy(&holder, cage + objProto + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(holder == 0, 0)) return 0;
        if (__builtin_expect(hops > 1u, 0)) {
            while (--hops > 0u) {
                memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                if (__builtin_expect(holder == 0, 0)) return 0;
            }
        }
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_OVERFLOW) && slot < 0x10000u) {
        const uint32_t objProto = oc.proto;
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + objProto + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0, 0)) return 0;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
    } else if ((ke & 0xffu) == CH_PIC_OWN_INLINE) {
        isProto = 0;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else {
        return 0;
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) return 0;
    const uint32_t clOff = sv & ~7u;
    if (isProto && vm->jitEnabled == 0u && clOff != 0u) {
        ChCellHeader ch;
        memcpy(&ch, cage + clOff, sizeof(ch));
        if ((ch.flags & CH_FLAG_CLASS_CTOR) == 0u && (ch.extra & CH_UNMAT_FN_BIT) == 0u) {
            if ((ch.flags & CH_FLAG_OLD_GEN) == 0u) {
                ((ChVmState *)vm)->hasNurseryMethodInPIC = 1u;
            }
            e0->slot = clOff;
            e0->kindEpoch = (epoch << 8) | CH_PIC_PROTO_METHOD;
        }
    }
    *outClOff = clOff;
    return isProto ? 1 : 2;
}

/* Inline prototype / own-overflow / proto-absent property reader for CH_XOP_GET_PROP_PROTO.
 * Avoids out-of-line ch_pic_get_prop_poly calls on hot prototype GET_PROP sites (such as
 * `this.initialize` in Class.create or inherited defaults). Upgrades old-gen closure hits
 * in place to CH_PIC_PROTO_METHOD when vm->jitEnabled == 0. */
static inline __attribute__((always_inline)) int ch_interp_get_prop_proto_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    ChPic4 *ic,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) return 0;
    const uint32_t shapeId = oc.header.extra;
    const uint64_t wantKey = (uint64_t)shapeId | ((uint64_t)oc.proto << 32);
    ChPicEntry *e0 = &ic->entries[0];
    uint64_t ek0;
    memcpy(&ek0, e0, 8);
    if (__builtin_expect(ek0 != wantKey, 0)) {
        uint64_t ek;
        memcpy(&ek, &ic->entries[1], 8);
        if (ek == wantKey) {
            e0 = &ic->entries[1];
        } else if ((ic->entries[1].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (memcpy(&ek, &ic->entries[2], 8), ek == wantKey)) {
            e0 = &ic->entries[2];
        } else if ((ic->entries[1].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (ic->entries[2].kindEpoch & 0xffu) != CH_PIC_EMPTY &&
                   (memcpy(&ek, &ic->entries[3], 8), ek == wantKey)) {
            e0 = &ic->entries[3];
        } else {
            e0 = NULL;
            for (int i = 0; i < 4; i++) {
                const uint32_t ki = ic->entries[i].kindEpoch & 0xffu;
                if (ki == CH_PIC_EMPTY) break;
                if (ic->entries[i].shapeId == shapeId &&
                    (ki == CH_PIC_OWN_INLINE || ki == CH_PIC_OWN_OVERFLOW)) {
                    e0 = &ic->entries[i];
                    break;
                }
            }
            if (e0 == NULL) return 0;
        }
    }
    const uint32_t ke = e0->kindEpoch;
    uint32_t slot = e0->slot;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_PROTO_METHOD), 1)) {
        *outVal = CH_PTAG_CLOSURE | (uint64_t)slot;
        return 1;
    }
    if ((ke & 0xffu) == CH_PIC_OWN_INLINE) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if ((ke & 0xffu) == CH_PIC_OWN_OVERFLOW) {
        if (__builtin_expect(oc.overflow == 0u, 0)) return 0;
        uint32_t sv;
        memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    if (__builtin_expect((ke >> 8) != epoch, 0)) return 0;
    const uint32_t kind = ke & 0xffu;
    const uint32_t objProto = oc.proto;
    if (__builtin_expect(objProto == 0u || objProto != e0->aux, 0)) return 0;
    if (kind == CH_PIC_PROTO_ABSENT) {
        ChCellHeader ph;
        memcpy(&ph, cage + objProto, sizeof(ph));
        if (__builtin_expect(ph.kind == CH_CELL_OBJECT && ph.extra == slot, 1)) {
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
        return 0;
    }
    uint32_t sv;
    if (kind == CH_PIC_PROTO_INLINE) {
        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (kind == CH_PIC_PROTO_DEEP_INLINE) {
        uint32_t hops = slot >> 16;
        uint32_t hSlot = slot & 0xffffu;
        uint32_t holder = objProto;
        do {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0u, 0)) return 0;
        } while (--hops > 0u);
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)hSlot * 4u, 4);
    } else if (kind == CH_PIC_PROTO_OVERFLOW) {
        uint32_t hops = slot >> 16;
        uint32_t ovfIdx = slot & 0xffffu;
        uint32_t holder = objProto;
        while (hops > 0u) {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0u, 0)) return 0;
            hops--;
        }
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + holder + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0u, 0)) return 0;
        uint32_t ovfLen;
        memcpy(&ovfLen, cage + ovfOff + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(ovfIdx >= ovfLen, 0)) return 0;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)ovfIdx * 4u, 4);
    } else {
        return 0;
    }
    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
        const uint32_t clOff = sv & ~7u;
        if (vm->jitEnabled == 0u && clOff != 0u) {
            ChCellHeader ch;
            memcpy(&ch, cage + clOff, sizeof(ch));
            if ((ch.flags & CH_FLAG_CLASS_CTOR) == 0u && (ch.extra & CH_UNMAT_FN_BIT) == 0u) {
                if ((ch.flags & CH_FLAG_OLD_GEN) == 0u) {
                    ((ChVmState *)vm)->hasNurseryMethodInPIC = 1u;
                }
                e0->slot = clOff;
                e0->kindEpoch = (epoch << 8) | CH_PIC_PROTO_METHOD;
            }
        }
        *outVal = CH_PTAG_CLOSURE | (uint64_t)clOff;
        return 1;
    }
    *outVal = ch_unpack_sv_hot(cage, sv);
    return 1;
}

/* Always-inline global PIC lookup returning raw SmallValue (no double/tag unpack) for
 * spill-free leaf handlers in ch_tc_x_call_method_leaf. */
static inline __attribute__((always_inline)) int ch_tc_get_global_sv_inline(
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint32_t *outSv
) {
    const ChPicEntry *e0 = &ic->entries[0];
    const uint32_t ke = e0->kindEpoch;
    if (__builtin_expect((ke >> 8) != epoch, 0)) return 0;
    const uint32_t kind = ke & 0xffu;
    uint32_t sv;
    if (__builtin_expect(kind == CH_PIC_OWN_OVERFLOW, 1)) {
        ChObjectCell obj;
        memcpy(&obj, cage + globalOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId != obj.header.extra || obj.overflow == 0u, 0)) return 0;
        memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
    } else if (kind == CH_PIC_GLOBAL_LEX_INLINE) {
        if (__builtin_expect(globalLexOff == 0u, 0)) return 0;
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalLexOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId != shapeId, 0)) return 0;
        memcpy(&sv, cage + globalLexOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
    } else if (kind == CH_PIC_OWN_INLINE) {
        uint32_t shapeId;
        memcpy(&shapeId, cage + globalOff + offsetof(ChCellHeader, extra), 4);
        if (__builtin_expect(e0->shapeId != shapeId, 0)) return 0;
        memcpy(&sv, cage + globalOff + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    } else if (kind == CH_PIC_GLOBAL_LEX_OVERFLOW) {
        if (__builtin_expect(globalLexOff == 0u, 0)) return 0;
        ChObjectCell obj;
        memcpy(&obj, cage + globalLexOff, sizeof(obj));
        if (__builtin_expect(e0->shapeId != obj.header.extra || obj.overflow == 0u, 0)) return 0;
        memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
    } else {
        return 0;
    }
    *outSv = sv;
    return 1;
}

/* Always-inline global PIC lookup for spill-free tail-call handlers (ch_tc_get_global and leaves). */
static inline __attribute__((always_inline)) int ch_tc_get_global_inline(
    const uint8_t *cage,
    uint32_t epoch,
    uint32_t globalOff,
    uint32_t globalLexOff,
    const ChPic4 *ic,
    uint64_t *outVal
) {
    uint32_t sv;
    if (__builtin_expect(!ch_tc_get_global_sv_inline(cage, epoch, globalOff, globalLexOff, ic, &sv), 0)) return 0;
    *outVal = ch_unpack_sv_hot(cage, sv);
    return 1;
}

/* Always-inline typeof for spill-free ch_tc_typeof and CH_LEAF_ARG0_TYPEOF_IS. */
static inline __attribute__((always_inline)) uint64_t ch_tc_typeof_inline(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t val
) {
    if (ch_is_number(val)) return vm->typeofNumber;
    if (val == CH_ETAG_UNDEFINED) return vm->typeofUndefined;
    if (val == CH_ETAG_FALSE || val == CH_ETAG_TRUE) return vm->typeofBoolean;
    if (val == CH_ETAG_NULL) return vm->typeofObject;
    if (ch_is_string(val)) return vm->typeofString;
    if (ch_is_closure(val)) return vm->typeofFunction;
    if (ch_is_cell(val)) {
        const uint32_t off = ch_as_ptr(val);
        if (off != 0u) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_SYMBOL) return vm->typeofSymbol;
            if (hdr.kind == CH_CELL_BIGINT) return vm->typeofBigInt;
        }
        return vm->typeofUndefined;
    }
    if (ch_is_object(val)) {
        const uint32_t off = ch_as_ptr(val);
        if (off != 0u) {
            if (__builtin_expect(off == vm->functionProto, 0)) return vm->typeofFunction;
            if (__builtin_expect(vm->allFunctionProtoCount > 0u, 0)) {
                for (uint32_t i = 0u; i < vm->allFunctionProtoCount; i++) {
                    if (vm->allFunctionProtos[i] == off) return vm->typeofFunction;
                }
            }
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN) return vm->typeofFunction;
            if (__builtin_expect(hdr.kind == CH_CELL_PROXY, 0)) {
                return (hdr.aux & CH_PROXY_CALLABLE) ? vm->typeofFunction : vm->typeofObject;
            }
        }
        return vm->typeofObject;
    }
    return vm->typeofUndefined;
}

static inline __attribute__((always_inline)) int ch_interp_pack_sv_noalloc(uint64_t v, uint32_t *outSv);

/* Always-inline owned boxed-double / sv packing for spill-free ch_tc_construct_leaf. */
static inline __attribute__((always_inline)) int ch_tc_pack_sv_owned_inline(
    ChVmState *vm,
    uint8_t *cage,
    uint64_t v,
    uint32_t *outSv
) {
    if (__builtin_expect(ch_interp_pack_sv_noalloc(v, outSv), 1)) return 1;
    if (v < CH_FIRST_TAG_BITS && vm->gcStress == 0u) {
        const uint32_t off = vm->nurseryPtr;
        const uint32_t next = off + 16u;
        if (__builtin_expect(next <= vm->nurseryEnd, 1)) {
            vm->nurseryPtr = next;
            ChCellHeader hdr = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
            memcpy(cage + off, &hdr, sizeof(hdr));
            memcpy(cage + off + 8u, &v, sizeof(v));
            *outSv = off | CH_STAG_BOXED_DOUBLE;
            return 1;
        }
    }
    return 0;
}

/* Object-only variant of ch_interp_get_method_fast for quickened JSI HostFunction method calls
 * (CH_XOP_CALL_METHOD_JSI): probes the 4-entry PIC once (supporting own-inline, own-overflow,
 * proto-inline, proto-overflow, and deep-proto-inline) and returns the raw CH_STAG_OBJECT offset. */
static inline __attribute__((always_inline)) int ch_interp_get_jsi_method_off(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t objVal,
    const ChPic4 *ic,
    uint32_t *outObjOff
) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT, 0)) return 0;
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(e0->shapeId != hdr.extra, 0)) {
        const ChPicEntry *end = &ic->entries[4];
        ++e0;
#pragma clang loop unroll(disable)
        while (e0 != end) {
            if (e0->shapeId == hdr.extra) goto found;
            if ((e0->kindEpoch & 0xffu) == CH_PIC_EMPTY) return 0;
            ++e0;
        }
        return 0;
    }
found:;
    const uint32_t ke = e0->kindEpoch;
    uint32_t slot = e0->slot;
    uint32_t sv;
    if (__builtin_expect(ke == ((epoch << 8) | CH_PIC_OWN_INLINE), 1)) {
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_OWN_OVERFLOW)) {
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0, 0)) return 0;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_INLINE)) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_OVERFLOW) && slot < 0x10000u) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + objProto + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0, 0)) return 0;
        memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
    } else if (ke == ((epoch << 8) | CH_PIC_PROTO_DEEP_INLINE)) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        if (__builtin_expect(objProto == 0 || objProto != e0->aux, 0)) return 0;
        uint32_t hops = slot >> 16;
        slot &= 0xffffu;
        uint32_t holder = objProto;
        do {
            memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
            if (__builtin_expect(holder == 0, 0)) return 0;
        } while (--hops > 0);
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else {
        return 0;
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return 0;
    *outObjOff = sv & ~7u;
    return 1;
}

/* Predicate for CH_CELL_NATIVE_FN fast kinds eligible for adaptive CH_XOP_CALL_BUILTIN
 * quickening on CH_OP_CALL: pure C builtins, bound functions, calls with an argument list
 * (__ch_call_with_this), and Reflect.construct / super(). */
static inline int ch_is_call_builtin_quicken_kind(uint16_t aux) {
    if (aux == CH_NATIVE_FAST_NONE) return 0;
    switch (aux) {
    case CH_NATIVE_FAST_GEN_NEXT:
    case CH_NATIVE_FAST_GEN_RETURN:
    case CH_NATIVE_FAST_GEN_THROW:
    case CH_NATIVE_FAST_ASYNC_GEN_NEXT:
    case CH_NATIVE_FAST_ASYNC_GEN_RESUME:
    case CH_NATIVE_FAST_ASYNC_CALL_METHOD:
    case CH_NATIVE_FAST_FN_CALL:
    case CH_NATIVE_FAST_FN_APPLY:
    case CH_NATIVE_FAST_ARRAY_FOR_EACH:
    case CH_NATIVE_FAST_ARRAY_MAP:
    case CH_NATIVE_FAST_ARRAY_FILTER:
    case CH_NATIVE_FAST_ARRAY_SOME:
    case CH_NATIVE_FAST_ARRAY_EVERY:
    case CH_NATIVE_FAST_ARRAY_FIND:
    case CH_NATIVE_FAST_ARRAY_FIND_INDEX:
    case CH_NATIVE_FAST_ARRAY_FIND_LAST:
    case CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX:
    case CH_NATIVE_FAST_ARRAY_REDUCE:
    case CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT:
    case CH_NATIVE_FAST_ARRAY_FLAT_MAP:
    case CH_NATIVE_FAST_ARRAY_SORT:
    case CH_NATIVE_FAST_ARRAY_TO_SORTED:
    case CH_NATIVE_FAST_MAP_FOR_EACH:
    case CH_NATIVE_FAST_SET_FOR_EACH:
        return 0;
    default:
        return 1;
    }
}

/* Predicate for pure non-frame-pushing C builtins handled directly by ch_interp_call_builtin. */
static inline int ch_is_direct_interp_builtin_kind(uint16_t aux) {
    return ch_is_call_builtin_quicken_kind(aux) &&
           aux != CH_NATIVE_FAST_BOUND &&
           aux != CH_NATIVE_FAST_REFLECT_APPLY &&
           aux != CH_NATIVE_FAST_REFLECT_CONSTRUCT &&
           aux != CH_NATIVE_FAST_CONSTRUCT_ARGS &&
           aux != CH_NATIVE_FAST_CONSTRUCT_FORWARD;
}

/* Predicate for CH_CELL_NATIVE_FN fast kinds eligible for adaptive CH_XOP_CALL_THIS_BUILTIN
 * quickening on CH_OP_CALL_THIS: all C builtins, call/apply/bound, and C array/collection loops. */
static inline int ch_is_call_this_builtin_quicken_kind(uint16_t aux) {
    if (aux == CH_NATIVE_FAST_NONE) return 0;
    switch (aux) {
    case CH_NATIVE_FAST_ASYNC_GEN_NEXT:
    case CH_NATIVE_FAST_ASYNC_GEN_RESUME:
    case CH_NATIVE_FAST_ASYNC_CALL_METHOD:
    case CH_NATIVE_FAST_REFLECT_CONSTRUCT:
    case CH_NATIVE_FAST_CONSTRUCT_ARGS:
    case CH_NATIVE_FAST_CONSTRUCT_FORWARD:
        return 0;
    default:
        return 1;
    }
}

/* Interpreter-only SmallValue pack with no allocation: SMI-range integers (not -0), the pointer
 * tags, and the immediates. Returns 0 for every other number (those need a heap double), so the
 * caller takes the general path. For the values it accepts, it produces the same SmallValue as
 * ch_try_pack_sv_fast. */
static inline __attribute__((always_inline)) int ch_interp_pack_sv_noalloc(uint64_t v, uint32_t *outSv) {
    if (v < CH_FIRST_TAG_BITS) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_JCVT)
        const double d = ch_u64_to_f64(v);
        int32_t i;
        uint32_t exact;
        __asm__("fjcvtzs %w0, %d2\n\tcset %w1, eq" : "=r"(i), "=r"(exact) : "w"(d) : "cc");
        if (__builtin_expect(exact == 0u || ((uint32_t)i + 268435456u) >= 536870912u, 0)) {
            return 0;
        }
        *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
        return 1;
#elif defined(__aarch64__)
        /* FCVTZS saturates and maps NaN to 0, so the round trip rejects every non-integral, NaN,
         * or out-of-range value; the unsigned compare applies the 29-bit SMI range, and the bit
         * compare rejects -0 (which round-trips through 0). */
        const double d = ch_u64_to_f64(v);
        const int64_t i = vcvtd_s64_f64(d);
        if ((double)i != d || (uint64_t)i + 268435456u >= 536870912u || v == UINT64_C(0x8000000000000000)) {
            return 0;
        }
        *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
        return 1;
        return 0;
#else
        return ch_try_pack_sv_noalloc(v, outSv);
#endif
    }
    const uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT)  { *outSv = ((uint32_t)v) | CH_STAG_OBJECT;  return 1; }
    if (ptag == CH_PTAG_STRING)  { *outSv = ((uint32_t)v) | CH_STAG_STRING;  return 1; }
    if (ptag == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    if (ptag == CH_PTAG_CELL)    { *outSv = ((uint32_t)v) | CH_STAG_CELL;    return 1; }
    if ((v & CH_ETAG_MASK) == CH_ETAG_HOST_CAP) {
        *outSv = (((uint32_t)v) << 3) | CH_STAG_HOST_CAP;
        return 1;
    }
    if (v == CH_ETAG_UNDEFINED) { *outSv = CH_SV_UNDEFINED; return 1; }
    if (v == CH_ETAG_NULL)      { *outSv = CH_SV_NULL;      return 1; }
    if (v == CH_ETAG_FALSE)     { *outSv = CH_SV_FALSE;     return 1; }
    if (v == CH_ETAG_TRUE)      { *outSv = CH_SV_TRUE;      return 1; }
    *outSv = CH_SV_EMPTY;
    return 1;
}

/* The atom that the string or symbol key at `kOff` keeps, or 0. For the quickened element handlers. */
// @ref LLP 0001#string-inline-pad -- ASCII ChStringInlineCell.pad (len > 0) caches its global atomId
static inline __attribute__((always_inline)) uint32_t ch_interp_key_atom(const uint8_t *cage, uint32_t kOff, int isSymbol) {
    if (isSymbol) {
        ChSymbolCell cell;
        memcpy(&cell, cage + kOff, sizeof(cell));
        return cell.header.kind == CH_CELL_SYMBOL ? cell.atomId : 0u;
    }
    ChStringInlineCell cell;
    memcpy(&cell, cage + kOff, sizeof(cell));
    return cell.header.kind == CH_CELL_STRING_INLINE && (cell.header.flags & CH_FLAG_ASCII) != 0u && cell.header.extra != 0u
        ? cell.pad : 0u;
}

/* Interpreter-only read with a string or symbol key for quickened CH_XOP_GET_ELEM_BYVAL and
 * CH_XOP_GET_ELEM_SYMBOL. Zero function calls and zero stack frame in preserve_none handlers.
 * Symbols, and ASCII strings with a cached global atomId, probe vm->megaGetCache / vm->absentCache in
 * O(1); other keys tail-call ch_tc_get_elem_slow (which probes vm->byValGet via ch_get_elem_fast). */
static inline __attribute__((always_inline)) int ch_interp_byval_get_fast(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    int isSymbol,
    uint64_t *outVal
) {
    if (__builtin_expect(!ch_is_object(objVal) || !(isSymbol ? ch_is_cell(keyVal) : ch_is_string(keyVal)) || vm->megaGetCache == NULL, 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    const uint32_t kOff = ch_as_ptr(keyVal);
    if (__builtin_expect(off == 0u || kOff == 0u, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & CH_FLAG_ARGUMENTS) != 0u, 0)) return 0;
    const uint32_t shapeId = hdr.extra;
    const uint32_t atom = ch_interp_key_atom(cage, kOff, isSymbol);
    if (__builtin_expect(atom == 0u, 0)) return 0;
    const uint32_t epoch = vm->picEpoch;
    const ChMegaGetEntry *me = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId, atom)];
    const uint32_t ownInlineKE = (epoch << 8) | CH_PIC_OWN_INLINE;
    if (__builtin_expect(((me->shapeId ^ shapeId) | (me->atomId ^ atom) | (me->kindEpoch ^ ownInlineKE)) == 0u, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, 4);
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    const uint32_t ownOvfKE = (epoch << 8) | CH_PIC_OWN_OVERFLOW;
    if (((me->shapeId ^ shapeId) | (me->atomId ^ atom) | (me->kindEpoch ^ ownOvfKE)) == 0u) {
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff != 0u, 1)) {
            uint32_t sv;
            memcpy(&sv, cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)me->slot * 4u, 4);
            *outVal = ch_unpack_sv_hot(cage, sv);
            return 1;
        }
    }
    uint32_t objProto;
    memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
    if (objProto != 0u) {
        const ChMegaGetEntry *pe = &vm->megaGetCache[CH_MEGA_GET_INDEX(shapeId ^ objProto, atom)];
        const uint32_t protoKE = (epoch << 8) | CH_PIC_PROTO_INLINE;
        if (((pe->shapeId ^ shapeId) | (pe->atomId ^ atom) | (pe->aux ^ objProto) | (pe->kindEpoch ^ protoKE)) == 0u) {
            ChCellHeader hh;
            memcpy(&hh, cage + objProto, sizeof(hh));
            if (hh.kind == CH_CELL_OBJECT && hh.extra == pe->holderShape) {
                uint32_t sv;
                memcpy(&sv, cage + objProto + sizeof(ChObjectCell) + (size_t)pe->slot * 4u, 4);
                *outVal = ch_unpack_sv_hot(cage, sv);
                return 1;
            }
        }
        if (vm->absentCache != NULL) {
            const ChAbsentCacheEntry *ae = &vm->absentCache[CH_ABSENT_CACHE_INDEX(shapeId, atom)];
            if (((ae->shapeId ^ shapeId) | (ae->atomId ^ atom) | (ae->protoOff ^ objProto) | (ae->epoch ^ epoch)) == 0u) {
                ChObjectCell po;
                memcpy(&po, cage + objProto, sizeof(po));
                if (po.header.kind == CH_CELL_OBJECT && po.header.extra == ae->protoShape) {
                    *outVal = CH_ETAG_UNDEFINED;
                    return 1;
                }
            }
        }
    }
    return 0;
}

/* Interpreter-only write with a string or symbol key for quickened CH_XOP_SET_ELEM_BYVAL and
 * CH_XOP_SET_ELEM_SYMBOL. Zero function calls and zero stack frame in preserve_none handlers.
 * Symbols, and ASCII strings with a cached global atomId, probe vm->megaSetCache in O(1); other keys
 * and boxed-double or barrier stores tail-call ch_tc_set_elem_slow (which probes vm->byValSet via
 * ch_set_elem_fast and ch_mega_set_fast). */
static inline __attribute__((always_inline)) int ch_interp_byval_set_fast(
    const ChVmState *vm,
    uint8_t *cage,
    uint64_t objVal,
    uint64_t keyVal,
    int isSymbol,
    uint64_t val
) {
    if (__builtin_expect(!ch_is_object(objVal) || !(isSymbol ? ch_is_cell(keyVal) : ch_is_string(keyVal)) || vm->megaSetCache == NULL, 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    const uint32_t kOff = ch_as_ptr(keyVal);
    if (__builtin_expect(off == 0u || kOff == 0u || off == vm->arrayProto, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) return 0;
    const uint32_t atom = ch_interp_key_atom(cage, kOff, isSymbol);
    uint32_t sv;
    if (__builtin_expect(atom == 0u || !ch_interp_pack_sv_noalloc(val, &sv), 0)) return 0;
    const uint32_t shapeId = hdr.extra;
    const uint32_t epoch = vm->picEpoch;
    const ChMegaSetEntry *me = &vm->megaSetCache[CH_MEGA_SET_INDEX(shapeId, atom)];
    if (__builtin_expect(((me->shapeId ^ shapeId) | (me->atomId ^ atom) | ((me->kindEpoch >> 8) ^ epoch)) != 0u, 0)) {
        return 0;
    }
    const uint32_t mkind = me->kindEpoch & 0xffu;
    if (mkind == CH_PIC_OWN_INLINE) {
        if (__builtin_expect((hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) return 0;
        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, &sv, 4);
        return 1;
    }
    if (mkind == CH_PIC_OWN_OVERFLOW) {
        uint32_t ovfOff;
        memcpy(&ovfOff, cage + off + offsetof(ChObjectCell, overflow), 4);
        if (__builtin_expect(ovfOff == 0u, 0)) return 0;
        uint8_t ovfFlags = cage[ovfOff + 1u];
        if (__builtin_expect((ovfFlags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) return 0;
        memcpy(cage + ovfOff + sizeof(ChSmallValueArrayCell) + (size_t)me->slot * 4u, &sv, 4);
        return 1;
    }
    if (mkind == CH_PIC_ADD_INLINE_PROTO &&
        (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER)) == 0u) {
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
        const uint32_t slot = CH_PIC_ADD_PROTO_SLOT(me->slot);
        if (__builtin_expect(objProto == me->aux && slot < hdr.aux, 1)) {
            memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
            hdr.extra = CH_PIC_ADD_PROTO_SHAPE(me->slot);
            memcpy(cage + off, &hdr, sizeof(hdr));
            return 1;
        }
    }
    if (isSymbol && mkind == CH_PIC_ADD_INLINE && me->pad == CH_MEGA_SET_DEFINE_KEY && me->slot < hdr.aux &&
        (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER)) == 0u) {
        memcpy(cage + off + sizeof(ChObjectCell) + (size_t)me->slot * 4u, &sv, 4);
        hdr.extra = me->aux;
        memcpy(cage + off, &hdr, sizeof(hdr));
        return 1;
    }
    return 0;
}

/* A write with a computed key that has the atom `atom`. `isCold`: the function runs for the first time and has no
 * caches, so the write uses the shape. */
static int ch_interp_set_elem_atom(ChVmState *vm, uint64_t obj, uint64_t key, uint32_t atom, uint64_t val, int isCold) {
    uint32_t oldShape = 0u;
    const int wantByVal = !isCold && ch_is_string(key) && ch_is_object(obj) && ch_as_ptr(obj) != 0u;
    if (wantByVal) {
        memcpy(&oldShape, vm->cageBase + ch_as_ptr(obj) + offsetof(ChCellHeader, extra), 4);
    }
    if (ch_mega_set_fast(vm, obj, atom, val, 0, NULL)) {
        if (wantByVal) ch_record_byval_set(vm, oldShape, obj, key, atom);
        return 1;
    }
    if (ch_private_key_bits(vm->cageBase, key) != 0u) return ch_private_set(vm, obj, key, val);
    if (ch_plain_set_prop_cached(vm, obj, atom, val, 0, NULL, !isCold)) {
        if (wantByVal) ch_record_byval_set(vm, oldShape, obj, key, atom);
        return 1;
    }
    return 0;
}

/* Predicate for the functions that CH_XOP_CALL_METHOD_BUILTIN calls: all native functions (the
 * handler of kind 0 calls Swift) but construct helpers, bound functions, and async generators. */
static inline int ch_is_builtin_quicken_kind(uint16_t aux) {
    switch (aux) {
    case CH_NATIVE_FAST_BOUND:
    case CH_NATIVE_FAST_ASYNC_GEN_NEXT:
    case CH_NATIVE_FAST_ASYNC_GEN_RESUME:
    case CH_NATIVE_FAST_ASYNC_CALL_METHOD:
    case CH_NATIVE_FAST_REFLECT_CONSTRUCT:
    case CH_NATIVE_FAST_CONSTRUCT_ARGS:
    case CH_NATIVE_FAST_CONSTRUCT_FORWARD:
        return 0;
    default:
        return 1;
    }
}

/* PIC kind predicate for adaptive CH_XOP_CALL_METHOD_BUILTIN quickening. */
static inline int ch_is_builtin_quicken_pic_entry(const ChPicEntry *e0, uint32_t epoch) {
    const uint32_t ke = e0->kindEpoch;
    if ((ke >> 8) != epoch) return 0;
    const uint32_t k = ke & 0xffu;
    return k == CH_PIC_ARRAY_PROTO_INLINE || k == CH_PIC_PROTO_INLINE ||
           k == CH_PIC_OWN_INLINE || k == CH_PIC_OWN_OVERFLOW ||
           (k == CH_PIC_PROTO_OVERFLOW && e0->slot < 0x10000u) ||
           k == CH_PIC_PROTO_DEEP_INLINE || k == CH_PIC_STRING_PROTO_INLINE ||
           k == CH_PIC_NUMBER_PROTO_INLINE || k == CH_PIC_DATAVIEW_PROTO_INLINE ||
           k == CH_PIC_FN_OWN_INLINE || k == CH_PIC_CLOSURE_PROTO_INLINE ||
           k == CH_PIC_NATIVE_PROTO_INLINE;
}

/* Single-entry receiver + PIC lookup for polymorphic builtin method probes in
 * ch_tc_builtin_method_off_any (out-of-line so ch_tc_x_call_method_builtin_dead stays compact). */
static CH_NOINLINE int ch_interp_get_builtin_method_off_entry(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t recv,
    const ChPicEntry *e0,
    uint32_t *outFnOff
) {
    const uint32_t ke0 = e0->kindEpoch;
    if (__builtin_expect((ke0 >> 8) != epoch, 0)) return 0;
    const uint32_t k0 = ke0 & 0xffu;
    uint32_t sv;
    if (k0 == CH_PIC_ARRAY_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        const uint32_t holder = e0->aux;
        if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY ||
                (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u ||
                holder == 0u || ac.proto != holder, 0)) {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT ||
                oc.header.extra != e0->shapeId ||
                e0->aux == 0u || oc.proto != e0->aux, 0)) {
            return 0;
        }
        memcpy(&sv, cage + e0->aux + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    } else if (k0 == CH_PIC_OWN_INLINE || k0 == CH_PIC_OWN_OVERFLOW) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT || oc.header.extra != e0->shapeId, 0)) {
            return 0;
        }
        if (k0 == CH_PIC_OWN_INLINE) {
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        } else {
            if (__builtin_expect(oc.overflow == 0u, 0)) return 0;
            memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
        }
    } else if (k0 == CH_PIC_FN_OWN_INLINE) {
        uint32_t holder = 0u;
        if (ch_is_object(recv)) {
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(off == 0u, 0)) return 0;
            ChNativeFnCell nf;
            memcpy(&nf, cage + off, sizeof(nf));
            if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
                    (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                    nf.hostId == 0u, 0)) {
                return 0;
            }
            holder = nf.hostId;
        } else if (ch_is_closure(recv)) {
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(off == 0u, 0)) return 0;
            uint32_t pad;
            memcpy(&pad, cage + off + offsetof(ChClosureCell, pad), 4);
            if (__builtin_expect(pad == 0u, 0)) return 0;
            holder = pad;
        } else {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_DATAVIEW_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChCellHeader dh;
        memcpy(&dh, cage + off, sizeof(dh));
        const uint32_t holder = vm->dataViewProto;
        if (__builtin_expect(dh.kind != CH_CELL_DATA_VIEW || (dh.flags & CH_FLAG_TA_HAS_PROPS) != 0u ||
                holder == 0u || holder != e0->aux, 0)) {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_STRING_PROTO_INLINE || k0 == CH_PIC_NUMBER_PROTO_INLINE) {
        const uint32_t holder = (k0 == CH_PIC_STRING_PROTO_INLINE) ? vm->stringProto : vm->numberProto;
        const int okRecv = (k0 == CH_PIC_STRING_PROTO_INLINE) ? ch_is_string(recv) : ch_is_number(recv);
        if (__builtin_expect(!okRecv || holder == 0u || holder != e0->aux, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_CLOSURE_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_closure(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (__builtin_expect(cl.pad != 0u, 0)) return 0;
        const uint32_t denseId = ch_resolve_dense_fn_id(vm, cl.header.extra);
        if (__builtin_expect(denseId == UINT32_MAX, 0)) return 0;
        const ChFuncMeta *cfm = &vm->funcs[denseId];
        if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
                (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast, 0)) {
            return 0;
        }
        const uint32_t holder = vm->functionProto;
        if (__builtin_expect(holder == 0u || holder != e0->aux, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_NATIVE_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
                (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                nf.hostId != 0u || nf.header.extra != e0->aux, 0)) {
            return 0;
        }
        const uint32_t holder = vm->functionProto;
        if (__builtin_expect(holder == 0u, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_PROTO_DEEP_INLINE || k0 == CH_PIC_PROTO_OVERFLOW) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT ||
                oc.header.extra != e0->shapeId ||
                e0->aux == 0u || oc.proto != e0->aux, 0)) {
            return 0;
        }
        if (k0 == CH_PIC_PROTO_OVERFLOW) {
            if (__builtin_expect(e0->slot >= 0x10000u, 0)) return 0;
            uint32_t protoOv;
            memcpy(&protoOv, cage + e0->aux + offsetof(ChObjectCell, overflow), 4);
            if (__builtin_expect(protoOv == 0u, 0)) return 0;
            memcpy(&sv, cage + protoOv + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
        } else {
            uint32_t holder = e0->aux;
            uint32_t hops = e0->slot >> 16;
            while (hops-- != 0u) {
                memcpy(&holder, cage + holder + offsetof(ChObjectCell, proto), 4);
                if (__builtin_expect(holder == 0u, 0)) return 0;
            }
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)(e0->slot & 0xffffu) * 4u, 4);
        }
    } else {
        return 0;
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return 0;
    const uint32_t fnOff = sv & ~7u;
    if (__builtin_expect(fnOff == 0u, 0)) return 0;
    *outFnOff = fnOff;
    return 1;
}

/* Single-probe receiver + PIC lookup for quickened builtin method calls
 * (CH_XOP_CALL_METHOD_BUILTIN_DEAD): resolves array-proto, object-proto/own, string-proto, and
 * native/closure static-method PIC entries to a raw CH_STAG_OBJECT offset in one pass. */
static inline __attribute__((always_inline)) int ch_interp_get_builtin_method_off(
    const ChVmState *vm,
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t recv,
    const ChPic4 *ic,
    uint32_t *outFnOff
) {
    const ChPicEntry *e0 = &ic->entries[0];
    const uint32_t ke0 = e0->kindEpoch;
    if (__builtin_expect((ke0 >> 8) != epoch, 0)) return 0;
    const uint32_t k0 = ke0 & 0xffu;
    uint32_t sv;
    if (k0 == CH_PIC_ARRAY_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        const uint32_t holder = e0->aux;
        if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY ||
                (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u ||
                holder == 0u || ac.proto != holder, 0)) {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT &&
                oc.header.extra == e0->shapeId &&
                e0->aux != 0u && oc.proto == e0->aux, 1)) {
            memcpy(&sv, cage + e0->aux + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        } else {
            return ch_interp_get_jsi_method_off(cage, epoch, recv, ic, outFnOff);
        }
    } else if (k0 == CH_PIC_OWN_INLINE || k0 == CH_PIC_OWN_OVERFLOW) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (__builtin_expect(oc.header.kind == CH_CELL_OBJECT && oc.header.extra == e0->shapeId, 1)) {
            if (k0 == CH_PIC_OWN_INLINE) {
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
            } else {
                if (__builtin_expect(oc.overflow == 0u, 0)) return 0;
                memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e0->slot * 4u, 4);
            }
        } else {
            return ch_interp_get_jsi_method_off(cage, epoch, recv, ic, outFnOff);
        }
    } else if (k0 == CH_PIC_FN_OWN_INLINE) {
        uint32_t holder = 0u;
        if (ch_is_object(recv)) {
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(off == 0u, 0)) return 0;
            ChNativeFnCell nf;
            memcpy(&nf, cage + off, sizeof(nf));
            if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
                    (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                    nf.hostId == 0u, 0)) {
                return 0;
            }
            holder = nf.hostId;
        } else if (ch_is_closure(recv)) {
            const uint32_t off = ch_as_ptr(recv);
            if (__builtin_expect(off == 0u, 0)) return 0;
            uint32_t pad;
            memcpy(&pad, cage + off + offsetof(ChClosureCell, pad), 4);
            if (__builtin_expect(pad == 0u, 0)) return 0;
            holder = pad;
        } else {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_DATAVIEW_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChCellHeader dh;
        memcpy(&dh, cage + off, sizeof(dh));
        const uint32_t holder = vm->dataViewProto;
        if (__builtin_expect(dh.kind != CH_CELL_DATA_VIEW || (dh.flags & CH_FLAG_TA_HAS_PROPS) != 0u ||
                holder == 0u || holder != e0->aux, 0)) {
            return 0;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_STRING_PROTO_INLINE || k0 == CH_PIC_NUMBER_PROTO_INLINE) {
        const uint32_t holder = (k0 == CH_PIC_STRING_PROTO_INLINE) ? vm->stringProto : vm->numberProto;
        const int okRecv = (k0 == CH_PIC_STRING_PROTO_INLINE) ? ch_is_string(recv) : ch_is_number(recv);
        if (__builtin_expect(!okRecv || holder == 0u || holder != e0->aux, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_CLOSURE_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_closure(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (__builtin_expect(cl.pad != 0u, 0)) return 0;
        const uint32_t denseId = ch_resolve_dense_fn_id(vm, cl.header.extra);
        if (__builtin_expect(denseId == UINT32_MAX, 0)) return 0;
        const ChFuncMeta *cfm = &vm->funcs[denseId];
        if (__builtin_expect((cfm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
                (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast, 0)) {
            return 0;
        }
        const uint32_t holder = vm->functionProto;
        if (__builtin_expect(holder == 0u || holder != e0->aux, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else if (k0 == CH_PIC_NATIVE_PROTO_INLINE) {
        if (__builtin_expect(!ch_is_object(recv), 0)) return 0;
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN ||
                (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
                nf.hostId != 0u || nf.header.extra != e0->aux, 0)) {
            return 0;
        }
        const uint32_t holder = vm->functionProto;
        if (__builtin_expect(holder == 0u, 0)) return 0;
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
        const uint32_t slot = e0->slot;
        if (__builtin_expect(slot < ho.header.aux, 1)) {
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        } else {
            if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
            const uint32_t oi = slot - ho.header.aux;
            uint32_t olen;
            memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            if (__builtin_expect(oi >= olen, 0)) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
    } else {
        return ch_interp_get_jsi_method_off(cage, epoch, recv, ic, outFnOff);
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return 0;
    const uint32_t fnOff = sv & ~7u;
    if (__builtin_expect(fnOff == 0u, 0)) return 0;
    *outFnOff = fnOff;
    return 1;
}

/* Single-probe receiver + PIC lookup for quickened static closure method calls
 * (CH_XOP_CALL_METHOD_STATIC, e.g. RenderNode.create / Context.createForChild):
 * resolves CH_PIC_FN_OWN_INLINE on a CH_CELL_CLOSURE (or non-JSI CH_CELL_NATIVE_FN) receiver
 * directly to the raw CH_STAG_CLOSURE offset. */
static inline __attribute__((always_inline)) int ch_interp_get_static_closure_off(
    const uint8_t *cage,
    uint32_t epoch,
    uint64_t recv,
    const ChPic4 *ic,
    uint32_t *outClOff
) {
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(e0->kindEpoch != ((epoch << 8) | CH_PIC_FN_OWN_INLINE), 0)) return 0;
    uint32_t holder = 0u;
    if (__builtin_expect(ch_is_closure(recv), 1)) {
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        memcpy(&holder, cage + off + offsetof(ChClosureCell, pad), 4);
    } else if (ch_is_object(recv)) {
        const uint32_t off = ch_as_ptr(recv);
        if (__builtin_expect(off == 0u, 0)) return 0;
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        if (__builtin_expect(nf.header.kind != CH_CELL_NATIVE_FN || (nf.header.flags & CH_FLAG_JSI_HOST_FN) != 0u, 0)) {
            return 0;
        }
        holder = nf.hostId;
    } else {
        return 0;
    }
    if (__builtin_expect(holder == 0u, 0)) return 0;
    ChObjectCell ho;
    memcpy(&ho, cage + holder, sizeof(ho));
    if (__builtin_expect(ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e0->shapeId, 0)) return 0;
    const uint32_t slot = e0->slot;
    uint32_t sv;
    if (__builtin_expect(slot < ho.header.aux, 1)) {
        memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else {
        if (__builtin_expect(ho.overflow == 0u, 0)) return 0;
        const uint32_t oi = slot - ho.header.aux;
        uint32_t olen;
        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
        if (__builtin_expect(oi >= olen, 0)) return 0;
        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
    }
    if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) return 0;
    const uint32_t clOff = sv & ~7u;
    if (__builtin_expect(clOff == 0u, 0)) return 0;
    *outClOff = clOff;
    return 1;
}

/* Shared PIC lookup for closure, native function, array, and string receivers (defined in DispatchABI.h). */
static inline __attribute__((always_inline)) int ch_interp_get_prim_method(const ChVmState *vm, const uint8_t *cage, uint32_t epoch, uint64_t recv, const ChPic4 *ic, uint64_t *outVal) {
    return ch_get_prim_method_fast(vm, cage, epoch, recv, ic, outVal);
}

/* 1 when vm->absentCache says that the plain object `obj` and its prototype have no property
 * `globalAtom` (see ChAbsentCacheEntry): the read gives undefined. */
CH_HOT_INLINE int ch_interp_absent_cache_hit(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint32_t globalAtom) {
    return ch_absent_cache_hit(vm, cage, obj, globalAtom);
}

/* Reads the property `atom` of an object through megaGetCache and absentCache, for code that has no
 * ChPic4: 1 = the value is in *outVal, 0 = miss, and the other results of ch_mega_get_fast (3 = a JS
 * getter is in *outVal). A value (1) does not depend on the receiver. */
int32_t chamois_cached_get(const ChVmState *vm, uint64_t obj, uint32_t atom, uint64_t *outVal) {
    if (!ch_is_object(obj)) return 0;
    const int hit = ch_mega_get_fast(vm, vm->cageBase, obj, atom, outVal, NULL);
    if (hit != 0) return hit;
    if (!ch_absent_cache_hit(vm, vm->cageBase, obj, atom)) return 0;
    *outVal = CH_ETAG_UNDEFINED;
    return 1;
}

/* The same for `.length` (GET_LENGTH has no atom and no ChPic4). */
int32_t chamois_cached_length(const ChVmState *vm, uint64_t obj, uint64_t *outVal) {
    return chamois_cached_get(vm, obj, vm->lengthAtom, outVal);
}

static inline void ch_sync_before_slow(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip);

/* C versions of the builtins tagged with CH_NATIVE_FAST_* (see JSVM.setNativeFastKind). Each case
 * handles only arguments that need no conversion (no valueOf / toString calls, no allocation) and
 * gives the same result as the Swift builtin. Returns 1 = handled (*out set), 0 = call Swift. */
/* 1 when `ac` has an expando object with the shape of a new RegExp match (`index`, `input`,
 * `groups`): no @@iterator, and no elements that are missing in the dense storage. */
static inline int ch_interp_array_is_match_result(const ChVmState *vm, const uint8_t *cage, const ChArrayCell *ac) {
    if (ac->storage == 0u || vm->regExpResultExpandoShapeId == 0u) return 0;
    uint32_t expOff;
    memcpy(&expOff, cage + ac->storage + offsetof(ChSmallValueArrayCell, pad), 4);
    if (expOff == 0u) return 0;
    ChCellHeader eh;
    memcpy(&eh, cage + expOff, sizeof(eh));
    return eh.extra == vm->regExpResultExpandoShapeId;
}

/* 1 when the default iteration of the CH_CELL_ARRAY `ac` starts with %Array.prototype.values%:
 * the array has no own named properties, or only those of a RegExp match, and its prototype is the
 * main realm's pristine Array.prototype, whose @@iterator is still %Array.prototype.values%. */
static int ch_interp_array_has_intrinsic_iter(const ChVmState *vm, const uint8_t *cage, const ChArrayCell *ac) {
    if (ac->header.kind != CH_CELL_ARRAY ||
        ((ac->header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 && !ch_interp_array_is_match_result(vm, cage, ac)) ||
        ac->proto != vm->arrayProto || vm->arrayProto == 0 || vm->pristineArrayProtoIterSlot == UINT32_MAX) {
        return 0;
    }
    ChObjectCell ap;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    if (ap.header.extra != vm->pristineArrayProtoShape) return 0;
    const uint32_t iterSlot = vm->pristineArrayProtoIterSlot;
    uint32_t iterSv;
    if (iterSlot < ap.header.aux) {
        memcpy(&iterSv, cage + vm->arrayProto + sizeof(ChObjectCell) + (size_t)iterSlot * 4u, 4);
    } else {
        if (ap.overflow == 0) return 0;
        ChSmallValueArrayCell ov;
        memcpy(&ov, cage + ap.overflow, sizeof(ov));
        if (iterSlot - ap.header.aux >= ov.header.extra) return 0;
        memcpy(&iterSv, cage + ap.overflow + sizeof(ChSmallValueArrayCell) + (size_t)(iterSlot - ap.header.aux) * 4u, 4);
    }
    return ch_unpack_sv(cage, iterSv) == vm->argsValuesFn;
}

/* 1 when the active realm's %ArrayIteratorPrototype% is the main realm's pristine one and its
 * `next` is still the builtin (CH_NATIVE_FAST_ARRAY_ITER_NEXT). */
static int ch_interp_array_iter_next_is_intrinsic(const ChVmState *vm, const uint8_t *cage) {
    const uint32_t slot = vm->pristineArrayIterProtoNextSlot;
    if (vm->arrayIterProto == 0 || vm->pristineArrayIterProtoShape == 0 || slot == UINT32_MAX) return 0;
    ChCellHeader aip;
    memcpy(&aip, cage + vm->arrayIterProto, sizeof(aip));
    if (aip.extra != vm->pristineArrayIterProtoShape || slot >= aip.aux) return 0;
    uint32_t sv;
    memcpy(&sv, cage + vm->arrayIterProto + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~CH_STAG_MASK) == 0) return 0;
    ChCellHeader nh;
    memcpy(&nh, cage + (sv & ~CH_STAG_MASK), sizeof(nh));
    return nh.kind == CH_CELL_NATIVE_FN && (nh.flags & CH_FLAG_JSI_HOST_FN) == 0 && nh.aux == CH_NATIVE_FAST_ARRAY_ITER_NEXT;
}

/* __ch_plain_array(value): 1 when a read of the elements 0, 1, 2, ... of `value` gives the same as its
 * iterator, for the elements that exist and for those that do not, and when closing the iterator early does
 * nothing. So `value` is an array with the builtin iterator, %ArrayIteratorPrototype%.next is the builtin,
 * and no prototype has a property with an index name or `return`. */
// @ref LLP 0007#array-patterns -- each condition is necessary, also the shapes of the prototypes
static int ch_interp_plain_array(const ChVmState *vm, uint64_t value) {
    const uint32_t off = ch_as_ptr(value);
    if (!ch_is_object(value) || off == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    /* ch_interp_array_has_intrinsic_iter also compares the shape of Array.prototype. */
    if (!ch_interp_array_has_intrinsic_iter(vm, cage, &ac) || !ch_interp_array_iter_next_is_intrinsic(vm, cage)) return 0;
    if (vm->pristineIteratorProtoShape == 0u || vm->objectProto == 0u) return 0;
    ChObjectCell ap, aip, ip, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&aip, cage + vm->arrayIterProto, sizeof(aip));
    if (ap.proto != vm->objectProto || aip.proto == 0u) return 0;
    memcpy(&ip, cage + aip.proto, sizeof(ip));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return ip.header.extra == vm->pristineIteratorProtoShape && ip.proto == vm->objectProto &&
           op.header.extra == vm->pristineObjectProtoShape && op.proto == 0u;
}

/* Slot `slot` of the object at `off`, inline or in the overflow array. Returns 0 when the object does
 * not have the shape `shape`. */
static int ch_interp_shape_slot(const uint8_t *cage, uint32_t off, uint32_t shape, uint32_t slot, uint32_t *outSv) {
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != shape) return 0;
    if (slot < oc.header.aux) {
        memcpy(outSv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        return 1;
    }
    if (oc.overflow == 0u) return 0;
    ChSmallValueArrayCell ov;
    memcpy(&ov, cage + oc.overflow, sizeof(ov));
    const uint32_t ovIdx = slot - oc.header.aux;
    if (ovIdx >= ov.header.extra) return 0;
    memcpy(outSv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)ovIdx * 4u, 4);
    return 1;
}

/* 1 when the Map (isSet == 0) or Set (isSet == 1) `obj` has the main realm's pristine prototype, whose
 * @@iterator is still the builtin, and no own properties. */
static int ch_interp_coll_has_intrinsic_iter(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint32_t isSet) {
    const uint32_t protoOff = isSet ? vm->setProto : vm->mapProto;
    const uint32_t protoShape = isSet ? vm->setProtoPristineShape : vm->mapProtoPristineShape;
    const uint32_t iterSlot = isSet ? vm->setProtoIterSlot : vm->mapProtoIterSlot;
    const uint64_t expectedFn = isSet ? vm->defaultSetValuesFn : vm->defaultMapEntriesFn;
    if (protoOff == 0u || protoShape == 0u || iterSlot == UINT32_MAX || expectedFn == 0u || vm->collShape == 0u) return 0;
    const uint32_t off = ch_as_ptr(obj);
    if (off == 0u) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->collShape || oc.proto != protoOff) return 0;
    uint32_t sv;
    return ch_interp_shape_slot(cage, protoOff, protoShape, iterSlot, &sv) && ch_unpack_sv(cage, sv) == expectedFn;
}

static int ch_interp_coll_iter_next_is_intrinsic(const ChVmState *vm, const uint8_t *cage, uint32_t isSet) {
    const uint32_t ipOff = isSet ? vm->setIterProto : vm->mapIterProto;
    const uint32_t ipShape = isSet ? vm->setIterProtoPristineShape : vm->mapIterProtoPristineShape;
    const uint32_t nextSlot = isSet ? vm->setIterProtoNextSlot : vm->mapIterProtoNextSlot;
    const uint32_t wantKind = isSet ? CH_NATIVE_FAST_SET_ITER_NEXT : CH_NATIVE_FAST_MAP_ITER_NEXT;
    if (ipOff == 0u || ipShape == 0u || nextSlot == UINT32_MAX) return 0;
    ChObjectCell ip;
    memcpy(&ip, cage + ipOff, sizeof(ip));
    if (ip.header.kind != CH_CELL_OBJECT || ip.header.extra != ipShape || nextSlot >= ip.header.aux) return 0;
    uint32_t nextSv;
    memcpy(&nextSv, cage + ipOff + sizeof(ChObjectCell) + (size_t)nextSlot * 4u, 4);
    if ((nextSv & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
    const uint32_t nOff = nextSv & ~CH_STAG_MASK;
    if (nOff == 0u) return 0;
    ChCellHeader nh;
    memcpy(&nh, cage + nOff, sizeof(nh));
    return nh.kind == CH_CELL_NATIVE_FN && (nh.flags & CH_FLAG_JSI_HOST_FN) == 0 && nh.aux == wantKind;
}

static inline ChCollTable *ch_interp_coll_table(const ChVmState *vm, uint64_t recv, uint32_t isSet);

/* Interpreter-only __ch_iter_close(iterator) for an array iterator whose prototype chain is the
 * main realm's pristine %ArrayIteratorPrototype%, %IteratorPrototype%, and Object.prototype: none
 * of them has `return`, so closing does nothing. */
static int ch_interp_array_iter_close(const ChVmState *vm, uint64_t iterVal) {
    if (!ch_is_object(iterVal) || vm->pristineIteratorProtoShape == 0 || vm->objectProto == 0) {
        return 0;
    }
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(iterVal);
    if (off == 0) return 0;
    ChObjectCell it, aip, ip, op;
    memcpy(&it, cage + off, sizeof(it));
    if (it.header.kind != CH_CELL_OBJECT) return 0;
    uint32_t wantProto = 0u, wantShape = 0u;
    if (vm->arrayIterShape != 0 && it.header.extra == vm->arrayIterShape && vm->arrayIterProto != 0 && vm->pristineArrayIterProtoShape != 0) {
        wantProto = vm->arrayIterProto;
        wantShape = vm->pristineArrayIterProtoShape;
    } else if (vm->mapIterShape != 0 && it.header.extra == vm->mapIterShape && vm->mapIterProto != 0 && vm->mapIterProtoPristineShape != 0) {
        wantProto = vm->mapIterProto;
        wantShape = vm->mapIterProtoPristineShape;
    } else if (vm->setIterShape != 0 && it.header.extra == vm->setIterShape && vm->setIterProto != 0 && vm->setIterProtoPristineShape != 0) {
        wantProto = vm->setIterProto;
        wantShape = vm->setIterProtoPristineShape;
    } else {
        return 0;
    }
    if (it.proto != wantProto) return 0;
    memcpy(&aip, cage + it.proto, sizeof(aip));
    if (aip.header.extra != wantShape || aip.proto == 0) return 0;
    memcpy(&ip, cage + aip.proto, sizeof(ip));
    if (ip.header.extra != vm->pristineIteratorProtoShape || ip.proto != vm->objectProto) return 0;
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return op.header.extra == vm->pristineObjectProtoShape && op.proto == 0;
}

_Static_assert(sizeof(ChSmallValueArrayCell) == sizeof(ChDoubleArrayCell) && offsetof(ChSmallValueArrayCell, len) == offsetof(ChDoubleArrayCell, len),
               "the spread functions use one struct for both kinds of array storage");

/* Copies `n` elements of a packed array to new storage. Returns 0 at a hole. */
static inline int ch_interp_copy_svs(uint8_t *cage, uint8_t *restrict to, const uint8_t *restrict from, uint32_t n) {
    uint32_t holes = 0u, boxes = 0u;
    for (uint32_t i = 0; i < n; i++) {
        /* With the checked memcpy of the system headers, Clang does not use vector instructions here. */
        uint32_t sv;
        __builtin_memcpy(&sv, from + (size_t)i * 4u, 4);
        __builtin_memcpy(to + (size_t)i * 4u, &sv, 4);
        holes |= (uint32_t)(sv == CH_SV_EMPTY);
        boxes |= (uint32_t)((sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE);
    }
    if (holes != 0u) return 0;
    for (uint32_t i = 0; boxes != 0u && i < n; i++) {
        uint32_t sv;
        memcpy(&sv, from + (size_t)i * 4u, 4);
        ch_unshare_boxed_double(cage, sv);
    }
    return 1;
}

static inline int ch_interp_svs_have_hole(const uint8_t *el, uint32_t n) {
    uint32_t holes = 0u;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t sv;
        __builtin_memcpy(&sv, el + (size_t)i * 4u, 4);
        holes |= (uint32_t)(sv == CH_SV_EMPTY);
    }
    return holes != 0u;
}

/* The last argument of __ch_spread_new and __ch_spread_into, which the compiler writes: the number of
 * elements after the spread (0 to 32767). For __ch_spread_new it is -1 when the program cannot see the
 * new array and nothing changes it. */
static inline uint32_t ch_interp_spread_reserve(uint64_t v) {
    uint32_t sv;
    return ch_try_pack_sv_noalloc(v, &sv) && (sv & CH_STAG_MASK) == CH_STAG_SMI && (sv >> 3) <= 32767u ? sv >> 3 : 0u;
}

/* __ch_spread_into(target, src, reserve) when `src` is a plain Array or pristine Set and `target` is a
 * plain Array with no own named properties. Appends all elements in one nursery bump or changes nothing
 * and returns 0. After it, the storage has free space for `reserve` more elements. */
static int ch_interp_spread_array(ChVmState *vm, uint64_t target, uint64_t src, uint32_t reserve) {
    if (vm->gcStress != 0 || !ch_is_object(target) || !ch_is_object(src)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t tOff = ch_as_ptr(target);
    const uint32_t sOff = ch_as_ptr(src);
    if (tOff == 0 || sOff == 0) return 0;
    ChArrayCell tc;
    memcpy(&tc, cage + tOff, sizeof(tc));
    if (tc.header.kind != CH_CELL_ARRAY || (tc.header.aux != CH_ELEM_PACKED_SV && tc.header.aux != CH_ELEM_PACKED_DOUBLE) || tc.storage == 0 || tc.proto != vm->arrayProto ||
        (tc.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0) {
        return 0;
    }
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    if (ap.proto != vm->objectProto || op.header.extra != vm->pristineObjectProtoShape || op.proto != 0) return 0;

    ChCellHeader sh;
    memcpy(&sh, cage + sOff, sizeof(sh));
    if (sh.kind == CH_CELL_OBJECT) {
        /* Fast path for [...set] when Set.prototype[@@iterator] and %SetIteratorPrototype%.next are pristine. */
        if (tc.header.aux != CH_ELEM_PACKED_SV || !ch_interp_coll_has_intrinsic_iter(vm, cage, src, 1u) ||
            !ch_interp_coll_iter_next_is_intrinsic(vm, cage, 1u)) {
            return 0;
        }
        ChCollTable *st = ch_interp_coll_table(vm, src, 1u);
        if (st == NULL) return 0;
        const uint32_t n = st->liveCount;
        const uint32_t t0 = tc.header.extra;
        if (n == 0u) return 1;
        if (t0 >= CH_ARRAY_DENSE_LIMIT || n > CH_ARRAY_DENSE_LIMIT - t0) return 0;
        ChSmallValueArrayCell ts;
        memcpy(&ts, cage + tc.storage, sizeof(ts));
        if (ts.len != t0) return 0;
        uint32_t boxes = 0u;
        for (uint32_t i = 0u; i < st->count; i++) {
            if (!st->entries[i].alive) continue;
            uint32_t sv;
            if (!ch_try_pack_sv_noalloc(st->entries[i].key, &sv)) boxes++;
        }
        const uint32_t total = t0 + n, newCap = total + reserve;
        const int needNew = newCap > ts.header.extra;
        const uint32_t stBytes = needNew ? (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)newCap * 4u + 7u) & ~(size_t)7u) : 0u;
        const uint32_t need = stBytes + boxes * 16u;
        const uint32_t base = vm->nurseryPtr;
        if (base + need > vm->nurseryEnd || base + need < base) return 0;
        vm->nurseryPtr = base + need;
        uint32_t dst = tc.storage;
        if (needNew) {
            dst = base;
            ChSmallValueArrayCell nst = { { CH_CELL_SV_ARRAY, 0u, 0, newCap }, total, 0 };
            memcpy(cage + dst, &nst, sizeof(nst));
            if (t0 > 0u) {
                memcpy(cage + dst + sizeof(ChSmallValueArrayCell), cage + tc.storage + sizeof(ChSmallValueArrayCell), (size_t)t0 * 4u);
            }
        }
        uint32_t boxOff = base + stBytes;
        uint32_t wIdx = t0;
        for (uint32_t i = 0u; i < st->count; i++) {
            if (!st->entries[i].alive) continue;
            const uint64_t kv = st->entries[i].key;
            uint32_t sv;
            if (!ch_try_pack_sv_noalloc(kv, &sv)) {
                ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, 0, 0, 0 };
                memcpy(cage + boxOff, &dh, sizeof(dh));
                memcpy(cage + boxOff + 8u, &kv, sizeof(kv));
                sv = boxOff | CH_STAG_BOXED_DOUBLE;
                boxOff += 16u;
            }
            memcpy(cage + dst + sizeof(ChSmallValueArrayCell) + (size_t)wIdx * 4u, &sv, 4);
            if (!needNew) ch_check_write_barrier(vm, dst, sv);
            wIdx++;
        }
        if (needNew) {
            memcpy(cage + tOff + offsetof(ChArrayCell, storage), &dst, 4u);
            ch_check_write_barrier(vm, tOff, dst | CH_STAG_OBJECT);
        } else {
            memcpy(cage + dst + offsetof(ChSmallValueArrayCell, len), &total, 4u);
        }
        memcpy(cage + tOff + offsetof(ChArrayCell, header.extra), &total, 4u);
        return 1;
    }

    ChArrayCell sc;
    memcpy(&sc, cage + sOff, sizeof(sc));
    if (!ch_interp_array_has_intrinsic_iter(vm, cage, &sc) || !ch_interp_array_iter_next_is_intrinsic(vm, cage)) return 0;
    const uint32_t n = sc.header.extra;
    const uint32_t t0 = tc.header.extra;
    if (n == 0) return 1;
    if (sc.storage == 0 || t0 >= CH_ARRAY_DENSE_LIMIT || n > CH_ARRAY_DENSE_LIMIT - t0) return 0;
    /* The cells of both kinds of storage have the same first fields. */
    ChSmallValueArrayCell ts, ss;
    memcpy(&ts, cage + tc.storage, sizeof(ts));
    memcpy(&ss, cage + sc.storage, sizeof(ss));
    if (ts.len != t0 || ss.len < n) return 0;
    const int srcDouble = sc.header.aux == CH_ELEM_PACKED_DOUBLE, dstDouble = tc.header.aux == CH_ELEM_PACKED_DOUBLE;
    if (!srcDouble && (sc.header.aux != CH_ELEM_PACKED_SV || dstDouble)) return 0;
    const uint8_t *const from = cage + sc.storage + sizeof(ChSmallValueArrayCell);
    uint32_t boxes = 0;
    if (srcDouble && !dstDouble) {
        for (uint32_t i = 0; i < n; i++) {
            uint64_t bits;
            uint32_t sv;
            memcpy(&bits, from + (size_t)i * 8u, 8);
            if (!(bits < CH_FIRST_TAG_BITS && ch_try_pack_sv_noalloc(bits, &sv))) boxes++;
        }
    }
    const uint32_t total = t0 + n, newCap = total + reserve;
    const int needNew = newCap > ts.header.extra;
    const uint32_t size = dstDouble ? 8u : 4u;
    const uint64_t stBytes = needNew ? (sizeof(ChSmallValueArrayCell) + (uint64_t)newCap * size + 7u) & ~(uint64_t)7u : 0u;
    const uint32_t base = vm->nurseryPtr;
    const uint64_t end = base + stBytes + (uint64_t)boxes * 16u;
    if (end > vm->nurseryEnd) return 0;
    const uint32_t dst = needNew ? base : tc.storage;
    uint8_t *const to = cage + dst + sizeof(ChSmallValueArrayCell) + (size_t)t0 * size;
    if (dstDouble) {
        memcpy(to, from, (size_t)n * 8u);
    } else if (!srcDouble) {
        if (!ch_interp_copy_svs(cage, to, from, n)) return 0;
    } else {
        uint32_t boxOff = base + (uint32_t)stBytes;
        for (uint32_t i = 0; i < n; i++) {
            uint64_t bits;
            uint32_t sv;
            memcpy(&bits, from + (size_t)i * 8u, 8);
            if (!(bits < CH_FIRST_TAG_BITS && ch_try_pack_sv_noalloc(bits, &sv))) {
                const ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, 0, 0, 0 };
                memcpy(cage + boxOff, &dh, sizeof(dh));
                memcpy(cage + boxOff + 8u, &bits, sizeof(bits));
                sv = boxOff | CH_STAG_BOXED_DOUBLE;
                boxOff += 16u;
            }
            memcpy(to + (size_t)i * 4u, &sv, 4);
        }
    }
    vm->nurseryPtr = (uint32_t)end;
    if (needNew) {
        const ChSmallValueArrayCell nst = { { dstDouble ? CH_CELL_DOUBLE_ARRAY : CH_CELL_SV_ARRAY, 0u, 0, newCap }, total, 0 };
        memcpy(cage + dst, &nst, sizeof(nst));
        memcpy(cage + dst + sizeof(nst), cage + tc.storage + sizeof(nst), (size_t)t0 * size);
        memcpy(cage + tOff + offsetof(ChArrayCell, storage), &dst, 4u);
        ch_check_write_barrier(vm, tOff, dst | CH_STAG_OBJECT);
    } else {
        if (!dstDouble && (ts.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN) {
            for (uint32_t i = 0; i < n; i++) {
                uint32_t sv;
                memcpy(&sv, to + (size_t)i * 4u, 4);
                ch_check_write_barrier(vm, dst, sv);
            }
        }
        memcpy(cage + dst + offsetof(ChSmallValueArrayCell, len), &total, 4u);
    }
    memcpy(cage + tOff + offsetof(ChArrayCell, header.extra), &total, 4u);
    return 1;
}

static int ch_interp_spread_new_coll(ChVmState *vm, uint64_t src, uint32_t reserve, uint64_t *out);

/* __ch_spread_new(src, reserve) for an array, Map, or Set with the builtin iterator: a copy in the
 * nursery, with free space for `reserve` more elements. When `reserve` is -1, a packed array is its own
 * copy. Returns 0, with nothing changed, in every other case (ch_interp_spread_iterable). */
static int ch_interp_spread_new(ChVmState *vm, uint64_t src, uint64_t reserve, uint64_t *out) {
    const uint32_t sOff = ch_as_ptr(src);
    if (__builtin_expect(vm->gcStress != 0 || !ch_is_object(src) || sOff == 0u, 0)) return 0;
    uint8_t *const cage = vm->cageBase;
    ChArrayCell sc;
    memcpy(&sc, cage + sOff, sizeof(sc));
    if (sc.header.kind == CH_CELL_OBJECT) return ch_interp_spread_new_coll(vm, src, ch_interp_spread_reserve(reserve), out);
    if (!ch_interp_array_has_intrinsic_iter(vm, cage, &sc) || !ch_interp_array_iter_next_is_intrinsic(vm, cage)) return 0;
    const uint32_t n = sc.header.extra;
    const int isDouble = sc.header.aux == CH_ELEM_PACKED_DOUBLE;
    if (sc.storage == 0u || n > CH_ARRAY_DENSE_LIMIT || (!isDouble && sc.header.aux != CH_ELEM_PACKED_SV)) return 0;
    uint32_t len;
    memcpy(&len, cage + sc.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (len < n) return 0;
    if (reserve == ch_f64_to_u64_nonan(-1.0) && (isDouble || !ch_interp_svs_have_hole(cage + sc.storage + sizeof(ChSmallValueArrayCell), n))) {
        *out = src;
        return 1;
    }
    const uint32_t want = n + ch_interp_spread_reserve(reserve), cap = want < 4u ? 4u : want;
    const uint32_t stOff = vm->nurseryPtr;
    const uint64_t arrOff = stOff + ((sizeof(ChSmallValueArrayCell) + (uint64_t)cap * (isDouble ? 8u : 4u) + 7u) & ~(uint64_t)7u);
    const uint64_t end = arrOff + ((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    if (__builtin_expect(end > vm->nurseryEnd, 0)) return 0;
    uint8_t *const to = cage + stOff + sizeof(ChSmallValueArrayCell);
    const uint8_t *const from = cage + sc.storage + sizeof(ChSmallValueArrayCell);
    if (isDouble) {
        memcpy(to, from, (size_t)n * 8u);
    } else if (!ch_interp_copy_svs(cage, to, from, n)) {
        return 0;
    }
    vm->nurseryPtr = (uint32_t)end;
    const ChSmallValueArrayCell st = { { isDouble ? CH_CELL_DOUBLE_ARRAY : CH_CELL_SV_ARRAY, 0u, 0u, cap }, n, 0u };
    memcpy(cage + stOff, &st, sizeof(st));
    const ChArrayCell ac = { { CH_CELL_ARRAY, 0u, sc.header.aux, n }, stOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    *out = CH_PTAG_OBJECT | arrOff;
    return 1;
}

static int ch_interp_raw_iter_next(ChVmState *vm, uint64_t iterVal, uint32_t nextKind, uint64_t *out);

/* Interpreter-only %ArrayIteratorPrototype%.next on an iterator with the shared array-iterator
 * shape (JSVM.createArrayIterator) over a CH_CELL_ARRAY, for the keys and values kinds. It gives the
 * same result and iterator update as the Swift builtin, and allocates the { value, done } result
 * (and a heap double for a non-SMI element) in one nursery bump. Returns 0, with nothing changed,
 * for every other case: array-likes, holes (they read the prototype chain), an index past the SMI
 * range, a full nursery, gcStress, or a fuel limit. ch_interp_raw_iter_next does the entries kind
 * and typed arrays. */
static int ch_interp_array_iter_next(ChVmState *vm, uint64_t iterVal, uint64_t *out) {
    if (!ch_is_object(iterVal) || vm->gcStress != 0 || vm->hasFuelLimit != 0 ||
        vm->arrayIterShape == 0 || vm->iterResultShape == 0) {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iterVal);
    if (itOff == 0) return 0;
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.extra != vm->arrayIterShape || ih.aux < 3u) return 0;
    uint32_t it[3];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if ((it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0 ||
        (it[2] & CH_STAG_MASK) != CH_STAG_SMI) {
        return 0;
    }
    const uint32_t index = it[1] >> 3;
    const uint32_t kind = it[2] >> 3;
    if (kind > 1u) return ch_interp_raw_iter_next(vm, iterVal, CH_NATIVE_FAST_ARRAY_ITER_NEXT, out);
    int exhausted = 0;
    int clearTarget = 0;
    uint32_t valueSv = CH_SV_UNDEFINED;
    int boxDouble = 0;
    uint64_t boxedBits = 0u;
    if (it[0] == CH_SV_UNDEFINED) {
        exhausted = 1;
    } else {
        if ((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
        const uint32_t tOff = it[0] & ~CH_STAG_MASK;
        if (tOff == 0) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + tOff, sizeof(ac));
        if (ac.header.kind != CH_CELL_ARRAY) return ch_interp_raw_iter_next(vm, iterVal, CH_NATIVE_FAST_ARRAY_ITER_NEXT, out);
        if (index >= ac.header.extra) {
            exhausted = 1;
            clearTarget = 1;
        } else if (index >= 268435455u) {
            return 0;
        } else if (kind == 0) {
            valueSv = (index << 3) | CH_STAG_SMI;
        } else {
            if (ac.storage == 0) return 0;
            if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                uint32_t dlen;
                memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                if (index >= dlen) return 0;
                double d;
                memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
                uint32_t sv;
                const uint64_t bits = ch_f64_to_u64(d);
                if (bits < CH_FIRST_TAG_BITS && ch_try_pack_sv_noalloc(bits, &sv)) {
                    valueSv = sv;
                } else {
                    boxDouble = 1;
                    boxedBits = bits;
                }
            } else {
                uint32_t slen;
                memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                if (index >= slen) return 0;
                memcpy(&valueSv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
                if (valueSv == CH_SV_EMPTY) return 0;
                ch_unshare_boxed_double(cage, valueSv);
            }
        }
    }
    const uint32_t resSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    const uint32_t need = resSize + (boxDouble ? 16u : 0u);
    const uint32_t resOff = vm->nurseryPtr;
    if (resOff + need > vm->nurseryEnd || resOff + need < resOff) return 0;
    vm->nurseryPtr = resOff + need;
    if (boxDouble) {
        const uint32_t dOff = resOff + resSize;
        ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, 0, 0, 0 };
        memcpy(cage + dOff, &dh, sizeof(dh));
        memcpy(cage + dOff + 8u, &boxedBits, sizeof(boxedBits));
        valueSv = dOff | CH_STAG_BOXED_DOUBLE;
    }
    ChObjectCell rc = { { CH_CELL_OBJECT, 0, 4u, vm->iterResultShape }, 0, vm->objectProto };
    memcpy(cage + resOff, &rc, sizeof(rc));
    const uint32_t resSlots[4] = { valueSv, exhausted ? CH_SV_TRUE : CH_SV_FALSE, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(cage + resOff + sizeof(ChObjectCell), resSlots, sizeof(resSlots));
    if (clearTarget) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
    } else if (!exhausted) {
        const uint32_t nextIdx = ((index + 1u) << 3) | CH_STAG_SMI;
        memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    }
    *out = CH_PTAG_OBJECT | (uint64_t)resOff;
    return 1;
}

/* The bytes of a string cell, or 0 when the cell is not a string cell. */
static __attribute__((always_inline)) inline int ch_string_cell_bytes(
    const uint8_t *cage, uint32_t off, const ChCellHeader *h, const uint8_t **out
) {
    if (h->kind == CH_CELL_STRING_INLINE) {
        *out = cage + off + sizeof(ChStringInlineCell);
        return 1;
    }
    if (h->kind != CH_CELL_STRING_EXT) return 0;
    ChStringExternalCell ext;
    memcpy(&ext, cage + off, sizeof(ext));
    *out = ext.ptr;
    return ext.ptr != NULL || h->extra == 0u;
}

/* A new array [v0, v1] in the nursery, for the iterators of entries. Returns 0, with nothing
 * allocated, when Swift must run. */
static int ch_interp_new_pair(ChVmState *vm, uint64_t v0, uint64_t v1, uint64_t *out) {
    if (vm->gcStress != 0 || vm->arrayProto == 0u) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t sv0, sv1;
    if (!ch_try_pack_sv_fast(vm, v0, &sv0) || !ch_try_pack_sv_fast(vm, v1, &sv1)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    const uint32_t stSz = (uint32_t)((sizeof(ChSmallValueArrayCell) + 2u * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t base = vm->nurseryPtr;
    if (base + stSz + arrSz > vm->nurseryEnd || base + stSz + arrSz < base) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    vm->nurseryPtr = base + stSz + arrSz;
    ChSmallValueArrayCell stCell = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, 2u }, 2u, 0u };
    memcpy(cage + base, &stCell, sizeof(stCell));
    const uint32_t elems[2] = { sv0, sv1 };
    memcpy(cage + base + sizeof(ChSmallValueArrayCell), elems, sizeof(elems));
    const uint32_t arrOff = base + stSz;
    ChArrayCell ac = { { CH_CELL_ARRAY, vm->allocFlags, CH_ELEM_PACKED_SV, 2u }, base, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    *out = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* A Map or Set iterator has four slots: the collection (undefined when the iterator is done), the low
 * 28 bits of the order number of the next entry, the kind (0 = keys, 1 = values, 2 = entries), and the
 * high 28 bits of the order number. The two numbers are positive SMIs. */
// @ref LLP 0002#deleted-entries-of-maps-and-sets -- an iterator must not keep a position: entries move
static inline int ch_interp_coll_iter_is_valid(const uint32_t *it) {
    return (it[1] & (0x80000000u | CH_STAG_MASK)) == CH_STAG_SMI && (it[3] & (0x80000000u | CH_STAG_MASK)) == CH_STAG_SMI;
}

static inline uint64_t ch_interp_coll_iter_order(const uint32_t *it) {
    return (uint64_t)(it[1] >> 3) | (uint64_t)(it[3] >> 3) << 28;
}

static inline void ch_interp_coll_iter_set_order(uint8_t *cage, uint32_t itOff, uint64_t order) {
    const uint32_t low = ((uint32_t)(order & 0x0fffffffu) << 3) | CH_STAG_SMI;
    const uint32_t high = ((uint32_t)(order >> 28) << 3) | CH_STAG_SMI;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 12u, &high, 4);
}

/* The entry `e` as the new [key, value] array of an entries iterator. `low` is the new slot with the low
 * bits of the order number. It is a separate function, so that the loops over keys and values need no
 * stack frame. */
static __attribute__((noinline)) int ch_interp_coll_entries_step(ChVmState *vm, uint32_t itOff, const ChCollEntry *e, uint32_t isSet, uint32_t low, uint64_t *outVal) {
    if (!ch_interp_new_pair(vm, e->key, isSet ? e->key : e->value, outVal)) return -1;
    memcpy(vm->cageBase + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    return 0;
}

/* ch_interp_coll_iter_step_raw for a table with entries that moved, for dead entries, and for the end of
 * the iteration. A separate function for the same reason. */
static __attribute__((noinline)) int ch_interp_coll_iter_step_general(ChVmState *vm, uint32_t itOff, ChCollTable *t, uint32_t kind, uint32_t isSet, uint64_t *outVal) {
    uint8_t *cage = vm->cageBase;
    uint32_t it[4];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (!ch_interp_coll_iter_is_valid(it)) return -1;
    const uint32_t pos = ch_coll_seek(t, ch_interp_coll_iter_order(it));
    if (pos >= t->count) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        ch_coll_close_walk(t);
        return 1;
    }
    const ChCollEntry *e = &t->entries[pos];
    const uint64_t value = isSet || kind == 0u ? e->key : e->value;
    if (kind != 2u) {
        *outVal = value;
    } else if (!ch_interp_new_pair(vm, e->key, value, outVal)) {
        return -1;
    }
    ch_interp_coll_iter_set_order(cage, itOff, ch_coll_order(t, pos + 1u));
    return 0;
}

/* Steps a Map (isSet == 0) or Set (isSet == 1) iterator in C without allocating a { value, done }
 * wrapper. Returns 1 when exhausted, 0 with *outVal set for the next yielded item, or -1 (with
 * nothing modified) when Swift must run. */
static inline __attribute__((always_inline)) int ch_interp_coll_iter_step_raw(ChVmState *vm, uint64_t iterVal, uint32_t isSet, uint64_t *outVal) {
    const uint32_t wantShape = isSet ? vm->setIterShape : vm->mapIterShape;
    if (wantShape == 0u || !ch_is_object(iterVal)) return -1;
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iterVal);
    if (itOff == 0u) return -1;
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.extra != wantShape || ih.aux < 4u) return -1;
    uint32_t it[4];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if ((it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[2] & CH_STAG_MASK) != CH_STAG_SMI) return -1;
    const uint32_t kind = it[2] >> 3;
    if (kind > 2u) return -1;
    if (it[0] == CH_SV_UNDEFINED) return 1;
    if ((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT) return -1;
    const uint64_t tgt = CH_PTAG_OBJECT | (uint64_t)(it[0] & ~CH_STAG_MASK);
    ChCollTable *t = ch_interp_coll_table(vm, tgt, isSet);
    if (t == NULL) return -1;
    const uint32_t pos = it[1] >> 3;
    if (__builtin_expect(t->orders != NULL || it[3] != CH_STAG_SMI || pos >= t->count || pos >= 0x0fffffffu, 0)) {
        return ch_interp_coll_iter_step_general(vm, itOff, t, kind, isSet, outVal);
    }
    /* No entry moved, so the number is the position, and its high bits stay 0. */
    const ChCollEntry *e = &t->entries[pos];
    if (__builtin_expect(e->alive == 0u, 0)) return ch_interp_coll_iter_step_general(vm, itOff, t, kind, isSet, outVal);
    const uint32_t low = ((pos + 1u) << 3) | CH_STAG_SMI;
    if (kind == 2u) return ch_interp_coll_entries_step(vm, itOff, e, isSet, low, outVal);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    *outVal = isSet || kind == 0u ? e->key : e->value;
    return 0;
}

/* Makes the string iterator of the string `str` (String.prototype[Symbol.iterator]). Returns 0 when
 * Swift must run. */
static int ch_interp_make_string_iter(ChVmState *vm, uint64_t str, uint64_t *out) {
    if (vm->gcStress != 0 || vm->stringIterShape == 0u || vm->stringIterProto == 0u ||
        (str & CH_PTAG_MASK) != CH_PTAG_STRING || ch_as_ptr(str) == 0u) {
        return 0;
    }
    const uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t itOff = vm->nurseryPtr;
    if (itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff) return 0;
    vm->nurseryPtr = itOff + itSize;
    const ChObjectCell ic = { { CH_CELL_OBJECT, 0u, 4u, vm->stringIterShape }, 0u, vm->stringIterProto };
    memcpy(vm->cageBase + itOff, &ic, sizeof(ic));
    const uint32_t slots[4] = { ch_as_ptr(str) | CH_STAG_STRING, CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(vm->cageBase + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)itOff;
    return 1;
}

/* Steps a string iterator (slots: the string, and the byte position of the next code point). Returns
 * 1 when done, 0 with the string of one code point in *outVal, or -1 (with nothing modified) when
 * Swift must run. JSVM.StringCodePoint is the Swift version. */
static __attribute__((noinline)) int ch_interp_string_iter_step_raw(ChVmState *vm, uint64_t iterVal, uint64_t *outVal) {
    if (vm->stringIterShape == 0u || vm->asciiCharStrings == NULL) return -1;
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.extra != vm->stringIterShape || ih.aux < 2u) return -1;
    uint32_t it[2];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (it[0] == CH_SV_UNDEFINED) return 1;
    if ((it[0] & CH_STAG_MASK) != CH_STAG_STRING || (it[0] & ~CH_STAG_MASK) == 0u ||
        (it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0u) {
        return -1;
    }
    const uint32_t strOff = it[0] & ~CH_STAG_MASK;
    ChCellHeader sh;
    memcpy(&sh, cage + strOff, sizeof(sh));
    const uint8_t *s;
    if (!ch_string_cell_bytes(cage, strOff, &sh, &s)) return -1;
    const uint32_t pos = it[1] >> 3;
    if (pos >= sh.extra) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (pos >= 268435440u) return -1;
    const uint32_t left = sh.extra - pos;
    s += pos;
    uint32_t step = 1u;
    if (s[0] < 0x80u) {
        const uint64_t v = vm->asciiCharStrings[s[0]];
        if (v == 0u) return -1;
        *outVal = v;
    } else {
        if (vm->gcStress != 0) return -1;
        uint8_t cp[4];
        uint32_t n = 1u;
        if (s[0] >= 0xC0u && s[0] < 0xE0u && left >= 2u) {
            n = 2u;
        } else if (s[0] >= 0xE0u && s[0] < 0xF0u && left >= 3u) {
            n = 3u;
        } else if (s[0] >= 0xF0u && s[0] < 0xF8u && left >= 4u) {
            n = 4u;
        }
        memcpy(cp, s, n);
        step = n;
        if (n == 3u && s[0] == 0xEDu && s[1] >= 0xA0u && s[1] <= 0xAFu && left >= 6u &&
            s[3] == 0xEDu && s[4] >= 0xB0u && s[4] <= 0xBFu) {
            /* A surrogate pair that the string keeps as two halves of three bytes. */
            const uint32_t hi = ((uint32_t)(s[1] & 0x0Fu) << 6) | (uint32_t)(s[2] & 0x3Fu);
            const uint32_t lo = ((uint32_t)(s[4] & 0x0Fu) << 6) | (uint32_t)(s[5] & 0x3Fu);
            const uint32_t c = 0x10000u + (hi << 10) + lo;
            cp[0] = (uint8_t)(0xF0u | (c >> 18));
            cp[1] = (uint8_t)(0x80u | ((c >> 12) & 0x3Fu));
            cp[2] = (uint8_t)(0x80u | ((c >> 6) & 0x3Fu));
            cp[3] = (uint8_t)(0x80u | (c & 0x3Fu));
            n = 4u;
            step = 6u;
        }
        const uint32_t off = vm->nurseryPtr;
        const uint32_t size = (uint32_t)((sizeof(ChStringInlineCell) + 4u + 7u) & ~(size_t)7u);
        if (off + size > vm->nurseryEnd || off + size < off) return -1;
        vm->nurseryPtr = off + size;
        const ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, 0u, 0u, n }, 0u, 0u };
        memcpy(cage + off, &sc, sizeof(sc));
        memcpy(cage + off + sizeof(sc), cp, n);
        *outVal = CH_PTAG_STRING | (uint64_t)off;
    }
    const uint32_t nextPos = ((pos + step) << 3) | CH_STAG_SMI;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextPos, 4);
    return 0;
}

static __attribute__((noinline)) int ch_interp_array_entries_step(ChVmState *vm, uint64_t iterVal, uint64_t *outVal);

/* ch_interp_array_iter_step_kind for an iterator whose target is no array: the steps over typed arrays. The
 * caller checked the slots of the iterator. A detached or resizable buffer can be an error, and a BigInt needs
 * a new cell: -1. */
static __attribute__((noinline)) int ch_interp_typed_array_iter_step(ChVmState *vm, uint32_t itOff, uint64_t *outVal) {
    uint8_t *const cage = vm->cageBase;
    uint32_t it[3];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    const uint32_t tOff = it[0] & ~CH_STAG_MASK, index = it[1] >> 3, kind = it[2] >> 3;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + tOff, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY || (ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0 || ta.buffer == 0u) return -1;
    ChCellHeader bh;
    memcpy(&bh, cage + ta.buffer, sizeof(bh));
    if ((bh.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0) return -1;
    if (index >= ta.header.extra) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (index >= 268435455u) return -1;
    uint64_t v = ch_f64_to_u64_nonan((double)index);
    if (kind != 0u) {
        if (!ch_get_typed_array_elem_idx(cage, tOff, index, &v)) return -1;
        if (kind == 2u && !ch_interp_new_pair(vm, ch_f64_to_u64_nonan((double)index), v, &v)) return -1;
    }
    const uint32_t nextIdx = it[1] + (1u << 3);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    *outVal = v;
    return 0;
}

/* Steps an array iterator (slots: the array, the index, and the kind: 0 = keys, 1 = values, 2 =
 * entries). Returns 1 when done, 0 with *outVal set, or -1 (with nothing modified) when Swift must
 * run. `pairs` is a constant: 0 = a step of the entries kind is a tail call, so that the loops over
 * keys and values need no stack frame. */
static inline __attribute__((always_inline)) int ch_interp_array_iter_step_kind(ChVmState *vm, uint64_t iterVal, uint64_t *outVal, int pairs) {
    if (vm->arrayIterShape == 0) return -1;
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.extra != vm->arrayIterShape || ih.aux < 3u) return -1;
    uint32_t it[3];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if ((it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0 ||
        (it[2] & CH_STAG_MASK) != CH_STAG_SMI || (it[2] >> 3) > (pairs ? 2u : 1u)) {
        return pairs ? -1 : ch_interp_array_entries_step(vm, iterVal, outVal);
    }
    if (it[0] == CH_SV_UNDEFINED) return 1;
    if ((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT) return -1;
    const uint32_t tOff = it[0] & ~CH_STAG_MASK;
    if (tOff == 0) return -1;
    ChArrayCell ac;
    memcpy(&ac, cage + tOff, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY) return ch_interp_typed_array_iter_step(vm, itOff, outVal);
    const uint32_t index = it[1] >> 3;
    if (index >= ac.header.extra) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (index >= 268435455u) return -1;
    uint64_t v;
    if ((it[2] >> 3) == 0) {
        v = ch_f64_to_u64_nonan((double)index);
    } else {
        if (ac.storage == 0) return -1;
        if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
            uint32_t dlen;
            memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
            if (index >= dlen) return -1;
            double d;
            memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
            v = ch_f64_to_u64(d);
        } else {
            uint32_t slen;
            memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
            if (index >= slen) return -1;
            uint32_t sv;
            memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
            if (sv == CH_SV_EMPTY) return -1;
            v = ch_unpack_sv(cage, sv);
        }
        if (pairs && (it[2] >> 3) == 2u && !ch_interp_new_pair(vm, ch_f64_to_u64_nonan((double)index), v, &v)) return -1;
    }
    const uint32_t nextIdx = ((index + 1u) << 3) | CH_STAG_SMI;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    *outVal = v;
    return 0;
}

static __attribute__((noinline)) int ch_interp_array_entries_step(ChVmState *vm, uint64_t iterVal, uint64_t *outVal) {
    return ch_interp_array_iter_step_kind(vm, iterVal, outVal, 1);
}

/* `next` of an iterator that C can step (`nextKind`), with the { value, done } object. */
static __attribute__((noinline)) int ch_interp_raw_iter_next(ChVmState *vm, uint64_t iterVal, uint32_t nextKind, uint64_t *out) {
    if (vm->gcStress != 0 || vm->iterResultShape == 0u || vm->objectProto == 0u ||
        !ch_is_object(iterVal) || ch_as_ptr(iterVal) == 0u) {
        return 0;
    }
    /* Reserve room up front for { value, done } + 1 boxed double + 2-element [k, v] pair (128 B)
     * so we never advance the iterator if nursery allocation would fail. */
    const uint32_t resSz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    if (vm->nurseryPtr + resSz + 128u > vm->nurseryEnd || vm->nurseryPtr + resSz + 128u < vm->nurseryPtr) return 0;
    uint64_t val = CH_ETAG_UNDEFINED;
    int st;
    switch (nextKind) {
    case CH_NATIVE_FAST_ARRAY_ITER_NEXT: st = ch_interp_array_iter_step_kind(vm, iterVal, &val, 1); break;
    case CH_NATIVE_FAST_STRING_ITER_NEXT: st = ch_interp_string_iter_step_raw(vm, iterVal, &val); break;
    default: st = ch_interp_coll_iter_step_raw(vm, iterVal, nextKind == CH_NATIVE_FAST_SET_ITER_NEXT ? 1u : 0u, &val); break;
    }
    if (st < 0) return 0;
    uint32_t valSv = CH_SV_UNDEFINED;
    if (st == 0 && !ch_try_pack_sv_fast(vm, val, &valSv)) return 0;
    const uint32_t resOff = vm->nurseryPtr;
    vm->nurseryPtr = resOff + resSz;
    ChObjectCell rc = { { CH_CELL_OBJECT, 0u, 4u, vm->iterResultShape }, 0u, vm->objectProto };
    memcpy(vm->cageBase + resOff, &rc, sizeof(rc));
    const uint32_t rSlots[4] = {
        st == 0 ? valSv : CH_SV_UNDEFINED,
        st == 0 ? CH_SV_FALSE : CH_SV_TRUE,
        CH_SV_UNDEFINED,
        CH_SV_UNDEFINED
    };
    memcpy(vm->cageBase + resOff + sizeof(ChObjectCell), rSlots, sizeof(rSlots));
    *out = CH_PTAG_OBJECT | (uint64_t)resOff;
    return 1;
}

/* A step of an Array, Map, Set, or string iterator whose `next` is the builtin. Returns 1 when the
 * iterator is done, 0 with *outVal set for a value (which can be a new cell in the nursery), or -1,
 * with nothing changed, when the caller must call `next`. */
static inline __attribute__((always_inline)) int ch_interp_iter_step(ChVmState *vm, uint64_t iterVal, uint64_t next, uint64_t *outVal) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (vm->hasFuelLimit != 0 || !ch_is_object(next) || !ch_is_object(iterVal)) return -1;
    const uint32_t nOff = ch_as_ptr(next);
    if (nOff == 0 || ch_as_ptr(iterVal) == 0) return -1;
    ChCellHeader nh;
    memcpy(&nh, vm->cageBase + nOff, sizeof(nh));
    if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0) return -1;
    if (nh.aux == CH_NATIVE_FAST_MAP_ITER_NEXT) return ch_interp_coll_iter_step_raw(vm, iterVal, 0u, outVal);
    if (nh.aux == CH_NATIVE_FAST_SET_ITER_NEXT) return ch_interp_coll_iter_step_raw(vm, iterVal, 1u, outVal);
    if (nh.aux == CH_NATIVE_FAST_ARRAY_ITER_NEXT) return ch_interp_array_iter_step_kind(vm, iterVal, outVal, 0);
    return nh.aux == CH_NATIVE_FAST_STRING_ITER_NEXT ? ch_interp_string_iter_step_raw(vm, iterVal, outVal) : -1;
}

/* The fused iterator step (L_x_iter_step): `helper(iter, next)` when helper is __ch_iter_step and
 * next is the `next` method of the Array, Map, Set, or string iterators.
 * Makes the iterator update without the { value, done } object, returning 1 when done, 0 with
 * *outVal set for a value, or -1 (with nothing changed) for every case that the canonical path must run. */
static __attribute__((noinline)) int ch_interp_array_iter_step(ChVmState *vm, uint64_t helper, uint64_t iterVal, uint64_t next, uint64_t *outVal) {
    if (!ch_is_object(helper)) return -1;
    const uint32_t hOff = ch_as_ptr(helper);
    if (hOff == 0) return -1;
    ChCellHeader hh;
    memcpy(&hh, vm->cageBase + hOff, sizeof(hh));
    if (hh.kind != CH_CELL_NATIVE_FN || (hh.flags & CH_FLAG_JSI_HOST_FN) != 0 || hh.aux != CH_NATIVE_FAST_ITER_STEP) return -1;
    return ch_interp_iter_step(vm, iterVal, next, outVal);
}

/* The most frequent steps of ch_interp_array_iter_step, for the handlers themselves. They make no call
 * and allocate nothing.
 *
 * ch_interp_iter_step_kind checks `helper(iter, next)` (three registers) and returns the CH_NATIVE_FAST_*
 * kind of `next`, or 0 when ch_interp_array_iter_step must decide. The two steps return 1 when done, 0
 * with *outVal set, or -1 (with nothing changed) when ch_interp_array_iter_step must decide. */
#define CH_NATIVE_HDR_WORD(KIND) ((uint32_t)CH_CELL_NATIVE_FN | ((uint32_t)(KIND) << 16))
#define CH_NATIVE_HDR_MASK (0xffff00ffu | ((uint32_t)CH_FLAG_JSI_HOST_FN << 8))
static inline __attribute__((always_inline)) uint32_t ch_interp_iter_step_kind(const ChVmState *vm, const uint8_t *cage, const uint64_t *args) {
    const uint32_t hOff = ch_as_ptr(args[0]), nOff = ch_as_ptr(args[2]);
    if (__builtin_expect((((args[0] ^ CH_PTAG_OBJECT) | (args[1] ^ CH_PTAG_OBJECT) | (args[2] ^ CH_PTAG_OBJECT)) >> 48) != 0u ||
                         hOff == 0u || ch_as_ptr(args[1]) == 0u || nOff == 0u || vm->hasFuelLimit != 0, 0)) {
        return 0u;
    }
    uint32_t hh, nh;
    memcpy(&hh, cage + hOff, 4);
    memcpy(&nh, cage + nOff, 4);
    nh &= CH_NATIVE_HDR_MASK;
    if (__builtin_expect((hh & CH_NATIVE_HDR_MASK) != CH_NATIVE_HDR_WORD(CH_NATIVE_FAST_ITER_STEP) || (nh & 0xffffu) != CH_CELL_NATIVE_FN, 0)) return 0u;
    return nh >> 16;
}

/* A values iterator over an array with dense elements. */
static inline __attribute__((always_inline)) int ch_interp_array_values_step(const ChVmState *vm, uint8_t *cage, uint64_t iterVal, uint64_t *outVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (__builtin_expect(ih.kind != CH_CELL_OBJECT || ih.extra != vm->arrayIterShape || ih.aux < 3u, 0)) return -1;
    uint32_t it[3];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    /* Slot 2 is the kind: 1 = values. Slot 1 is the index, a small integer that is not negative. */
    if (__builtin_expect(it[2] != ((1u << 3) | CH_STAG_SMI) || (it[1] & (0x80000000u | CH_STAG_MASK)) != CH_STAG_SMI ||
                         (it[0] & CH_STAG_MASK) != CH_STAG_OBJECT || it[0] == 0u, 0)) {
        return -1;
    }
    ChArrayCell ac;
    memcpy(&ac, cage + it[0], sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY, 0)) return -1;
    const uint32_t index = it[1] >> 3;
    if (index >= ac.header.extra) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (__builtin_expect(index >= 268435455u || ac.storage == 0u, 0)) return -1;
    uint32_t len;
    _Static_assert(offsetof(ChDoubleArrayCell, len) == offsetof(ChSmallValueArrayCell, len), "one length read for both storages");
    memcpy(&len, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(index >= len, 0)) return -1;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
        *outVal = ch_f64_to_u64(d);
    } else {
        uint32_t sv;
        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return -1;
        *outVal = ch_unpack_sv_hot(cage, sv);
    }
    const uint32_t nextIdx = it[1] + (1u << 3);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    return 0;
}

/* A keys or values iterator over a Map or a Set in which no entry moved. */
static inline __attribute__((always_inline)) int ch_interp_coll_values_step(const ChVmState *vm, uint8_t *cage, uint64_t iterVal, uint32_t isSet, uint64_t *outVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (__builtin_expect(ih.kind != CH_CELL_OBJECT || ih.extra != (isSet ? vm->setIterShape : vm->mapIterShape) || ih.aux < 4u, 0)) return -1;
    uint32_t it[4];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    /* Slot 2 is the kind: 0 = keys, 1 = values. Slot 1 is the position, and slot 3 its high bits. */
    if (__builtin_expect((it[2] & ~(1u << 3)) != CH_STAG_SMI || (it[1] & CH_STAG_MASK) != CH_STAG_SMI || it[3] != CH_STAG_SMI ||
                         (it[0] & CH_STAG_MASK) != CH_STAG_OBJECT || it[0] == 0u, 0)) {
        return -1;
    }
    const ChCollTable *t = ch_interp_coll_table(vm, CH_PTAG_OBJECT | (uint64_t)it[0], isSet);
    const uint32_t pos = it[1] >> 3;
    if (__builtin_expect(t == NULL || t->orders != NULL || pos >= t->count || pos >= 0x0fffffffu, 0)) return -1;
    const ChCollEntry *e = &t->entries[pos];
    if (__builtin_expect(e->alive == 0u, 0)) return -1;
    const uint32_t low = it[1] + (1u << 3);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    *outVal = isSet || it[2] == CH_STAG_SMI ? e->key : e->value;
    return 0;
}

/* From the JMP after CH_XOP_FOR_OF_NEXT: `ip + CH_FOR_OF_STEP_END + SBX_OF(ip[0])` is the first word after the
 * CALL of the step (three MOVEs, then the CALL). */
#define CH_FOR_OF_STEP_END 5

/* ch_interp_array_values_step for a loop with CH_FOR_OF_ARRAY. The iterator is a cell of an array iterator,
 * but script code can change it: a new property gives it a different shape. */
static inline __attribute__((always_inline)) int ch_interp_for_of_array(const ChVmState *vm, uint8_t *cage, uint64_t iterVal, uint64_t *outVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    uint32_t it[2];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (__builtin_expect(ih.extra != vm->arrayIterShape || (it[0] & CH_STAG_MASK) != CH_STAG_OBJECT ||
                         (it[1] & (0x80000000u | CH_STAG_MASK)) != CH_STAG_SMI, 0)) {
        return -1;
    }
    ChArrayCell ac;
    memcpy(&ac, cage + it[0], sizeof(ac));
    const uint32_t index = it[1] >> 3;
    if (__builtin_expect(index >= ac.header.extra, 0)) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        return 1;
    }
    if (__builtin_expect(index >= 268435455u || ac.storage == 0u, 0)) return -1;
    uint32_t len;
    memcpy(&len, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(index >= len, 0)) return -1;
    if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_DOUBLE, 0)) {
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)index * 8u, 8);
        *outVal = ch_f64_to_u64(d);
    } else {
        uint32_t sv;
        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)index * 4u, 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return -1;
        *outVal = ch_unpack_sv_hot(cage, sv);
    }
    const uint32_t nextIdx = it[1] + (1u << 3);
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &nextIdx, 4);
    return 0;
}

/* The next entry of a Map or Set iterator (a cell) in a table in which no entry moved. `*low` gets the new
 * slot with the low bits of the order number: the caller writes it. Returns 0, 1 when the iterator is done, or
 * -1, with nothing changed, when the general path must run. */
static inline __attribute__((always_inline)) int ch_interp_for_of_entry(const ChVmState *vm, uint8_t *cage, uint32_t itOff, const ChCollEntry **out, uint32_t *low) {
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    uint32_t it[4];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if (__builtin_expect((ih.extra != vm->mapIterShape && ih.extra != vm->setIterShape) || (it[0] & CH_STAG_MASK) != CH_STAG_OBJECT ||
                         (it[1] & CH_STAG_MASK) != CH_STAG_SMI || it[3] != CH_STAG_SMI, 0)) {
        return -1;
    }
    uint32_t idSv;
    memcpy(&idSv, cage + it[0] + sizeof(ChObjectCell), 4);
    const uint32_t id = idSv >> 3;
    const ChCollCacheEntry *c = &vm->collCache[id & vm->collCacheMask];
    ChCollTable *t = c->table;
    const uint32_t pos = it[1] >> 3;
    if (__builtin_expect(c->id != id || t == NULL || t->orders != NULL || pos >= 0x0fffffffu, 0)) return -1;
    if (__builtin_expect(pos >= t->count, 0)) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(cage + itOff + sizeof(ChObjectCell), &undef, 4);
        ch_coll_close_walk(t);
        return 1;
    }
    *out = &t->entries[pos];
    *low = it[1] + (1u << 3);
    return __builtin_expect(t->entries[pos].alive == 0u, 0) ? -1 : 0;
}

/* The step of a loop with CH_FOR_OF_COLL_KEYS or CH_FOR_OF_COLL_VALUES (`how`). */
static inline __attribute__((always_inline)) int ch_interp_for_of_coll(const ChVmState *vm, uint8_t *cage, uint64_t iterVal, uint64_t how, uint64_t *outVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    const ChCollEntry *e;
    uint32_t low;
    const int r = ch_interp_for_of_entry(vm, cage, itOff, &e, &low);
    if (__builtin_expect(r != 0, 0)) return r;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    *outVal = how == CH_FOR_OF_COLL_KEYS ? e->key : e->value;
    return 0;
}

/* The step of a loop with CH_FOR_OF_ENTRIES. Also for the first step: `iterVal` is a cell of any kind, and
 * the result is -1 when it is no iterator of the entries of a Map. */
static inline __attribute__((always_inline)) int ch_interp_for_of_map_entries(ChVmState *vm, uint8_t *cage, uint64_t iterVal, uint64_t *outVal) {
    const uint32_t itOff = ch_as_ptr(iterVal);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    uint32_t kind;
    memcpy(&kind, cage + itOff + sizeof(ChObjectCell) + 8u, 4);
    if (__builtin_expect(ih.kind != CH_CELL_OBJECT || ih.extra != vm->mapIterShape || kind != ((2u << 3) | CH_STAG_SMI), 0)) return -1;
    const ChCollEntry *e;
    uint32_t low;
    const int r = ch_interp_for_of_entry(vm, cage, itOff, &e, &low);
    if (__builtin_expect(r != 0, 0)) return r;
    if (__builtin_expect(!ch_interp_new_pair(vm, e->key, e->value, outVal), 0)) return -1;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &low, 4);
    return 0;
}

/* The CH_FOR_OF_* value after a step of a Map or Set iterator with ch_interp_coll_values_step. */
static inline uint64_t ch_interp_for_of_coll_kind(const uint8_t *cage, uint64_t iterVal, uint32_t isSet) {
    uint32_t kind;
    memcpy(&kind, cage + ch_as_ptr(iterVal) + sizeof(ChObjectCell) + 8u, 4);
    return isSet || kind == CH_STAG_SMI ? CH_FOR_OF_COLL_KEYS : CH_FOR_OF_COLL_VALUES;
}

/* The same step for the C loops over iterables (ch_interp_iter_value). */
static __attribute__((noinline)) int ch_interp_iter_step_shared(ChVmState *vm, uint64_t iter, uint64_t next, uint64_t *outVal) {
    return ch_interp_iter_step(vm, iter, next, outVal);
}

/* Interpreter-only Map.prototype.{keys,values,entries} and Set.prototype.{values,keys,entries}:
 * validates receiver via ch_interp_coll_table and allocates the iterator object in one nursery bump. */
static int ch_interp_coll_make_iter(ChVmState *vm, uint64_t thisVal, uint32_t isSet, uint32_t itKind, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    const uint32_t itShape = isSet ? vm->setIterShape : vm->mapIterShape;
    const uint32_t itProto = isSet ? vm->setIterProto : vm->mapIterProto;
    if (itShape == 0u || itProto == 0u) return 0;
    ChCollTable *t = ch_interp_coll_table(vm, thisVal, isSet);
    if (t == NULL) return 0;
    const uint32_t tOff = ch_as_ptr(thisVal);
    const uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    const uint32_t itOff = vm->nurseryPtr;
    if (itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff) return 0;
    vm->nurseryPtr = itOff + itSize;
    uint8_t *cage = vm->cageBase;
    ChObjectCell ic = { { CH_CELL_OBJECT, 0u, 4u, itShape }, 0u, itProto };
    memcpy(cage + itOff, &ic, sizeof(ic));
    const uint32_t slots[4] = { tOff | CH_STAG_OBJECT, CH_STAG_SMI, (itKind << 3) | CH_STAG_SMI, CH_STAG_SMI };
    memcpy(cage + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    ch_coll_open_walk(t);
    *out = CH_PTAG_OBJECT | (uint64_t)itOff;
    return 1;
}

/* `keys`, `values`, and `entries` of Array.prototype (all objects as `this`) and of %TypedArray%.prototype
 * (`typed`: a typed array with a buffer of a fixed length that is not detached): JSVM.createArrayIterator. */
static int ch_interp_array_make_iter(ChVmState *vm, uint64_t thisVal, uint32_t typed, uint32_t itKind, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal) || ch_as_ptr(thisVal) == 0u || vm->arrayIterShape == 0u || vm->arrayIterProto == 0u) return 0;
    uint8_t *const cage = vm->cageBase;
    const uint32_t tOff = ch_as_ptr(thisVal);
    if (typed) {
        ChTypedArrayCell ta;
        ChCellHeader bh;
        if (cage[tOff] != CH_CELL_TYPED_ARRAY) return 0;
        memcpy(&ta, cage + tOff, sizeof(ta));
        if ((ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0 || ta.buffer == 0u) return 0;
        memcpy(&bh, cage + ta.buffer, sizeof(bh));
        if ((bh.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0) return 0;
    }
    const uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u), itOff = vm->nurseryPtr;
    if (itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff) return 0;
    vm->nurseryPtr = itOff + itSize;
    const ChObjectCell ic = { { CH_CELL_OBJECT, 0u, 4u, vm->arrayIterShape }, 0u, vm->arrayIterProto };
    memcpy(cage + itOff, &ic, sizeof(ic));
    const uint32_t slots[4] = { tOff | CH_STAG_OBJECT, CH_STAG_SMI, (itKind << 3) | CH_STAG_SMI, CH_SV_UNDEFINED };
    memcpy(cage + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)itOff;
    return 1;
}

/* Interpreter-only __ch_get_iter(target) for a plain Array, pristine Map, pristine Set, or an
 * already-constructed pristine Map/Set/Array iterator: builds or returns the iterator with zero
 * Swift bounce. Returns 0, with nothing allocated, otherwise. */
static int ch_interp_get_array_iter(ChVmState *vm, uint64_t target, uint64_t *out) {
    if (!ch_is_object(target) || vm->gcStress != 0 || vm->hasFuelLimit != 0) {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    const uint32_t tOff = ch_as_ptr(target);
    if (tOff == 0) return 0;
    ChCellHeader th;
    memcpy(&th, cage + tOff, sizeof(th));
    uint32_t itShape = 0u, itProto = 0u, itKind = 1u;
    ChCollTable *coll = NULL;
    if (th.kind == CH_CELL_ARRAY) {
        if (vm->arrayIterShape == 0 || vm->arrayIterProto == 0 || vm->arrayProto == 0 ||
            vm->pristineArrayProtoIterSlot == UINT32_MAX) {
            return 0;
        }
        ChArrayCell ac;
        memcpy(&ac, cage + tOff, sizeof(ac));
        if (!ch_interp_array_has_intrinsic_iter(vm, cage, &ac)) return 0;
        itShape = vm->arrayIterShape;
        itProto = vm->arrayIterProto;
        itKind = 1u;
    } else if (th.kind == CH_CELL_OBJECT) {
        uint32_t proto;
        memcpy(&proto, cage + tOff + offsetof(ChObjectCell, proto), 4);
        if (vm->collShape != 0u && th.extra == vm->collShape) {
            if (proto == vm->mapProto && vm->mapIterShape != 0u && vm->mapIterProto != 0u &&
                ch_interp_coll_has_intrinsic_iter(vm, cage, target, 0u) &&
                (coll = ch_interp_coll_table(vm, target, 0u)) != NULL) {
                itShape = vm->mapIterShape;
                itProto = vm->mapIterProto;
                itKind = 2u; /* Map[@@iterator] === Map.prototype.entries */
            } else if (proto == vm->setProto && vm->setIterShape != 0u && vm->setIterProto != 0u &&
                       ch_interp_coll_has_intrinsic_iter(vm, cage, target, 1u) &&
                       (coll = ch_interp_coll_table(vm, target, 1u)) != NULL) {
                itShape = vm->setIterShape;
                itProto = vm->setIterProto;
                itKind = 1u; /* Set[@@iterator] === Set.prototype.values */
            } else {
                return 0;
            }
        } else if (vm->iteratorProto != 0u && vm->pristineIteratorProtoShape != 0u &&
                   vm->pristineIteratorProtoIterSlot != UINT32_MAX) {
            /* Existing Map/Set/Array iterator (e.g. `for (const k of map.keys())`): verify its
             * prototype chain is pristine and %IteratorPrototype%[@@iterator] is intrinsic self. */
            uint32_t wantProtoShape = 0u;
            if (vm->mapIterShape != 0u && th.extra == vm->mapIterShape && proto == vm->mapIterProto) {
                wantProtoShape = vm->mapIterProtoPristineShape;
            } else if (vm->setIterShape != 0u && th.extra == vm->setIterShape && proto == vm->setIterProto) {
                wantProtoShape = vm->setIterProtoPristineShape;
            } else if (vm->arrayIterShape != 0u && th.extra == vm->arrayIterShape && proto == vm->arrayIterProto) {
                wantProtoShape = vm->pristineArrayIterProtoShape;
            }
            if (wantProtoShape == 0u || proto == 0u) return 0;
            ChObjectCell subProto, baseProto;
            memcpy(&subProto, cage + proto, sizeof(subProto));
            if (subProto.header.kind != CH_CELL_OBJECT || subProto.header.extra != wantProtoShape ||
                subProto.proto != vm->iteratorProto) {
                return 0;
            }
            memcpy(&baseProto, cage + vm->iteratorProto, sizeof(baseProto));
            if (baseProto.header.kind != CH_CELL_OBJECT || baseProto.header.extra != vm->pristineIteratorProtoShape) {
                return 0;
            }
            const uint32_t sl = vm->pristineIteratorProtoIterSlot;
            uint32_t sv = 0u;
            if (sl < baseProto.header.aux) {
                memcpy(&sv, cage + vm->iteratorProto + sizeof(ChObjectCell) + (size_t)sl * 4u, 4);
            } else {
                if (baseProto.overflow == 0u) return 0;
                uint32_t ovfLen = 0u;
                memcpy(&ovfLen, cage + baseProto.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                const uint32_t oi = sl - baseProto.header.aux;
                if (oi >= ovfLen) return 0;
                memcpy(&sv, cage + baseProto.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
            }
            if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
            const uint32_t fnOff = sv & ~7u;
            if (fnOff == 0u) return 0;
            ChCellHeader fh;
            memcpy(&fh, cage + fnOff, sizeof(fh));
            if (fh.kind != CH_CELL_NATIVE_FN || (fh.flags & CH_FLAG_JSI_HOST_FN) != 0 ||
                fh.aux != CH_NATIVE_FAST_ITER_SELF) {
                return 0;
            }
            *out = target;
            return 1;
        } else {
            return 0;
        }
    } else {
        return 0;
    }
    const uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    const uint32_t itOff = vm->nurseryPtr;
    if (itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff) return 0;
    vm->nurseryPtr = itOff + itSize;
    ChObjectCell ic = { { CH_CELL_OBJECT, 0, 4u, itShape }, 0, itProto };
    memcpy(cage + itOff, &ic, sizeof(ic));
    /* The fourth slot of a Map or Set iterator is a number (ch_interp_coll_iter_order). */
    const uint32_t slots[4] = {
        tOff | CH_STAG_OBJECT, CH_STAG_SMI, (itKind << 3) | CH_STAG_SMI, coll != NULL ? CH_STAG_SMI : CH_SV_UNDEFINED
    };
    if (coll != NULL) ch_coll_open_walk(coll);
    memcpy(cage + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)itOff;
    return 1;
}

static int ch_interp_list_elems(const ChVmState *vm, uint64_t list, uint64_t *dst, uint32_t cap, uint32_t *outN);

/* The target, `this`, and argument source of Function.prototype.apply / call or Reflect.apply
 * (native fast kind `kind`), called with `thisVal` and `args`. The arguments are either the list
 * `*list` (apply forms) or the raw values `*raw` / `*rawN` (call). Returns 0 when the call must
 * take the Swift path because it throws: Reflect.apply without an argument list object. */
static inline int ch_interp_apply_parts(uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc,
                                        uint64_t *target, uint64_t *thisArg, uint64_t *list, const uint64_t **raw, uint32_t *rawN) {
    *raw = NULL;
    *rawN = 0;
    *list = CH_ETAG_UNDEFINED;
    if (kind == CH_NATIVE_FAST_REFLECT_APPLY) {
        if (argc < 3 || !ch_is_object(args[2])) return 0;
        *target = args[0];
        *thisArg = args[1];
        *list = args[2];
        return 1;
    }
    *target = thisVal;
    *thisArg = argc >= 1 ? args[0] : CH_ETAG_UNDEFINED;
    if (kind == CH_NATIVE_FAST_FN_CALL) {
        if (argc > 1) {
            *raw = args + 1;
            *rawN = argc - 1u;
        }
    } else if (argc >= 2) {
        *list = args[1];
    }
    return 1;
}

/* The SmallValue in slot `slot` of the CH_CELL_OBJECT at `off`, inline or in its overflow array. */
static inline int ch_interp_obj_slot(const uint8_t *cage, uint32_t off, uint32_t slot, uint32_t *sv) {
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (slot < oc.header.aux) {
        memcpy(sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        return 1;
    }
    if (oc.overflow == 0) return 0;
    uint32_t olen;
    memcpy(&olen, cage + oc.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    const uint32_t oi = slot - oc.header.aux;
    if (oi >= olen) return 0;
    memcpy(sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
    return 1;
}

/* 1 when ArraySpeciesCreate(array, n) (JSVM.arraySpeciesCreate) makes a plain array and reads of
 * array properties that are not elements resolve on pristine prototypes: the array has no own
 * properties besides its elements, its prototype is the main realm's Array.prototype with its start
 * shape and Object.prototype as its prototype, Object.prototype has its start shape, `constructor`
 * on Array.prototype is still %Array%, and %Array%[@@species] is still the builtin getter. VMs with
 * extra realms return 0. */
static int ch_interp_array_species_plain(const ChVmState *vm, const uint8_t *cage, const ChArrayCell *ac) {
    if (ac->header.kind != CH_CELL_ARRAY || (ac->header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 ||
        ac->proto == 0 || ac->proto != vm->arrayProto || vm->objectProto == 0 || vm->allFunctionProtoCount != 0 ||
        vm->pristineArrayProtoCtorSlot == UINT32_MAX || vm->pristineArrayCtorSpeciesSlot == UINT32_MAX) {
        return 0;
    }
    ChObjectCell ap;
    memcpy(&ap, cage + ac->proto, sizeof(ap));
    if (ap.header.extra != vm->pristineArrayProtoShape || ap.proto != vm->objectProto) return 0;
    ChCellHeader oph;
    memcpy(&oph, cage + vm->objectProto, sizeof(oph));
    if (oph.extra != vm->pristineObjectProtoShape) return 0;
    uint32_t csv;
    if (!ch_interp_obj_slot(cage, ac->proto, vm->pristineArrayProtoCtorSlot, &csv)) return 0;
    if ((csv & CH_STAG_MASK) != CH_STAG_OBJECT || (csv & ~7u) == 0) return 0;
    ChNativeFnCell nf;
    memcpy(&nf, cage + (csv & ~7u), sizeof(nf));
    if (nf.header.kind != CH_CELL_NATIVE_FN || nf.header.extra != vm->arrayCtorNativeId || nf.hostId == 0) return 0;
    ChCellHeader hph;
    memcpy(&hph, cage + nf.hostId, sizeof(hph));
    if (hph.kind != CH_CELL_OBJECT || hph.extra != vm->pristineArrayCtorPropsShape) return 0;
    uint32_t ssv;
    if (!ch_interp_obj_slot(cage, nf.hostId, vm->pristineArrayCtorSpeciesSlot, &ssv)) return 0;
    if ((ssv & CH_STAG_MASK) != CH_STAG_OBJECT || (ssv & ~7u) == 0) return 0;
    ChAccessorCell acc;
    memcpy(&acc, cage + (ssv & ~7u), sizeof(acc));
    if (acc.header.kind != CH_CELL_ACCESSOR) return 0;
    if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0) {
        if ((acc.getterFnId & CH_STAG_MASK) != CH_STAG_OBJECT || (acc.getterFnId & ~7u) == 0) return 0;
        ChCellHeader gh;
        memcpy(&gh, cage + (acc.getterFnId & ~7u), sizeof(gh));
        return gh.kind == CH_CELL_NATIVE_FN && (gh.flags & CH_FLAG_JSI_HOST_FN) == 0 && gh.extra == vm->arraySpeciesGetterId;
    }
    return acc.getterFnId == vm->arraySpeciesGetterId;
}

/* The elements of a CH_CELL_ARRAY: `len` doubles or SmallValues at `el`. */
typedef struct {
    const uint8_t *el;
    uint32_t len;
    int isDouble;
    int isValue;    /* concat: a single non-array argument value instead of elements */
} ChInterpDense;

/* Fills *d for the array `ac`. Returns 0 when its storage is shorter than its length; holes
 * (CH_SV_EMPTY) are for the caller to check. */
static inline int ch_interp_dense(const uint8_t *cage, const ChArrayCell *ac, ChInterpDense *d) {
    d->len = ac->header.extra;
    d->isDouble = ac->header.aux == CH_ELEM_PACKED_DOUBLE;
    d->isValue = 0;
    d->el = NULL;
    if (d->len == 0) return 1;
    if (ac->storage == 0) return 0;
    uint32_t slen;
    if (d->isDouble) {
        memcpy(&slen, cage + ac->storage + offsetof(ChDoubleArrayCell, len), 4);
        d->el = cage + ac->storage + sizeof(ChDoubleArrayCell);
    } else {
        memcpy(&slen, cage + ac->storage + offsetof(ChSmallValueArrayCell, len), 4);
        d->el = cage + ac->storage + sizeof(ChSmallValueArrayCell);
    }
    return slen >= d->len;
}

/* 1 when the SmallValues el[start ..< start + n] have no hole. */
static inline int ch_interp_svs_packed(const uint8_t *el, uint32_t start, uint32_t n) {
    const uint8_t *p = el + (size_t)start * 4u;
    uint32_t i = 0u;
#if defined(__aarch64__) || defined(_M_ARM64)
    const uint32x4_t vEmpty = vdupq_n_u32(CH_SV_EMPTY);
    while (i + 16u <= n) {
        uint32x4_t a0 = vld1q_u32((const uint32_t *)(const void *)(p + (size_t)i * 4u));
        uint32x4_t a1 = vld1q_u32((const uint32_t *)(const void *)(p + (size_t)(i + 4u) * 4u));
        uint32x4_t a2 = vld1q_u32((const uint32_t *)(const void *)(p + (size_t)(i + 8u) * 4u));
        uint32x4_t a3 = vld1q_u32((const uint32_t *)(const void *)(p + (size_t)(i + 12u) * 4u));
        uint32x4_t m = vorrq_u32(
            vorrq_u32(vceqq_u32(a0, vEmpty), vceqq_u32(a1, vEmpty)),
            vorrq_u32(vceqq_u32(a2, vEmpty), vceqq_u32(a3, vEmpty))
        );
        if (__builtin_expect(vmaxvq_u32(m) != 0u, 0)) return 0;
        i += 16u;
    }
    while (i + 4u <= n) {
        uint32x4_t a0 = vld1q_u32((const uint32_t *)(const void *)(p + (size_t)i * 4u));
        if (__builtin_expect(vmaxvq_u32(vceqq_u32(a0, vEmpty)) != 0u, 0)) return 0;
        i += 4u;
    }
#endif
    for (; i < n; i++) {
        uint32_t sv;
        memcpy(&sv, p + (size_t)i * 4u, 4);
        if (sv == CH_SV_EMPTY) return 0;
    }
    return 1;
}

/* A new nursery array of length `n` with double or SmallValue storage; *el points at its first
 * element, which the caller must write before anything else allocates. Returns 0, with nothing
 * allocated, when the nursery is full or under gcStress. */
static inline int ch_interp_new_dense(ChVmState *vm, uint32_t n, int isDouble, uint64_t *out, uint8_t **el) {
    if (!ch_new_array_fast(vm, n, isDouble ? CH_ELEM_PACKED_DOUBLE : CH_ELEM_PACKED_SV, out)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = ch_as_ptr(*out);
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    ac.header.extra = n;
    memcpy(cage + arrOff, &ac, sizeof(ac));
    if (isDouble) {
        memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &n, 4);
        *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
    } else {
        memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &n, 4);
        *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    }
    return 1;
}

/* Array.prototype.slice's relative index (ToIntegerOrInfinity, then clamped to [0, len]). */
static inline __attribute__((always_inline)) uint32_t ch_interp_rel_index(double d, uint32_t len) {
    if (isnan(d)) return 0;
    if (isinf(d)) return d < 0.0 ? 0u : len;
    const double t = trunc(d);
    if (t < 0.0) {
        const double r = (double)len + t;
        return r <= 0.0 ? 0u : (uint32_t)r;
    }
    return t >= (double)len ? len : (uint32_t)t;
}

/* SameValueZero(v, search) for a search value that is not a cell (BigInt or symbol). */
static inline int ch_interp_same_value_zero(const uint8_t *cage, uint64_t v, uint64_t search) {
    if (ch_is_number(search)) {
        if (!ch_is_number(v)) return 0;
        const double a = ch_u64_to_f64(v), b = ch_u64_to_f64(search);
        return a == b || (isnan(a) && isnan(b));
    }
    if (ch_is_string(search)) return ch_is_string(v) && ch_str_eq_fast(cage, v, search);
    return v == search;
}

static inline int ch_parse_ascii_digits(const uint8_t *p, uint32_t len, uint32_t idx, uint32_t count, int64_t *outVal) {
    if (idx + count > len) return 0;
    int64_t v = 0;
    for (uint32_t k = 0; k < count; k++) {
        uint8_t b = p[idx + k];
        if (b < '0' || b > '9') return 0;
        v = v * 10 + (int64_t)(b - '0');
    }
    *outVal = v;
    return 1;
}

static inline int64_t ch_days_from_civil(int64_t y0, int64_t m0, int64_t d) {
    int64_t y = y0 - (m0 <= 2 ? 1 : 0);
    int64_t era = (y >= 0 ? y : y - 399) / 400;
    int64_t yoe = y - era * 400;
    int64_t doy = (153 * (m0 + (m0 > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

/* Fast ISO-8601 UTC / explicit-timezone parser matching BuiltinsExtra.parseISODateCString.
 * Returns 1 with *outMs set for valid UTC/offset ISO strings, else 0 (take Swift fallback). */
static int ch_interp_date_parse_iso(const uint8_t *cage, uint64_t arg0, uint64_t *out) {
    if (!ch_is_string(arg0)) return 0;
    uint32_t off = ch_as_ptr(arg0);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if ((hdr.flags & CH_FLAG_ASCII) == 0) return 0;
    const uint8_t *p = NULL;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        p = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        p = ext.ptr;
    } else {
        return 0;
    }
    if (p == NULL) return 0;
    uint32_t len = hdr.extra;
    while (len > 0 && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) { p++; len--; }
    while (len > 0 && (p[len - 1] == ' ' || p[len - 1] == '\t' || p[len - 1] == '\n' || p[len - 1] == '\r')) { len--; }
    if (len < 4u) return 0;
    uint32_t idx = 0;
    int64_t year = 0;
    if (p[0] == '+' || p[0] == '-') {
        int neg = (p[0] == '-');
        int64_t y6 = 0;
        if (!ch_parse_ascii_digits(p, len, 1u, 6u, &y6)) return 0;
        if (neg && y6 == 0) return 0;
        year = neg ? -y6 : y6;
        idx = 7u;
    } else {
        if (!ch_parse_ascii_digits(p, len, 0u, 4u, &year)) return 0;
        idx = 4u;
    }
    int64_t month = 1;
    int64_t day = 1;
    if (idx < len && p[idx] == '-') {
        if (!ch_parse_ascii_digits(p, len, idx + 1u, 2u, &month) || month < 1 || month > 12) return 0;
        idx += 3u;
        if (idx < len && p[idx] == '-') {
            if (!ch_parse_ascii_digits(p, len, idx + 1u, 2u, &day) || day < 1 || day > 31) return 0;
            idx += 3u;
        }
    }
    if (idx == len) {
        double ms = (double)ch_days_from_civil(year, month, day) * 86400000.0;
        if (!isfinite(ms) || fabs(ms) > 8.64e15) {
            *out = CH_CANONICAL_NAN_BITS;
        } else {
            double tr = trunc(ms);
            *out = ch_f64_to_u64(tr == 0.0 ? 0.0 : tr);
        }
        return 1;
    }
    if (p[idx] != 'T' && p[idx] != 't') return 0;
    idx += 1u;
    int64_t hh = 0, mm = 0;
    if (!ch_parse_ascii_digits(p, len, idx, 2u, &hh) || idx + 2u >= len || p[idx + 2u] != ':' ||
        !ch_parse_ascii_digits(p, len, idx + 3u, 2u, &mm) || hh > 24 || mm > 59) {
        return 0;
    }
    idx += 5u;
    int64_t ss = 0, msPart = 0;
    if (idx < len && p[idx] == ':') {
        if (!ch_parse_ascii_digits(p, len, idx + 1u, 2u, &ss) || ss > 59) return 0;
        idx += 3u;
        if (idx < len && p[idx] == '.') {
            idx += 1u;
            int64_t frac = 0;
            uint32_t digits = 0;
            while (idx < len && p[idx] >= '0' && p[idx] <= '9') {
                if (digits < 3u) {
                    frac = frac * 10 + (int64_t)(p[idx] - '0');
                    digits++;
                }
                idx++;
            }
            if (digits == 0) return 0;
            while (digits < 3u) { frac *= 10; digits++; }
            msPart = frac;
        }
    }
    if (hh == 24 && (mm != 0 || ss != 0 || msPart != 0)) return 0;
    if (idx >= len) return 0; /* Local time without timezone: let Swift resolve local TZ */
    int64_t tzOffsetMs = 0;
    if (p[idx] == 'Z' || p[idx] == 'z') {
        idx += 1u;
    } else if (p[idx] == '+' || p[idx] == '-') {
        int64_t sign = (p[idx] == '-') ? -1 : 1;
        idx += 1u;
        int64_t tzh = 0, tzm = 0;
        if (!ch_parse_ascii_digits(p, len, idx, 2u, &tzh) || tzh > 23) return 0;
        idx += 2u;
        if (idx < len && p[idx] == ':') idx += 1u;
        if (!ch_parse_ascii_digits(p, len, idx, 2u, &tzm) || tzm > 59) return 0;
        idx += 2u;
        tzOffsetMs = sign * (tzh * 60 + tzm) * 60000;
    } else {
        return 0;
    }
    if (idx != len) return 0;
    int64_t days = ch_days_from_civil(year, month, day);
    double utcMs = (double)days * 86400000.0 + (double)((hh * 3600 + mm * 60 + ss) * 1000 + msPart - tzOffsetMs);
    if (!isfinite(utcMs) || fabs(utcMs) > 8.64e15) {
        *out = CH_CANONICAL_NAN_BITS;
    } else {
        double tr = trunc(utcMs);
        *out = ch_f64_to_u64(tr == 0.0 ? 0.0 : tr);
    }
    return 1;
}

/* Fast BigInt(str) for ASCII decimal strings fitting in <= 18 decimal digits (1 uint64_t limb). */
static int ch_interp_bigint_from_str(ChVmState *vm, uint64_t arg0, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_string(arg0)) return 0;
    uint32_t off = ch_as_ptr(arg0);
    if (off == 0) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    const uint8_t *p = NULL;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        p = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        p = ext.ptr;
    } else {
        return 0;
    }
    if (p == NULL) return 0;
    return ch_bigint_parse_fast(vm, p, (size_t)hdr.extra, out);
}

/* ToString for CH_NATIVE_FAST_TO_STRING: a string as is, and an integral number of magnitude below
 * 2^53 as its decimal digits in a new ASCII string (JSVM.ecmaDoubleToString gives the same digits:
 * every such integer is exact, so its shortest round-trip form is the integer itself, and -0 is
 * "0"). Returns 0 for other values and under gcStress. */
static int ch_interp_to_string_fast(ChVmState *vm, uint64_t v, uint64_t *out) {
    if (ch_is_string(v)) {
        *out = v;
        return 1;
    }
    if (!ch_is_number(v) || vm->gcStress != 0) return 0;
    const double d = ch_u64_to_f64(v);
    uint8_t buf[36];
    const uint32_t len = chamois_ecma_number_to_ascii(d, buf);
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)len) + 7u) & ~7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    uint8_t *cage = vm->cageBase;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0, len }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    memcpy(cage + off + sizeof(ChStringInlineCell), buf, len);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* The bytes and length of a string (inline or external), and its header flags. */
static inline __attribute__((always_inline)) int ch_interp_str_bytes(const uint8_t *cage, uint64_t v, const uint8_t **bytes, uint32_t *len, uint8_t *flags) {
    if (!ch_is_string(v)) return 0;
    const uint32_t off = ch_as_ptr(v);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(*bytes));
        if (*bytes == NULL && hdr.extra != 0) return 0;
    } else {
        return 0;
    }
    *len = hdr.extra;
    *flags = hdr.flags;
    return 1;
}

/* The bytes and length of an ASCII string (inline or external). */
static inline __attribute__((always_inline)) int ch_interp_ascii_bytes(const uint8_t *cage, uint64_t v, const uint8_t **bytes, uint32_t *len) {
    uint8_t flags;
    return ch_interp_str_bytes(cage, v, bytes, len, &flags) && (flags & CH_FLAG_ASCII) != 0;
}

/* Interpreter-only String.prototype.toUpperCase (upper = 1) / toLowerCase on an ASCII string of at
 * most 1,024 bytes: the receiver itself when no letter changes, else a new ASCII inline string.
 * Returns 0 for every other case (non-ASCII strings, String objects, a full nursery, gcStress). */
static int ch_interp_string_case(ChVmState *vm, uint64_t thisVal, int upper, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *src;
    uint32_t len;
    if (!ch_interp_ascii_bytes(cage, thisVal, &src, &len) || len > 1024u) return 0;
    const uint8_t lo = upper ? 'a' : 'A', hi = upper ? 'z' : 'Z';
    uint32_t i = 0;
    while (i < len && (src[i] < lo || src[i] > hi)) i++;
    if (i == len) {
        *out = thisVal;
        return 1;
    }
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)len) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, len }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    uint8_t *dst = cage + off + sizeof(ChStringInlineCell);
    memcpy(dst, src, len);
    for (; i < len; i++) {
        if (dst[i] >= lo && dst[i] <= hi) dst[i] ^= 0x20u;
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* --- Map and Set (ChCollTable, filled and owned by Swift: CollectionIndex.swift) --- */

/* JSVM.collectionMix. */
static inline uint32_t ch_coll_mix(uint64_t x) {
    uint64_t z = x * UINT64_C(0x9E3779B97F4A7C15);
    z ^= z >> 32;
    z *= UINT64_C(0xD6E8FEB86659FD93);
    z ^= z >> 29;
    return (uint32_t)z;
}

/* The table of a Map (isSet 0) or Set (isSet 1) receiver without other own properties: an object
 * with vm->collShape, whose inline slot 0 holds its collection id as an SMI, and whose table is in
 * vm->collCache. NULL otherwise; the Swift builtin then runs (own properties) or throws. */
static inline __attribute__((always_inline)) ChCollTable *ch_interp_coll_table(const ChVmState *vm, uint64_t recv, uint32_t isSet) {
    if (!ch_is_object(recv) || vm->collShape == 0 || vm->collCache == NULL) return NULL;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(recv);
    if (off == 0) return NULL;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || hdr.extra != vm->collShape || hdr.aux == 0) return NULL;
    uint32_t sv;
    memcpy(&sv, cage + off + sizeof(ChObjectCell), 4);
    if ((sv & CH_STAG_MASK) != CH_STAG_SMI) return NULL;
    const int32_t id = ((int32_t)sv) >> 3;
    if (id <= 0) return NULL;
    const ChCollCacheEntry *e = &vm->collCache[(uint32_t)id & vm->collCacheMask];
    if (e->id != (uint32_t)id || e->table == NULL || e->table->isSet != isSet) return NULL;
    return e->table;
}

/* The built-in getters `Map.prototype.size` and `Set.prototype.size`, for a call of the native
 * function `getterId`. Returns 0 for all other functions and receivers. */
static inline int ch_interp_coll_size(const ChVmState *vm, uint32_t getterId, uint64_t recv, uint64_t *out) {
    const uint32_t isSet = getterId == vm->setSizeGetterId;
    if (!isSet && getterId != vm->mapSizeGetterId) return 0;
    const ChCollTable *t = ch_interp_coll_table(vm, recv, isSet);
    if (t == NULL) return 0;
    *out = ch_f64_to_u64((double)t->liveCount);
    return 1;
}

/* JSVM.collectionKey: the SameValueZero key for raw (-0 becomes +0) and its hash. Numbers and
 * immediates hash their bits (every NaN as the canonical NaN), strings their bytes (fnv1a32), and
 * objects, functions, and symbols their address (*byAddress = 1). Returns 0 for BigInts and for
 * strings that C cannot read. */
static int ch_interp_coll_key(uint8_t *cage, uint64_t raw, uint64_t *key, uint32_t *hash, int *byAddress) {
    *key = raw;
    *byAddress = 0;
    if (ch_is_number(raw)) {
        const double d = ch_u64_to_f64(raw);
        if (d != d) {
            *hash = ch_coll_mix(CH_CANONICAL_NAN_BITS);
            return 1;
        }
        if (d == 0.0) *key = 0; /* +0 */
        *hash = ch_coll_mix(*key);
        return 1;
    }
    if (ch_is_string(raw)) {
        uint32_t off = ch_as_ptr(raw);
        if (__builtin_expect(off == 0, 0)) return 0;
        uint32_t h;
        memcpy(&h, cage + off + offsetof(ChStringInlineCell, hash), 4);
        if (__builtin_expect(h != 0u, 1)) {
            *hash = h;
            return 1;
        }
        const uint8_t *bytes = NULL;
        uint32_t len = 0;
        if (!ch_str_hash_cached_bytes(cage, raw, &h, &bytes, &len)) return 0;
        *hash = h;
        return 1;
    }
    if (raw >= CH_FIRST_PTR_BITS) {
        const uint32_t off = (uint32_t)raw;
        if ((raw & CH_PTAG_MASK) == CH_PTAG_CELL && off != 0) {
            ChCellHeader h;
            memcpy(&h, cage + off, sizeof(h));
            if (h.kind == CH_CELL_BIGINT) return 0;
        }
        *byAddress = off != 0;
    }
    *hash = ch_coll_mix(raw);
    return 1;
}

/* JSVM.collectionKeysEqual for a lookup key from ch_interp_coll_key (never a BigInt). */
static inline int ch_interp_coll_keys_equal(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (a == b) return 1;
    if (ch_is_string(a) && ch_is_string(b)) {
        const uint32_t oa = ch_as_ptr(a);
        const uint32_t ob = ch_as_ptr(b);
        if (__builtin_expect(oa == 0u || ob == 0u, 0)) return 0;
        ChCellHeader ha, hb;
        memcpy(&ha, cage + oa, sizeof(ha));
        memcpy(&hb, cage + ob, sizeof(hb));
        const uint32_t len = ha.extra;
        if (len != hb.extra) return 0;
        if (len == 0u) return 1;
        if (__builtin_expect(ha.kind == CH_CELL_STRING_INLINE && hb.kind == CH_CELL_STRING_INLINE, 1)) {
            const uint8_t *pa = cage + oa + sizeof(ChStringInlineCell);
            const uint8_t *pb = cage + ob + sizeof(ChStringInlineCell);
            if (len <= 8u) {
                uint64_t wa, wb;
                memcpy(&wa, pa, 8u);
                memcpy(&wb, pb, 8u);
                if (len == 8u) return wa == wb;
                const uint64_t mask = (UINT64_C(1) << (len * 8u)) - 1u;
                return ((wa ^ wb) & mask) == 0u;
            }
            if (len <= 16u) {
                uint64_t wa0, wb0, wa1, wb1;
                memcpy(&wa0, pa, 8u);
                memcpy(&wb0, pb, 8u);
                if (wa0 != wb0) return 0;
                memcpy(&wa1, pa + 8u, 8u);
                memcpy(&wb1, pb + 8u, 8u);
                const uint32_t rem = len - 8u;
                if (rem == 8u) return wa1 == wb1;
                const uint64_t mask = (UINT64_C(1) << (rem * 8u)) - 1u;
                return ((wa1 ^ wb1) & mask) == 0u;
            }
            return memcmp(pa, pb, len) == 0;
        }
        const uint8_t *pa, *pb;
        uint32_t la, lb;
        uint8_t fa, fb;
        if (!ch_interp_str_bytes(cage, a, &pa, &la, &fa) || !ch_interp_str_bytes(cage, b, &pb, &lb, &fb) || la != lb) return 0;
        return memcmp(pa, pb, la) == 0;
    }
    if (ch_is_number(a) && ch_is_number(b)) {
        const double x = ch_u64_to_f64(a), y = ch_u64_to_f64(b);
        return x == y || (x != x && y != y);
    }
    return 0;
}

/* JSVM.collectionIndexFind: returns the position of the live entry for key, or -1.
 * When `outSlot` is non-NULL:
 *   - on hit (>= 0), `*outSlot` receives the slot index holding the found entry;
 *   - on miss (-1) with `t->slotCount != 0`, `*outSlot` receives the first CH_COLL_DELETED_SLOT
 *     seen during probing, or the terminating CH_COLL_EMPTY_SLOT, so append needs no second probe. */
static inline int64_t ch_interp_coll_find_slot(const uint8_t *cage, const ChCollTable *t, uint64_t key, uint32_t hash, uint32_t *outSlot) {
    if (t->slotCount == 0u) {
        if (outSlot != NULL) *outSlot = UINT32_MAX;
        return -1;
    }
    const uint32_t mask = t->slotCount - 1u;
    const uint32_t *slots = t->slots;
    const ChCollEntry *entries = t->entries;
    uint32_t i = hash & mask;
    uint32_t firstDeleted = UINT32_MAX;
    for (;;) {
        const uint32_t s = slots[i];
        if (s == CH_COLL_EMPTY_SLOT) {
            if (outSlot != NULL) *outSlot = (firstDeleted != UINT32_MAX) ? firstDeleted : i;
            return -1;
        }
        if (s != CH_COLL_DELETED_SLOT) {
            const ChCollEntry *e = &entries[s - 1u];
            if (e->hash == hash && ch_interp_coll_keys_equal(cage, e->key, key)) {
                if (outSlot != NULL) *outSlot = i;
                return (int64_t)(s - 1u);
            }
        } else if (firstDeleted == UINT32_MAX) {
            firstDeleted = i;
        }
        i = (i + 1u) & mask;
    }
}

/* Inline Map / WeakMap receiver + PIC check for quickened CH_XOP_CALL_METHOD_MAP_* / WEAKMAP_*.
 * Validates the monomorphic collection PIC entry, verifies the prototype slot still holds the
 * expected native collection method, and resolves the ChCollTable from inline slot 0. */
static inline __attribute__((always_inline)) ChCollTable *ch_interp_coll_method_table(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t recv,
    const ChPic4 *ic,
    uint16_t expectAux,
    uint8_t expectKind
) {
    if (__builtin_expect(!ch_is_object(recv) || vm->collCache == NULL, 0)) return NULL;
    const uint32_t off = ch_as_ptr(recv);
    if (__builtin_expect(off == 0u, 0)) return NULL;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    const ChPicEntry *e0 = &ic->entries[0];
    const uint32_t collShape = vm->collShape;
    if (__builtin_expect(
            oc.header.kind != CH_CELL_OBJECT ||
            oc.header.extra != collShape ||
            e0->shapeId != collShape ||
            collShape == 0u ||
            e0->kindEpoch != ((vm->picEpoch << 8) | CH_PIC_PROTO_INLINE) ||
            oc.proto != e0->aux || oc.proto == 0u || oc.header.aux == 0u, 0)) {
        return NULL;
    }
    uint32_t fnSv;
    memcpy(&fnSv, cage + oc.proto + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
    if (__builtin_expect((fnSv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return NULL;
    const uint32_t fnOff = fnSv & ~7u;
    if (__builtin_expect(fnOff == 0u, 0)) return NULL;
    ChCellHeader nhdr;
    memcpy(&nhdr, cage + fnOff, sizeof(nhdr));
    if (__builtin_expect(nhdr.kind != CH_CELL_NATIVE_FN ||
            (nhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            nhdr.aux != expectAux, 0)) {
        return NULL;
    }
    uint32_t idSv;
    memcpy(&idSv, cage + off + sizeof(ChObjectCell), 4);
    if (__builtin_expect((idSv & CH_STAG_MASK) != CH_STAG_SMI, 0)) return NULL;
    const int32_t cid = ((int32_t)idSv) >> 3;
    if (__builtin_expect(cid <= 0, 0)) return NULL;
    const ChCollCacheEntry *ce = &vm->collCache[(uint32_t)cid & vm->collCacheMask];
    ChCollTable *t = ce->table;
    if (__builtin_expect(ce->id != (uint32_t)cid || t == NULL || t->isSet != expectKind, 0)) return NULL;
    return t;
}

static inline __attribute__((always_inline)) ChCollTable *ch_interp_map_method_table(
    const ChVmState *vm,
    const uint8_t *cage,
    uint64_t recv,
    const ChPic4 *ic,
    uint16_t expectAux
) {
    return ch_interp_coll_method_table(vm, cage, recv, ic, expectAux, CH_COLL_KIND_MAP);
}

#if CH_HAVE_TAIL_DISPATCH
/* Inline byte comparison for two inline string keys in Map/Set probe loops (zero lib calls).
 * Returns 1 if equal, 0 if unequal, -1 if either string is external (caller falls back to slow). */
static inline __attribute__((always_inline)) int ch_interp_coll_str_eq_inline(const uint8_t *cage, uint64_t a, uint64_t b) {
    const uint32_t oa = ch_as_ptr(a);
    const uint32_t ob = ch_as_ptr(b);
    if (__builtin_expect(oa == 0u || ob == 0u, 0)) return 0;
    ChCellHeader ha, hb;
    memcpy(&ha, cage + oa, sizeof(ha));
    memcpy(&hb, cage + ob, sizeof(hb));
    const uint32_t len = ha.extra;
    if (len != hb.extra) return 0;
    if (len == 0u) return 1;
    if (__builtin_expect(ha.kind != CH_CELL_STRING_INLINE || hb.kind != CH_CELL_STRING_INLINE, 0)) return -1;
    const uint8_t *pa = cage + oa + sizeof(ChStringInlineCell);
    const uint8_t *pb = cage + ob + sizeof(ChStringInlineCell);
    if (len <= 8u) {
        uint64_t wa, wb;
        memcpy(&wa, pa, 8u);
        memcpy(&wb, pb, 8u);
        if (len == 8u) return wa == wb;
        const uint64_t mask = (UINT64_C(1) << (len * 8u)) - 1u;
        return ((wa ^ wb) & mask) == 0u;
    }
    if (len <= 16u) {
        uint64_t wa0, wb0, wa1, wb1;
        memcpy(&wa0, pa, 8u);
        memcpy(&wb0, pb, 8u);
        if (wa0 != wb0) return 0;
        memcpy(&wa1, pa + 8u, 8u);
        memcpy(&wb1, pb + 8u, 8u);
        const uint32_t rem = len - 8u;
        if (rem == 8u) return wa1 == wb1;
        const uint64_t mask = (UINT64_C(1) << (rem * 8u)) - 1u;
        return ((wa1 ^ wb1) & mask) == 0u;
    }
    uint32_t off = 0u;
    while (off + 8u <= len) {
        uint64_t wa, wb;
        memcpy(&wa, pa + off, 8u);
        memcpy(&wb, pb + off, 8u);
        if (wa != wb) return 0;
        off += 8u;
    }
    if (off < len) {
        const uint32_t rem = len - off;
        uint64_t wa, wb;
        memcpy(&wa, pa + off, 8u);
        memcpy(&wb, pb + off, 8u);
        const uint64_t mask = (UINT64_C(1) << (rem * 8u)) - 1u;
        return ((wa ^ wb) & mask) == 0u;
    }
    return 1;
}
#endif

/* JSVM.collectionIndexRefresh: ensures address hashes are current for vm->gcEpoch. */
static inline int ch_interp_coll_refresh(const ChVmState *vm, ChCollTable *t) {
    if (t->addressKeys == 0u || t->validEpoch == vm->gcEpoch) return 1;
    if (t->majorGCs != vm->majorGCs || (t->youngAddressKeys != 0u && t->minorGCs != vm->minorGCs)) {
        return ch_coll_rebuild_index(vm, t);
    }
    t->minorGCs = vm->minorGCs;
    t->validEpoch = vm->gcEpoch;
    return 1;
}

/* JSVM.mapAppend / setAdd for any key (including address-hashed keys) not already in the table,
 * growing entries via realloc and rebuilding slots in C when needed. Never allocates in the GC cage.
 * When `insertSlot != UINT32_MAX` and no rebuild is needed, writes directly into `t->slots[insertSlot]`
 * (found during the preceding ch_interp_coll_find_slot probe) without scanning `t->slots` again. */
static int ch_interp_coll_append(ChVmState *vm, ChCollTable *t, uint64_t key, uint32_t hash, int byAddress, uint64_t val, uint32_t insertSlot) {
    /* A full table: remove the dead entries when they are a good part of it, or grow. */
    if (t->count >= t->cap && t->liveCount < t->count && t->count - t->liveCount >= t->cap / 4u) {
        if (!ch_coll_rebuild_index(vm, t)) return 0;
        insertSlot = UINT32_MAX;
    }
    if (t->count >= t->cap) {
        if (t->count >= (1u << 30) || t->cap >= (1u << 30)) return 0;
        uint32_t newCap = t->cap * 2u;
        if (newCap < 8u) newCap = 8u;
        if (newCap <= t->count) newCap = t->count + 1u;
        ChCollEntry *p = (ChCollEntry *)realloc(t->entries, (size_t)newCap * sizeof(ChCollEntry));
        if (p == NULL) return 0;
        // @ref LLP 0002#collection-table-memory -- count each growth, or dead Maps keep their tables until an unrelated GC
        vm->collYoungBytes += (uint64_t)(newCap - t->cap) * CH_COLL_BYTES_PER_ENTRY;
        t->entries = p;
        t->cap = newCap;
    }
    const uint32_t pos = t->count;
    const ChCollEntry e = { key, val, hash, 1u, (uint8_t)(byAddress ? 1u : 0u), 0u };
    t->entries[pos] = e;
    ch_coll_note_store(vm, t, pos, key, val);
    t->count = pos + 1u;
    t->liveCount++;
    const uint32_t prevAddrKeys = t->addressKeys;
    const uint32_t prevYoung = t->youngAddressKeys;
    const uint32_t prevMinor = t->minorGCs;
    const uint32_t prevMajor = t->majorGCs;
    const uint32_t prevEpoch = t->validEpoch;
    if (byAddress) {
        if (t->addressKeys == 0u) {
            t->minorGCs = vm->minorGCs;
            t->majorGCs = vm->majorGCs;
            t->youngAddressKeys = 0u;
            t->validEpoch = vm->gcEpoch;
        }
        t->addressKeys++;
        const uint32_t off = (uint32_t)key;
        if (off >= vm->nurseryStart && off < vm->nurseryEnd) {
            if (t->youngAddressKeys == 0u) t->minorGCs = vm->minorGCs;
            t->youngAddressKeys = 1u;
        }
    }
    if (t->slotCount == 0u || ((uint64_t)t->used + 1u) * 2u > (uint64_t)t->slotCount) {
        if (!ch_coll_rebuild_index(vm, t)) {
            t->count = pos;
            t->liveCount--;
            t->addressKeys = prevAddrKeys;
            t->youngAddressKeys = prevYoung;
            t->minorGCs = prevMinor;
            t->majorGCs = prevMajor;
            t->validEpoch = prevEpoch;
            return 0;
        }
        return 1;
    }
    uint32_t i = insertSlot;
    if (i < t->slotCount) {
        if (t->slots[i] == CH_COLL_EMPTY_SLOT) {
            t->used++;
        }
    } else {
        const uint32_t mask = t->slotCount - 1u;
        i = hash & mask;
        for (;;) {
            const uint32_t s = t->slots[i];
            if (s == CH_COLL_EMPTY_SLOT) {
                t->used++;
                break;
            }
            if (s == CH_COLL_DELETED_SLOT) break;
            i = (i + 1u) & mask;
        }
    }
    t->slots[i] = pos + 1u;
    return 1;
}

/* CanBeHeldWeakly(raw): objects, closures, and non-registered symbols (header.aux bit 0 == 0). */
static inline int ch_interp_is_weak_key(const uint8_t *cage, uint64_t raw) {
    if (ch_is_object(raw) || ch_is_closure(raw)) {
        return ch_as_ptr(raw) != 0u;
    }
    if (ch_is_cell(raw)) {
        const uint32_t off = ch_as_ptr(raw);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        return hdr.kind == CH_CELL_SYMBOL && (hdr.aux & 1u) == 0u;
    }
    return 0;
}

/* Map.prototype.get / has / set / delete, Set.prototype.has / add / delete, and
 * WeakMap.prototype.get / has / set / delete on a receiver from ch_interp_coll_table. They give
 * the results of the Swift builtins and change the table as they do, including address-hashed
 * keys, entry growth, and post-GC index rebuilds. Only BigInt keys, invalid WeakMap.set keys, or
 * C heap OOM fall back to Swift. Never allocates in the GC cage. */
static int ch_interp_coll_op(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if ((kind >= CH_NATIVE_FAST_WEAKMAP_GET && kind <= CH_NATIVE_FAST_WEAKMAP_DELETE) ||
        (kind >= CH_NATIVE_FAST_WEAKSET_HAS && kind <= CH_NATIVE_FAST_WEAKSET_DELETE)) {
        const uint32_t isWeakSet = (kind >= CH_NATIVE_FAST_WEAKSET_HAS && kind <= CH_NATIVE_FAST_WEAKSET_DELETE) ? 1u : 0u;
        ChCollTable *t = ch_interp_coll_table(vm, thisVal, isWeakSet ? CH_COLL_KIND_WEAKSET : CH_COLL_KIND_WEAKMAP);
        if (t == NULL) return 0;
        const uint8_t *cage = vm->cageBase;
        const uint64_t rawKey = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
        if (!ch_interp_is_weak_key(cage, rawKey)) {
            if (kind == CH_NATIVE_FAST_WEAKMAP_GET) {
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            if (kind == CH_NATIVE_FAST_WEAKMAP_HAS || kind == CH_NATIVE_FAST_WEAKMAP_DELETE ||
                kind == CH_NATIVE_FAST_WEAKSET_HAS || kind == CH_NATIVE_FAST_WEAKSET_DELETE) {
                *out = CH_ETAG_FALSE;
                return 1;
            }
            return 0; /* WeakMap.set / WeakSet.add throws TypeError via Swift */
        }
        if (!ch_interp_coll_refresh(vm, t)) return 0;
        const uint32_t hash = ch_coll_mix(rawKey);
        uint32_t slotIdx = UINT32_MAX;
        const int64_t pos = ch_interp_coll_find_slot(cage, t, rawKey, hash, &slotIdx);
        switch (kind) {
        case CH_NATIVE_FAST_WEAKMAP_GET:
            *out = pos >= 0 ? t->entries[pos].value : CH_ETAG_UNDEFINED;
            return 1;
        case CH_NATIVE_FAST_WEAKMAP_HAS:
        case CH_NATIVE_FAST_WEAKSET_HAS:
            *out = pos >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        case CH_NATIVE_FAST_WEAKMAP_SET: {
            const uint64_t val = argc > 1u ? args[1] : CH_ETAG_UNDEFINED;
            if (pos >= 0) {
                t->entries[pos].value = val;
                ch_coll_note_store(vm, t, (uint32_t)pos, 0u, val);
            } else if (!ch_interp_coll_append(vm, t, rawKey, hash, 1, val, slotIdx)) {
                return 0;
            }
            *out = thisVal;
            return 1;
        }
        case CH_NATIVE_FAST_WEAKSET_ADD: {
            if (pos < 0 && !ch_interp_coll_append(vm, t, rawKey, hash, 1, CH_ETAG_UNDEFINED, slotIdx)) {
                return 0;
            }
            *out = thisVal;
            return 1;
        }
        case CH_NATIVE_FAST_WEAKMAP_DELETE:
        case CH_NATIVE_FAST_WEAKSET_DELETE: {
            if (pos < 0) {
                *out = CH_ETAG_FALSE;
                return 1;
            }
            ch_coll_remove(vm, t, (uint32_t)pos, slotIdx);
            *out = CH_ETAG_TRUE;
            return 1;
        }
        default:
            return 0;
        }
    }
    const uint32_t isSet = (kind == CH_NATIVE_FAST_SET_HAS || kind == CH_NATIVE_FAST_SET_ADD || kind == CH_NATIVE_FAST_SET_DELETE ||
                            kind == CH_NATIVE_FAST_SET_CLEAR) ? 1u : 0u;
    ChCollTable *t = ch_interp_coll_table(vm, thisVal, isSet);
    if (t == NULL) return 0;
    if (kind == CH_NATIVE_FAST_MAP_CLEAR || kind == CH_NATIVE_FAST_SET_CLEAR) {
        ch_coll_clear(t);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    uint8_t *cage = vm->cageBase;
    uint64_t key;
    uint32_t hash;
    int byAddress;
    if (!ch_interp_coll_key(cage, argc > 0 ? args[0] : CH_ETAG_UNDEFINED, &key, &hash, &byAddress)) return 0;
    if (byAddress && !ch_interp_coll_refresh(vm, t)) return 0;
    uint32_t slotIdx = UINT32_MAX;
    const int64_t pos = ch_interp_coll_find_slot(cage, t, key, hash, &slotIdx);
    switch (kind) {
    case CH_NATIVE_FAST_MAP_GET:
        *out = pos >= 0 ? t->entries[pos].value : CH_ETAG_UNDEFINED;
        return 1;
    case CH_NATIVE_FAST_MAP_HAS:
    case CH_NATIVE_FAST_SET_HAS:
        *out = pos >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    case CH_NATIVE_FAST_MAP_SET: {
        const uint64_t val = argc > 1 ? args[1] : CH_ETAG_UNDEFINED;
        if (pos >= 0) {
            t->entries[pos].value = val;
            ch_coll_note_store(vm, t, (uint32_t)pos, 0u, val);
        } else if (!ch_interp_coll_append(vm, t, key, hash, byAddress, val, slotIdx)) {
            return 0;
        }
        *out = thisVal;
        return 1;
    }
    case CH_NATIVE_FAST_SET_ADD:
        if (pos < 0 && !ch_interp_coll_append(vm, t, key, hash, byAddress, CH_ETAG_UNDEFINED, slotIdx)) return 0;
        *out = thisVal;
        return 1;
    case CH_NATIVE_FAST_MAP_DELETE:
    case CH_NATIVE_FAST_SET_DELETE: {
        if (pos < 0) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        ch_coll_remove(vm, t, (uint32_t)pos, slotIdx);
        *out = CH_ETAG_TRUE;
        return 1;
    }
    default:
        return 0;
    }
}

int ch_coll_add(ChVmState *vm, ChCollTable *t, uint64_t rawKey, uint64_t value) {
    uint8_t *cage = vm->cageBase;
    uint64_t key = rawKey;
    uint32_t hash;
    int byAddress = 1;
    if (t->isSet >= CH_COLL_KIND_WEAKMAP) {
        if (!ch_interp_is_weak_key(cage, rawKey)) return 0;
        hash = ch_coll_mix(rawKey);
    } else if (!ch_interp_coll_key(cage, rawKey, &key, &hash, &byAddress)) {
        return 0;
    }
    if (byAddress && !ch_interp_coll_refresh(vm, t)) return 0;
    uint32_t slot = UINT32_MAX;
    const int64_t pos = ch_interp_coll_find_slot(cage, t, key, hash, &slot);
    const int hasValue = t->isSet == CH_COLL_KIND_MAP || t->isSet == CH_COLL_KIND_WEAKMAP;
    if (pos < 0) return ch_interp_coll_append(vm, t, key, hash, byAddress, hasValue ? value : CH_ETAG_UNDEFINED, slot);
    if (hasValue) {
        t->entries[pos].value = value;
        ch_coll_note_store(vm, t, (uint32_t)pos, 0u, value);
    }
    return 1;
}

int ch_coll_append(ChVmState *vm, ChCollTable *t, uint64_t key, uint32_t hash, int byAddress, uint64_t value) {
    return ch_interp_coll_append(vm, t, key, hash, byAddress, value, UINT32_MAX);
}

int ch_coll_adder_is_intrinsic(const ChVmState *vm, uint32_t isSet) {
    const uint8_t *cage = vm->cageBase;
    const uint32_t protoOff = isSet ? vm->setProto : vm->mapProto;
    const uint32_t shape = isSet ? vm->setProtoPristineShape : vm->mapProtoPristineShape;
    const uint32_t slot = isSet ? vm->setProtoAddSlot : vm->mapProtoSetSlot;
    uint32_t sv;
    if (protoOff == 0u || shape == 0u || slot == UINT32_MAX || !ch_interp_shape_slot(cage, protoOff, shape, slot, &sv)) return 0;
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~CH_STAG_MASK) == 0u) return 0;
    ChCellHeader fn;
    memcpy(&fn, cage + (sv & ~CH_STAG_MASK), sizeof(fn));
    return fn.kind == CH_CELL_NATIVE_FN && (fn.flags & CH_FLAG_JSI_HOST_FN) == 0 &&
        fn.aux == (isSet ? CH_NATIVE_FAST_SET_ADD : CH_NATIVE_FAST_MAP_SET);
}

int ch_array_iterates_intrinsically(const ChVmState *vm, uint32_t arrOff) {
    ChArrayCell ac;
    memcpy(&ac, vm->cageBase + arrOff, sizeof(ac));
    return ch_interp_array_has_intrinsic_iter(vm, vm->cageBase, &ac) && ch_interp_array_iter_next_is_intrinsic(vm, vm->cageBase);
}

int ch_coll_iterates_intrinsically(const ChVmState *vm, uint64_t obj, uint32_t isSet) {
    return ch_interp_coll_has_intrinsic_iter(vm, vm->cageBase, obj, isSet) &&
        ch_interp_coll_iter_next_is_intrinsic(vm, vm->cageBase, isSet);
}

/* Writes the strings of `n` ASCII characters as SmallValues to `slots`. All of them are old-gen
 * strings, so the caller needs no write barrier. */
static inline void ch_interp_put_ascii_chars(const ChVmState *vm, uint8_t *slots, const uint8_t *s, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        const uint32_t sv = ch_as_ptr(vm->asciiCharStrings[s[i]]) | CH_STAG_STRING;
        memcpy(slots + (size_t)i * 4u, &sv, 4);
    }
}

static int ch_interp_split_ascii_chars(ChVmState *vm, const uint8_t *s, uint32_t n, uint64_t *out) {
    if (vm->asciiCharStrings == NULL || n > CH_ARRAY_DENSE_LIMIT) return 0;
    const uint32_t cap = n < 4u ? 4u : n;
    const uint32_t stSz = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t stOff = vm->nurseryPtr;
    const uint64_t end = (uint64_t)stOff + stSz + arrSz;
    if (end > vm->nurseryEnd) return 0;
    vm->nurseryPtr = (uint32_t)end;
    const uint32_t arrOff = stOff + stSz;
    const ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, 0u, 0u, cap }, n, 0u };
    memcpy(vm->cageBase + stOff, &sa, sizeof(sa));
    ch_interp_put_ascii_chars(vm, vm->cageBase + stOff + sizeof(sa), s, n);
    const ChArrayCell ac = { { CH_CELL_ARRAY, 0u, (uint16_t)CH_ELEM_PACKED_SV, n }, stOff, vm->arrayProto };
    memcpy(vm->cageBase + arrOff, &ac, sizeof(ac));
    *out = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* Interpreter-only String.prototype.split(sep) for an ASCII string receiver, an ASCII string
 * separator, and no limit (or an undefined one). It finds the same pieces as the Swift builtin (each
 * match starts the search again past the separator), and allocates the PACKED_SV result array and the
 * pieces as new ASCII inline strings in one nursery bump: storage, the array cell, then the pieces.
 * An empty separator gives the characters, which are shared strings.
 * Returns 0, with nothing allocated, for every other case: an undefined or non-string separator, a limit, a non-ASCII string, more than 4,096 pieces, a full nursery, or gcStress. */
static __attribute__((noinline)) int ch_interp_string_split(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0 || vm->arrayProto == 0 || argc < 1u) return 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *s, *sep;
    uint32_t sLen, sepLen;
    if (!ch_interp_ascii_bytes(cage, thisVal, &s, &sLen) || !ch_interp_ascii_bytes(cage, args[0], &sep, &sepLen)) return 0;
    if (sepLen == 0) return ch_interp_split_ascii_chars(vm, s, sLen, out);
    if (sLen > (1u << 24)) return 0;
    const uint8_t c0 = sep[0];
    uint32_t pStarts[64];
    uint32_t pLens[64];
    uint32_t n = 0, p = 0;
    uint64_t pieceBytes = 0;
    while (p + sepLen <= sLen) {
        const uint8_t *hit = (sepLen == 1u)
            ? (const uint8_t *)memchr(s + p, c0, (size_t)(sLen - p))
            : (const uint8_t *)ch_memmem(s + p, (size_t)(sLen - p), sep, (size_t)sepLen);
        if (hit == NULL) break;
        const uint32_t q = (uint32_t)(hit - s);
        const uint32_t segLen = q - p;
        if (n < 64u) {
            pStarts[n] = p;
            pLens[n] = segLen;
        }
        pieceBytes += ((uint64_t)sizeof(ChStringInlineCell) + segLen + 7u) & ~(uint64_t)7u;
        if (++n >= 4096u) return 0;
        p = q + sepLen;
    }
    const uint32_t tailLen = sLen - p;
    if (n < 64u) {
        pStarts[n] = p;
        pLens[n] = tailLen;
    }
    pieceBytes += ((uint64_t)sizeof(ChStringInlineCell) + tailLen + 7u) & ~(uint64_t)7u;
    n++;
    const uint32_t cap = n < 4u ? 4u : n;
    const uint32_t stSz = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t stOff = vm->nurseryPtr;
    const uint64_t end = (uint64_t)stOff + stSz + arrSz + pieceBytes;
    if (end > vm->nurseryEnd) return 0;
    vm->nurseryPtr = (uint32_t)end;
    const uint32_t arrOff = stOff + stSz;
    ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, 0u, 0, cap }, n, 0 };
    memcpy(cage + stOff, &sa, sizeof(sa));
    ChArrayCell ac = { { CH_CELL_ARRAY, 0u, (uint16_t)CH_ELEM_PACKED_SV, n }, stOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    uint32_t cell = arrOff + arrSz;
    if (n <= 64u) {
        for (uint32_t i = 0; i < n; i++) {
            const uint32_t len = pLens[i];
            ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, len }, 0, 0 };
            memcpy(cage + cell, &hdr, sizeof(hdr));
            if (len != 0) memcpy(cage + cell + sizeof(ChStringInlineCell), s + pStarts[i], len);
            const uint32_t sv = cell | CH_STAG_STRING;
            memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, &sv, 4);
            cell += (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
        }
    } else {
        uint32_t i = 0;
        p = 0;
        for (;;) {
            const uint8_t *hit = (p + sepLen <= sLen)
                ? ((sepLen == 1u)
                    ? (const uint8_t *)memchr(s + p, c0, (size_t)(sLen - p))
                    : (const uint8_t *)ch_memmem(s + p, (size_t)(sLen - p), sep, (size_t)sepLen))
                : NULL;
            const uint32_t pieceEnd = (hit != NULL) ? (uint32_t)(hit - s) : sLen;
            const uint32_t len = pieceEnd - p;
            ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, len }, 0, 0 };
            memcpy(cage + cell, &hdr, sizeof(hdr));
            if (len != 0) memcpy(cage + cell + sizeof(ChStringInlineCell), s + p, len);
            const uint32_t sv = cell | CH_STAG_STRING;
            memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, &sv, 4);
            i++;
            cell += (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
            if (hit == NULL) break;
            p = pieceEnd + sepLen;
        }
    }
    *out = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* ASCII fast path for String.prototype.slice, substring, and substr (`kind`). */
static inline uint32_t ch_resolve_rel_index(double d, uint32_t len) {
    if (isnan(d)) return 0u;
    if (isinf(d)) return d < 0.0 ? 0u : len;
    const double t = trunc(d);
    if (t < 0.0) {
        const double r = (double)len + t;
        return r <= 0.0 ? 0u : (uint32_t)r;
    }
    return t >= (double)len ? len : (uint32_t)t;
}

static __attribute__((noinline)) int ch_interp_string_slice_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    uint8_t *cage = vm->cageBase;
    const uint8_t *src;
    uint32_t len;
    if (!ch_interp_ascii_bytes(cage, thisVal, &src, &len)) {
        return ch_str_call_slice_non_ascii(vm, kind, thisVal, args, argc, out);
    }
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED && !ch_is_number(args[0])) return 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
    uint32_t s, e;
    if (kind == CH_NATIVE_FAST_STR_SUBSTR) {
        s = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) ? ch_resolve_rel_index(ch_u64_to_f64(args[0]), len) : 0u;
        e = len;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (isnan(d) || d <= 0.0) {
                e = s;
            } else if (d < (double)(len - s)) {
                e = s + (uint32_t)trunc(d);
            }
        }
    } else if (kind == CH_NATIVE_FAST_STR_SUBSTRING) {
        s = 0u;
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[0]);
            if (!isnan(d) && d > 0.0) {
                s = (d >= (double)len) ? len : (uint32_t)trunc(d);
            }
        }
        e = len;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (isnan(d) || d <= 0.0) {
                e = 0u;
            } else if (d < (double)len) {
                e = (uint32_t)trunc(d);
            }
        }
        if (s > e) {
            uint32_t tmp = s; s = e; e = tmp;
        }
    } else {
        s = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) ? ch_resolve_rel_index(ch_u64_to_f64(args[0]), len) : 0u;
        e = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) ? ch_resolve_rel_index(ch_u64_to_f64(args[1]), len) : len;
        if (s >= e) e = s;
    }
    const uint32_t sliceLen = e - s;
    if (sliceLen == len && s == 0u) {
        *out = thisVal;
        return 1;
    }
    if (sliceLen == 1u) {
        const uint8_t c = src[s];
        if (c < 128u && vm->asciiCharStrings != NULL) {
            const uint64_t cached = vm->asciiCharStrings[c];
            if (cached != 0) {
                *out = cached;
                return 1;
            }
        }
    }
    if (vm->gcStress != 0 || sliceLen > 4096u) return 0;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)sliceLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0, sliceLen }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    if (sliceLen != 0u) memcpy(cage + off + sizeof(ChStringInlineCell), src + s, sliceLen);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* Fast path for String.prototype.startsWith / endsWith / includes / indexOf (ASCII + non-ASCII WTF-8). */
static __attribute__((noinline)) int ch_interp_string_match_ascii(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc < 1u || !ch_is_string(thisVal) || !ch_is_string(args[0])) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    const uint32_t soff = ch_as_ptr(args[0]);
    if (off == 0 || soff == 0) return 0;
    ChCellHeader hdr, shdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    memcpy(&shdr, cage + soff, sizeof(shdr));
    if (((hdr.flags & shdr.flags) & CH_FLAG_ASCII) == 0) {
        return ch_str_call_match_non_ascii(vm, kind, thisVal, args, argc, out);
    }
    const uint8_t *bytes;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
        if (bytes == NULL && hdr.extra > 0) return 0;
    } else {
        return 0;
    }
    const uint8_t *sbytes;
    if (shdr.kind == CH_CELL_STRING_INLINE) {
        sbytes = cage + soff + sizeof(ChStringInlineCell);
    } else if (shdr.kind == CH_CELL_STRING_EXT) {
        memcpy(&sbytes, cage + soff + offsetof(ChStringExternalCell, ptr), sizeof(sbytes));
        if (sbytes == NULL && shdr.extra > 0) return 0;
    } else {
        return 0;
    }
    const uint32_t len = hdr.extra;
    const uint32_t slen = shdr.extra;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
    if (kind == CH_NATIVE_FAST_STR_ENDS_WITH) {
        uint32_t endPos = len;
        if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
            const double d = ch_u64_to_f64(args[1]);
            if (isnan(d) || d <= 0.0) {
                endPos = 0u;
            } else if (d < (double)len) {
                endPos = (uint32_t)trunc(d);
            }
        }
        if (slen > endPos) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        *out = (slen == 0u || memcmp(bytes + (endPos - slen), sbytes, slen) == 0) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    uint32_t pos = 0u;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        const double d = ch_u64_to_f64(args[1]);
        if (!isnan(d) && d > 0.0) {
            pos = (d >= (double)len) ? len : (uint32_t)trunc(d);
        }
    }
    if (kind == CH_NATIVE_FAST_STR_STARTS_WITH) {
        if (slen > len || pos > len - slen) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        *out = (slen == 0u || memcmp(bytes + pos, sbytes, slen) == 0) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    /* CH_NATIVE_FAST_STR_INCLUDES / CH_NATIVE_FAST_STR_INDEX_OF */
    const int isIndexOf = (kind == CH_NATIVE_FAST_STR_INDEX_OF);
    if (slen == 0u) {
        *out = isIndexOf ? ch_f64_to_u64_nonan((double)pos) : CH_ETAG_TRUE;
        return 1;
    }
    if (slen > len || pos > len - slen) {
        *out = isIndexOf ? ch_f64_to_u64_nonan(-1.0) : CH_ETAG_FALSE;
        return 1;
    }
    const uint8_t first = sbytes[0];
    const uint8_t *cur = bytes + pos;
    const uint8_t *end = bytes + (len - slen) + 1u;
    while (cur < end) {
        const uint8_t *found = (const uint8_t *)memchr(cur, first, (size_t)(end - cur));
        if (found == NULL) {
            *out = isIndexOf ? ch_f64_to_u64_nonan(-1.0) : CH_ETAG_FALSE;
            return 1;
        }
        if (slen == 1u || memcmp(found + 1u, sbytes + 1u, slen - 1u) == 0) {
            *out = isIndexOf ? ch_f64_to_u64_nonan((double)(found - bytes)) : CH_ETAG_TRUE;
            return 1;
        }
        cur = found + 1u;
    }
    *out = isIndexOf ? ch_f64_to_u64_nonan(-1.0) : CH_ETAG_FALSE;
    return 1;
}

static inline uint32_t ch_u32_dec_len(uint32_t u) {
    if (u < 10u) return 1u;
    if (u < 100u) return 2u;
    if (u < 1000u) return 3u;
    if (u < 10000u) return 4u;
    if (u < 100000u) return 5u;
    if (u < 1000000u) return 6u;
    if (u < 10000000u) return 7u;
    if (u < 100000000u) return 8u;
    if (u < 1000000000u) return 9u;
    return 10u;
}

static inline uint32_t ch_write_i32_dec(uint8_t *dst, int32_t v) {
    uint32_t pos = 0u;
    uint32_t u;
    if (v < 0) {
        dst[pos++] = '-';
        u = (uint32_t)(-(int64_t)v);
    } else {
        u = (uint32_t)v;
    }
    const uint32_t digits = ch_u32_dec_len(u);
    uint32_t end = pos + digits;
    uint32_t cur = end;
    do {
        dst[--cur] = (uint8_t)('0' + (u % 10u));
        u /= 10u;
    } while (u != 0u);
    return end;
}

static inline int ch_alloc_empty_ascii_str(ChVmState *vm, uint8_t *cage, uint64_t *out) {
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0, 0u }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* Fast Array.prototype.join(sep) on a dense, prop-free Array with no holes (ASCII and well-formed UTF-8).
 * Validates separator before checking len == 0 so throwing separators always fall back to Swift.
 * Single nursery allocation with zero Swift ARC traffic. */
static __attribute__((noinline)) int ch_interp_array_join_ascii(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *sep = (const uint8_t *)",";
    uint32_t sepLen = 1u;
    uint8_t sepFlags = CH_FLAG_ASCII;
    if (argc > 0u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_interp_str_bytes(cage, args[0], &sep, &sepLen, &sepFlags)) return 0;
        if ((sepFlags & CH_FLAG_ASCII) == 0u && !ch_str_is_well_formed(sep, sepLen)) return 0;
    }
    const uint32_t arrOff = ch_as_ptr(thisVal);
    if (arrOff == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 ||
        !ch_interp_dense(cage, &ac, &src)) {
        return 0;
    }
    if (src.len == 0u) {
        return ch_alloc_empty_ascii_str(vm, cage, out);
    }
    if (!src.isDouble && src.len == 1u) {
        uint32_t sv;
        memcpy(&sv, src.el, 4);
        if (sv == CH_SV_EMPTY) return 0;
        if ((sv & CH_STAG_MASK) == CH_STAG_STRING) {
            const uint32_t sOff = sv & ~7u;
            if (sOff == 0) return 0;
            *out = CH_PTAG_STRING | (uint64_t)sOff;
            return 1;
        }
        if (sv == CH_SV_UNDEFINED || sv == CH_SV_NULL) {
            return ch_alloc_empty_ascii_str(vm, cage, out);
        }
    }

    uint64_t totalBytes = (src.len > 1u) ? (uint64_t)(src.len - 1u) * (uint64_t)sepLen : 0u;
    if (totalBytes > 262144u) return 0;
    uint8_t allAscii = (src.len > 1u) ? (sepFlags & CH_FLAG_ASCII) : CH_FLAG_ASCII;

    if (!src.isDouble) {
        for (uint32_t i = 0u; i < src.len; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            const uint32_t tag = sv & CH_STAG_MASK;
            if (tag == CH_STAG_STRING) {
                const uint32_t sOff = sv & ~7u;
                if (sOff == 0) return 0;
                ChCellHeader sh;
                memcpy(&sh, cage + sOff, sizeof(sh));
                const uint8_t *p = NULL;
                if (sh.kind == CH_CELL_STRING_INLINE) {
                    p = cage + sOff + sizeof(ChStringInlineCell);
                } else if (sh.kind == CH_CELL_STRING_EXT) {
                    if (sh.extra != 0u) {
                        memcpy(&p, cage + sOff + offsetof(ChStringExternalCell, ptr), sizeof(p));
                        if (p == NULL) return 0;
                    }
                } else {
                    return 0;
                }
                if ((sh.flags & CH_FLAG_ASCII) == 0u) {
                    /* Bail out on lone surrogates so adjacent surrogate pairs merge in Swift. */
                    if (sh.extra >= 3u &&
                        ((p[0] == 0xEDu && (p[1] & 0xF0u) == 0xB0u) ||
                         (p[sh.extra - 3u] == 0xEDu && (p[sh.extra - 2u] & 0xF0u) == 0xA0u))) {
                        return 0;
                    }
                    allAscii = 0u;
                }
                totalBytes += sh.extra;
            } else if (tag == CH_STAG_SMI) {
                const int32_t v = (sv & 0x80000000u)
                    ? (int32_t)((sv >> 3) | 0xE0000000u)
                    : (int32_t)(sv >> 3);
                const uint32_t u = (v < 0) ? (uint32_t)(-(int64_t)v) : (uint32_t)v;
                totalBytes += ch_u32_dec_len(u) + (v < 0 ? 1u : 0u);
            } else if (sv == CH_SV_UNDEFINED || sv == CH_SV_NULL) {
                /* empty contribution */
            } else if (sv == CH_SV_TRUE) {
                totalBytes += 4u;
            } else if (sv == CH_SV_FALSE) {
                totalBytes += 5u;
            } else {
                return 0;
            }
            if (totalBytes > 262144u) return 0;
        }
    } else {
        for (uint32_t i = 0u; i < src.len; i++) {
            double d;
            memcpy(&d, src.el + (size_t)i * 8u, 8);
            if (!(d >= -2147483648.0 && d <= 2147483647.0)) return 0;
            const int32_t v = (int32_t)d;
            if ((double)v != d) return 0;
            const uint32_t u = (v < 0) ? (uint32_t)(-(int64_t)v) : (uint32_t)v;
            totalBytes += ch_u32_dec_len(u) + (v < 0 ? 1u : 0u);
            if (totalBytes > 262144u) return 0;
        }
    }

    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalBytes) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | allAscii), 0, (uint32_t)totalBytes }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    uint8_t *dst = cage + off + sizeof(ChStringInlineCell);
    uint32_t pos = 0u;

    if (!src.isDouble) {
        for (uint32_t i = 0u; i < src.len; i++) {
            if (i > 0u && sepLen > 0u) {
                ch_copy_small_bytes(dst + pos, sep, sepLen);
                pos += sepLen;
            }
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            const uint32_t tag = sv & CH_STAG_MASK;
            if (tag == CH_STAG_STRING) {
                const uint32_t sOff = sv & ~7u;
                ChCellHeader sh;
                memcpy(&sh, cage + sOff, sizeof(sh));
                if (sh.extra > 0u) {
                    const uint8_t *p;
                    if (sh.kind == CH_CELL_STRING_INLINE) {
                        p = cage + sOff + sizeof(ChStringInlineCell);
                    } else {
                        memcpy(&p, cage + sOff + offsetof(ChStringExternalCell, ptr), sizeof(p));
                    }
                    ch_copy_small_bytes(dst + pos, p, sh.extra);
                    pos += sh.extra;
                }
            } else if (tag == CH_STAG_SMI) {
                const int32_t v = (sv & 0x80000000u)
                    ? (int32_t)((sv >> 3) | 0xE0000000u)
                    : (int32_t)(sv >> 3);
                pos += ch_write_i32_dec(dst + pos, v);
            } else if (sv == CH_SV_TRUE) {
                memcpy(dst + pos, "true", 4u);
                pos += 4u;
            } else if (sv == CH_SV_FALSE) {
                memcpy(dst + pos, "false", 5u);
                pos += 5u;
            }
        }
    } else {
        for (uint32_t i = 0u; i < src.len; i++) {
            if (i > 0u && sepLen > 0u) {
                memcpy(dst + pos, sep, sepLen);
                pos += sepLen;
            }
            double d;
            memcpy(&d, src.el + (size_t)i * 8u, 8);
            pos += ch_write_i32_dec(dst + pos, (int32_t)d);
        }
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* ch_interp_array_iter_step for the for-of loops of AOT code (ch_aot_array_iter_step). It makes no GC. */
CH_PRESERVE_MOST int chamois_iter_step(ChVmState *vm, uint64_t helper, uint64_t iterVal, uint64_t next, uint64_t *outVal) {
    const uint64_t args[3] = { helper, iterVal, next };
    uint8_t *const cage = vm->cageBase;
    const uint32_t nextKind = ch_interp_iter_step_kind(vm, cage, args);
    if (nextKind == CH_NATIVE_FAST_MAP_ITER_NEXT || nextKind == CH_NATIVE_FAST_SET_ITER_NEXT) {
        const uint32_t isSet = nextKind == CH_NATIVE_FAST_SET_ITER_NEXT;
        int r = ch_interp_coll_values_step(vm, cage, iterVal, isSet, outVal);
        if (r < 0 && !isSet) r = ch_interp_for_of_map_entries(vm, cage, iterVal, outVal);
        if (r >= 0) return r;
    }
    return ch_interp_array_iter_step(vm, helper, iterVal, next, outVal);
}

/* chamois_for_of_next for the steps that are not frequent: a separate function, so that the others save no
 * registers. */
static __attribute__((noinline)) CH_PRESERVE_MOST uint64_t ch_for_of_next_general(ChVmState *vm, uint64_t iterVal) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    uint32_t shape;
    memcpy(&shape, vm->cageBase + ch_as_ptr(iterVal) + offsetof(ChCellHeader, extra), 4);
    uint64_t v = CH_ETAG_UNDEFINED;
    int r = -1;
    if (shape == vm->arrayIterShape) {
        r = ch_interp_array_iter_step_kind(vm, iterVal, &v, 1);
    } else if (shape == vm->mapIterShape || shape == vm->setIterShape) {
        r = ch_interp_coll_iter_step_raw(vm, iterVal, shape == vm->setIterShape, &v);
    } else if (shape == vm->stringIterShape) {
        r = ch_interp_string_iter_step_raw(vm, iterVal, &v);
    }
    return r == 0 ? v : r > 0 ? CH_FOR_OF_DONE : CH_FOR_OF_STOP;
}

/* The next step of a for-of loop in AOT code, after a step that gave the state `how` (ch_aot_for_of_state): the
 * value, CH_FOR_OF_DONE, or CH_FOR_OF_STOP with nothing changed. It makes no GC. */
CH_PRESERVE_MOST uint64_t chamois_for_of_next(ChVmState *vm, uint64_t iterVal, uint64_t how) {
    if (__builtin_expect(vm->hasFuelLimit != 0, 0)) return CH_FOR_OF_STOP;
    uint64_t v;
    int r = -1;
    if (how == CH_FOR_OF_COLL_KEYS || how == CH_FOR_OF_COLL_VALUES) {
        r = ch_interp_for_of_coll(vm, vm->cageBase, iterVal, how, &v);
        if (__builtin_expect(r == 0, 1)) return v;
    }
    return r > 0 ? CH_FOR_OF_DONE : ch_for_of_next_general(vm, iterVal);
}

CH_PRESERVE_MOST int chamois_array_join_ascii(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    return ch_interp_array_join_ascii(vm, thisVal, args, argc, out);
}

/* Atomic multi-argument Array.prototype.push(a0, a1, ...) on a pristine dense Array.
 * Verifies exact nursery space before any mutation so bailout leaves the heap untouched. */
static __attribute__((noinline)) int ch_interp_array_push_multi(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (argc == 1u) {
        return ch_try_array_append_fast(vm, vm->cageBase, thisVal, args[0], out);
    }
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = ch_as_ptr(thisVal);
    if (arrOff == 0 || vm->arrayProto == 0 || vm->objectProto == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        ac.proto != vm->arrayProto ||
        ac.storage == 0 ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0) {
        return 0;
    }
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    if (ap.header.extra != vm->safeArrayProtoShape ||
        ap.proto != vm->objectProto ||
        op.header.extra != vm->safeObjectProtoShape ||
        op.proto != 0) {
        return 0;
    }
    const uint32_t len = ac.header.extra;
    if (argc == 0u) {
        *out = ch_f64_to_u64((double)len);
        return 1;
    }
    if (argc > 32768u || len >= CH_ARRAY_DENSE_LIMIT - 32768u) return 0;
    const uint32_t newLen = len + argc;

    if (ac.header.aux == CH_ELEM_PACKED_SV) {
        ChSmallValueArrayCell st;
        memcpy(&st, cage + ac.storage, sizeof(st));
        if (st.len != len) return 0;
        uint32_t boxCount = 0u;
        for (uint32_t i = 0u; i < argc; i++) {
            uint32_t dummySv;
            if (!ch_try_pack_sv_noalloc(args[i], &dummySv)) {
                if (!ch_is_number(args[i])) return 0;
                boxCount++;
            }
        }
        if (boxCount > 0u &&
            (ac.header.flags & CH_FLAG_ARRAY_NO_DOUBLE_PROMO) == 0 &&
            (len == 0u || len >= 8u)) {
            return 0;
        }
        uint32_t stOff = ac.storage;
        const int needGrow = newLen > st.header.extra;
        uint32_t newCap = st.header.extra;
        uint32_t growBytes = 0u;
        if (needGrow) {
            if (newCap == 0u) newCap = 4u;
            while (newCap < newLen) newCap *= 2u;
            if (newCap > 131072u) return 0;
            growBytes = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)newCap * 4u) + 7u) & ~(size_t)7u);
        }
        const uint64_t totalBytes = (uint64_t)growBytes + (uint64_t)boxCount * (uint64_t)sizeof(ChBoxedDoubleCell);
        if ((uint64_t)vm->nurseryPtr + totalBytes > (uint64_t)vm->nurseryEnd) return 0;
        if (needGrow) {
            const uint32_t newOff = vm->nurseryPtr;
            vm->nurseryPtr = newOff + growBytes;
            ChSmallValueArrayCell nst = { { CH_CELL_SV_ARRAY, 0u, 0, newCap }, newLen, 0 };
            memcpy(cage + newOff, &nst, sizeof(nst));
            if (len > 0u) {
                memcpy(cage + newOff + sizeof(ChSmallValueArrayCell),
                       cage + stOff + sizeof(ChSmallValueArrayCell),
                       (size_t)len * 4u);
            }
            stOff = newOff;
            memcpy(cage + arrOff + offsetof(ChArrayCell, storage), &newOff, 4u);
            ch_check_write_barrier(vm, arrOff, newOff | CH_STAG_OBJECT);
        } else {
            memcpy(cage + stOff + offsetof(ChSmallValueArrayCell, len), &newLen, 4u);
        }
        uint8_t *dst = cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u;
        for (uint32_t i = 0u; i < argc; i++) {
            uint32_t sv = 0u;
            if (!ch_try_pack_sv_noalloc(args[i], &sv)) {
                const uint32_t boff = vm->nurseryPtr;
                vm->nurseryPtr = boff + (uint32_t)sizeof(ChBoxedDoubleCell);
                ChBoxedDoubleCell bc = { { CH_CELL_BOXED_DOUBLE, 0u, 0, 0 }, ch_u64_to_f64(args[i]) };
                memcpy(cage + boff, &bc, sizeof(bc));
                sv = boff | CH_STAG_BOXED_DOUBLE;
            }
            memcpy(dst + (size_t)i * 4u, &sv, 4u);
            if (!needGrow) {
                ch_check_write_barrier(vm, stOff, sv);
            }
        }
        memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
        *out = ch_f64_to_u64((double)newLen);
        return 1;
    }

    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        for (uint32_t i = 0u; i < argc; i++) {
            if (!ch_is_number(args[i])) return 0;
        }
        ChDoubleArrayCell st;
        memcpy(&st, cage + ac.storage, sizeof(st));
        if (st.len != len) return 0;
        uint32_t stOff = ac.storage;
        const int needGrow = newLen > st.header.extra;
        if (needGrow) {
            uint32_t newCap = st.header.extra;
            if (newCap == 0u) newCap = 4u;
            while (newCap < newLen) newCap *= 2u;
            if (newCap > 131072u) return 0;
            const uint32_t growBytes = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)newCap * 8u) + 7u) & ~(size_t)7u);
            if ((uint64_t)vm->nurseryPtr + (uint64_t)growBytes > (uint64_t)vm->nurseryEnd) return 0;
            const uint32_t newOff = vm->nurseryPtr;
            vm->nurseryPtr = newOff + growBytes;
            ChDoubleArrayCell nst = { { CH_CELL_DOUBLE_ARRAY, 0u, 0, newCap }, newLen, 0 };
            memcpy(cage + newOff, &nst, sizeof(nst));
            if (len > 0u) {
                memcpy(cage + newOff + sizeof(ChDoubleArrayCell),
                       cage + stOff + sizeof(ChDoubleArrayCell),
                       (size_t)len * 8u);
            }
            stOff = newOff;
            memcpy(cage + arrOff + offsetof(ChArrayCell, storage), &newOff, 4u);
            ch_check_write_barrier(vm, arrOff, newOff | CH_STAG_OBJECT);
        } else {
            memcpy(cage + stOff + offsetof(ChDoubleArrayCell, len), &newLen, 4u);
        }
        uint8_t *dst = cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)len * 8u;
        for (uint32_t i = 0u; i < argc; i++) {
            const double dv = ch_u64_to_f64(args[i]);
            memcpy(dst + (size_t)i * 8u, &dv, 8u);
        }
        memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &newLen, 4u);
        *out = ch_f64_to_u64((double)newLen);
        return 1;
    }
    return 0;
}

static __attribute__((noinline)) const ChRegExpFastEntry *ch_regexp_fast_lookup_idx(
    const ChVmState *vm,
    uint32_t patOff,
    uint32_t flgOff,
    uint32_t *outIdx
) {
    if (vm->regExpFastCache == NULL || vm->regExpCacheEpoch != vm->majorGCs) return NULL;
    ChCellHeader patHdr;
    memcpy(&patHdr, vm->cageBase + patOff, sizeof(patHdr));
    if ((patHdr.flags & CH_FLAG_OLD_GEN) == 0u) return NULL;
    if (flgOff != 0) {
        ChCellHeader flgHdr;
        memcpy(&flgHdr, vm->cageBase + flgOff, sizeof(flgHdr));
        if ((flgHdr.flags & CH_FLAG_OLD_GEN) == 0u) return NULL;
    }
    const uint32_t base = (((patOff * 2654435761u) ^ (flgOff * 2246822519u)) >> 20) & (CH_REGEXP_FAST_CACHE_MASK & ~1u);
    const ChRegExpFastEntry *e0 = &vm->regExpFastCache[base];
    if (e0->patOff == patOff && e0->flgOff == flgOff && e0->nativeRegex != NULL) {
        if (outIdx) *outIdx = base;
        return e0;
    }
    const ChRegExpFastEntry *e1 = &vm->regExpFastCache[base | 1u];
    if (e1->patOff == patOff && e1->flgOff == flgOff && e1->nativeRegex != NULL) {
        if (outIdx) *outIdx = base | 1u;
        return e1;
    }
    return NULL;
}

static inline const ChRegExpFastEntry *ch_regexp_fast_lookup(
    const ChVmState *vm,
    uint32_t patOff,
    uint32_t flgOff
) {
    return ch_regexp_fast_lookup_idx(vm, patOff, flgOff, NULL);
}

static __attribute__((always_inline)) inline const ChRegExpFastEntry *ch_regexp_fast_lookup_rx(
    ChVmState *vm,
    uint32_t rxOff,
    const uint32_t rxSlots[4],
    uint32_t patOff,
    uint32_t flgOff
) {
    if (vm->regExpFastCache == NULL || vm->regExpCacheEpoch != vm->majorGCs) return NULL;
    const uint32_t hint = rxSlots[3];
    if (__builtin_expect((hint & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
        const uint32_t idx = hint >> 3;
        if (__builtin_expect(idx < CH_REGEXP_FAST_CACHE_SIZE, 1)) {
            const ChRegExpFastEntry *e = &vm->regExpFastCache[idx];
            if (__builtin_expect(e->patOff == patOff && e->flgOff == flgOff && e->nativeRegex != NULL, 1)) {
                return e;
            }
        }
    }
    uint32_t hitIdx = 0u;
    const ChRegExpFastEntry *e = ch_regexp_fast_lookup_idx(vm, patOff, flgOff, &hitIdx);
    if (e != NULL) {
        const uint32_t newHint = (hitIdx << 3) | CH_STAG_SMI;
        memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 12u, &newHint, 4);
    }
    return e;
}

/* Interpreter-only String.prototype.trim() on an ASCII string: returns the receiver unchanged when
 * neither end has ASCII whitespace (0x09..0x0D, 0x20), else bump-allocates a trimmed ASCII string
 * in the nursery. Non-ASCII strings fall back to Swift for full Unicode whitespace semantics. */
/* Reads WTF-8 bytes and flags for any inline or external string cell. */
static inline int ch_interp_any_str_bytes(const uint8_t *cage, uint64_t val, const uint8_t **outPtr, uint32_t *outLen, uint8_t *outFlags) {
    if (!ch_is_string(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *outPtr = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        if (ext.ptr == NULL) return 0;
        *outPtr = ext.ptr;
    } else {
        return 0;
    }
    *outLen = hdr.extra;
    if (outFlags != NULL) *outFlags = hdr.flags;
    return 1;
}

#if CH_HAVE_TAIL_DISPATCH
static inline int ch_interp_prim_or_str_to_number(const uint8_t *cage, uint64_t v, double *out) {
    if (ch_try_prim_to_number(v, out)) return 1;
    const uint8_t *p;
    uint32_t len;
    if (ch_interp_any_str_bytes(cage, v, &p, &len, NULL)) {
        *out = ch_str_to_number(p, (size_t)len);
        return 1;
    }
    return 0;
}
#endif

/* mode: 1 = trimStart, 2 = trimEnd, 3 = trim (both). Handles ASCII and Unicode whitespace in C. */
static __attribute__((noinline)) int ch_interp_string_trim_ascii(ChVmState *vm, uint64_t thisVal, uint32_t mode, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *src;
    uint32_t len;
    uint8_t srcFlags = 0u;
    if (!ch_interp_any_str_bytes(cage, thisVal, &src, &len, &srcFlags)) return 0;
    size_t start = 0u, end = len;
    if ((srcFlags & CH_FLAG_ASCII) != 0u) {
        if ((mode & 1u) != 0u) {
            while (start < end) {
                const uint8_t c = src[start];
                if (c != ' ' && (c < 0x09u || c > 0x0Du)) break;
                start++;
            }
        }
        if ((mode & 2u) != 0u) {
            while (end > start) {
                const uint8_t c = src[end - 1u];
                if (c != ' ' && (c < 0x09u || c > 0x0Du)) break;
                end--;
            }
        }
    } else {
        ch_str_trim_bounds(src, (size_t)len, (mode & 1u) != 0u, (mode & 2u) != 0u, &start, &end);
    }
    if (start == 0u && end == (size_t)len) {
        *out = thisVal;
        return 1;
    }
    const uint32_t n = (uint32_t)(end - start);
    if (n == 0u) {
        if (vm->regExpEmptyStrOff != 0u) {
            *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
            return 1;
        }
        return ch_alloc_empty_ascii_str(vm, cage, out);
    }
    uint8_t isAscii = (srcFlags & CH_FLAG_ASCII) != 0u ? CH_FLAG_ASCII : 0u;
    if (isAscii == 0u) {
        uint8_t acc = 0u;
        for (uint32_t i = 0u; i < n; i++) acc |= src[start + i];
        if ((acc & 0x80u) == 0u) isAscii = CH_FLAG_ASCII;
    }
    if (isAscii != 0u && n == 1u && vm->asciiCharStrings != NULL && vm->asciiCharStrings[src[start]] != 0u) {
        *out = vm->asciiCharStrings[src[start]];
        return 1;
    }
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)n) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | isAscii), 0, n }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    memcpy(cage + off + sizeof(ChStringInlineCell), src + start, (size_t)n);
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

/* Single-allocation multi-segment ASCII template literal concatenation (__ch_tpl_concat).
 * Handles ASCII inline/external strings, exact safe integers, booleans, null, and undefined
 * in a single nursery bump with zero intermediate string allocations. */
static __attribute__((noinline)) int ch_interp_tpl_concat(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (__builtin_expect(vm->gcStress != 0 || argc > 32u, 0)) return 0;
    uint8_t *cage = vm->cageBase;
    if (argc == 0u) {
        if (vm->regExpEmptyStrOff != 0u) {
            *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
            return 1;
        }
        return ch_alloc_empty_ascii_str(vm, cage, out);
    }
    const uint8_t *ptrs[32];
    uint32_t lens[32];
    uint8_t numBuf[32 * 36];
    uint32_t numOff = 0u;
    uint32_t totalLen = 0u;
    for (uint32_t i = 0; i < argc; i++) {
        const uint64_t v = args[i];
        if (ch_is_string(v)) {
            const uint32_t soff = ch_as_ptr(v);
            if (__builtin_expect(soff == 0u, 0)) return 0;
            ChCellHeader sh;
            memcpy(&sh, cage + soff, sizeof(sh));
            if (__builtin_expect((sh.flags & CH_FLAG_ASCII) == 0u, 0)) return 0;
            if (__builtin_expect(sh.kind == CH_CELL_STRING_INLINE, 1)) {
                ptrs[i] = cage + soff + sizeof(ChStringInlineCell);
            } else if (sh.kind == CH_CELL_STRING_EXT) {
                ChStringExternalCell ec;
                memcpy(&ec, cage + soff, sizeof(ec));
                if (ec.ptr == NULL) return 0;
                ptrs[i] = ec.ptr;
            } else {
                return 0;
            }
            lens[i] = sh.extra;
        } else if (ch_is_number(v)) {
            const double d = ch_u64_to_f64(v);
            if (__builtin_expect(d > -9007199254740992.0 && d < 9007199254740992.0, 1)) {
                const int64_t iv = (int64_t)d;
                if ((double)iv == d) {
                    uint8_t *endp = numBuf + numOff + 36u;
                    uint8_t *p = endp;
                    uint64_t u = iv < 0 ? (uint64_t)0 - (uint64_t)iv : (uint64_t)iv;
                    if (u < 10u) {
                        *--p = (uint8_t)('0' + u);
                    } else {
                        do {
                            *--p = (uint8_t)('0' + (u % 10u));
                            u /= 10u;
                        } while (u != 0u);
                    }
                    if (iv < 0) *--p = '-';
                    ptrs[i] = p;
                    lens[i] = (uint32_t)(endp - p);
                    numOff += 36u;
                    goto tpl_have_part;
                }
            }
            ptrs[i] = numBuf + numOff;
            lens[i] = chamois_ecma_number_to_ascii(d, numBuf + numOff);
            numOff += 36u;
        tpl_have_part:;
        } else if (v == CH_ETAG_TRUE) {
            ptrs[i] = (const uint8_t *)"true";
            lens[i] = 4u;
        } else if (v == CH_ETAG_FALSE) {
            ptrs[i] = (const uint8_t *)"false";
            lens[i] = 5u;
        } else if (v == CH_ETAG_NULL) {
            ptrs[i] = (const uint8_t *)"null";
            lens[i] = 4u;
        } else if (v == CH_ETAG_UNDEFINED) {
            ptrs[i] = (const uint8_t *)"undefined";
            lens[i] = 9u;
        } else {
            return 0;
        }
        totalLen += lens[i];
        if (__builtin_expect(totalLen > 512u, 0)) return 0;
    }
    if (totalLen == 0u) {
        if (vm->regExpEmptyStrOff != 0u) {
            *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
            return 1;
        }
        return ch_alloc_empty_ascii_str(vm, cage, out);
    }
    if (totalLen == 1u && vm->asciiCharStrings != NULL) {
        for (uint32_t i = 0; i < argc; i++) {
            if (lens[i] == 1u) {
                const uint64_t cached = vm->asciiCharStrings[ptrs[i][0]];
                if (cached != 0u) {
                    *out = cached;
                    return 1;
                }
                break;
            }
        }
    }
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (__builtin_expect(off + sz > vm->nurseryEnd || off + sz < off, 0)) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, totalLen }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    uint8_t *dst = cage + off + sizeof(ChStringInlineCell);
    for (uint32_t i = 0; i < argc; i++) {
        const uint32_t n = lens[i];
        if (n != 0u) {
            memcpy(dst, ptrs[i], (size_t)n);
            dst += n;
        }
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

static __attribute__((noinline)) int ch_interp_string_repeat(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (vm->gcStress != 0) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *src;
    uint32_t len;
    if (!ch_interp_ascii_bytes(cage, thisVal, &src, &len)) {
        return ch_str_call_repeat_non_ascii(vm, thisVal, args, argc, out);
    }
    uint32_t count = 0u;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d != d) {
            count = 0u;
        } else {
            if (d < 0.0 || !isfinite(d) || d > 4096.0) return 0;
            count = (uint32_t)trunc(d);
        }
    }
    if (count == 0u || len == 0u) {
        if (vm->regExpEmptyStrOff != 0u) {
            *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
            return 1;
        }
        return ch_alloc_empty_ascii_str(vm, cage, out);
    }
    if (count == 1u) {
        *out = thisVal;
        return 1;
    }
    const uint64_t total64 = (uint64_t)len * (uint64_t)count;
    if (total64 > 4096u) return 0;
    const uint32_t totalLen = (uint32_t)total64;
    const uint32_t sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)totalLen) + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0, totalLen }, 0, 0 };
    memcpy(cage + off, &hdr, sizeof(hdr));
    uint8_t *dst = cage + off + sizeof(ChStringInlineCell);
    if (len == 1u) {
        memset(dst, src[0], (size_t)totalLen);
    } else {
        memcpy(dst, src, (size_t)len);
        uint32_t filled = len;
        while (filled < totalLen) {
            const uint32_t chunk = (totalLen - filled < filled) ? (totalLen - filled) : filled;
            memcpy(dst + filled, dst, (size_t)chunk);
            filled += chunk;
        }
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

static __attribute__((noinline)) int ch_interp_string_last_index_of(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc < 1u) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint8_t *src, *needle;
    uint32_t len, nlen;
    if (!ch_interp_ascii_bytes(cage, thisVal, &src, &len) ||
        !ch_interp_ascii_bytes(cage, args[0], &needle, &nlen)) {
        return ch_str_call_match_non_ascii(vm, CH_NATIVE_FAST_STR_LAST_INDEX_OF, thisVal, args, argc, out);
    }
    uint32_t maxPos = len;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        const double pd = ch_u64_to_f64(args[1]);
        if (pd == pd) { /* NaN keeps maxPos = len per spec */
            if (pd < 0.0) {
                maxPos = 0u;
            } else if (pd < (double)len) {
                maxPos = (uint32_t)trunc(pd);
            }
        }
    }
    if (nlen == 0u) {
        *out = ch_f64_to_u64_nonan((double)maxPos);
        return 1;
    }
    if (nlen > len) {
        *out = ch_f64_to_u64_nonan(-1.0);
        return 1;
    }
    const uint32_t start = (maxPos <= len - nlen) ? maxPos : (len - nlen);
    const uint8_t b0 = needle[0];
    for (int64_t i = (int64_t)start; i >= 0; i--) {
        if (src[i] == b0 && (nlen == 1u || memcmp(src + i, needle, (size_t)nlen) == 0)) {
            *out = ch_f64_to_u64_nonan((double)i);
            return 1;
        }
    }
    *out = ch_f64_to_u64_nonan(-1.0);
    return 1;
}

static __attribute__((noinline)) int ch_interp_string_at(const ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const uint8_t *cage = vm->cageBase;
    const uint8_t *src;
    uint32_t len;
    if (!ch_interp_ascii_bytes(cage, thisVal, &src, &len)) return 0;
    int64_t rel = 0;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d == d) {
            if (!isfinite(d) || d >= (double)len || d < -(double)len - 1.0) {
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            rel = (int64_t)trunc(d);
        }
    }
    const int64_t k = rel >= 0 ? rel : (int64_t)len + rel;
    if (k < 0 || k >= (int64_t)len) {
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    const uint8_t c = src[k];
    if (vm->asciiCharStrings != NULL && vm->asciiCharStrings[c] != 0u) {
        *out = vm->asciiCharStrings[c];
        return 1;
    }
    return 0;
}

static __attribute__((noinline)) int ch_interp_array_at(const ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (!ch_is_object(thisVal)) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u) return 0;
    const uint32_t len = ac.header.extra;
    int64_t rel = 0;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d == d) {
            if (!isfinite(d) || d >= (double)len || d < -(double)len - 1.0) {
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            rel = (int64_t)trunc(d);
        }
    }
    const int64_t k = rel >= 0 ? rel : (int64_t)len + rel;
    if (k < 0 || k >= (int64_t)len) {
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    if (ac.storage == 0u) return 0;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if ((uint32_t)k >= dlen) return 0;
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)k * 8u, 8);
        *out = ch_f64_to_u64(d);
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if ((uint32_t)k >= slen) return 0;
    uint32_t sv;
    memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)k * 4u, 4);
    if (sv == CH_SV_EMPTY) return 0;
    *out = ch_unpack_sv(cage, sv);
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_reverse(const ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    if (!ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u) {
        return 0;
    }
    const uint32_t len = ac.header.extra;
    if (len <= 1u) {
        *out = thisVal;
        return 1;
    }
    if (ac.storage == 0u) return 0;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (dlen != len) return 0;
        uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
        uint32_t lo = 0u, hi = len - 1u;
        while (lo < hi) {
            uint64_t a, b;
            memcpy(&a, el + (size_t)lo * 8u, 8);
            memcpy(&b, el + (size_t)hi * 8u, 8);
            memcpy(el + (size_t)lo * 8u, &b, 8);
            memcpy(el + (size_t)hi * 8u, &a, 8);
            lo++;
            hi--;
        }
        *out = thisVal;
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (slen != len) return 0;
    uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    if (!ch_interp_svs_packed(el, 0u, len)) return 0;
    uint32_t lo = 0u, hi = len - 1u;
    while (lo < hi) {
        uint32_t a, b;
        memcpy(&a, el + (size_t)lo * 4u, 4);
        memcpy(&b, el + (size_t)hi * 4u, 4);
        memcpy(el + (size_t)lo * 4u, &b, 4);
        memcpy(el + (size_t)hi * 4u, &a, 4);
        lo++;
        hi--;
    }
    *out = thisVal;
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_last_index_of(const ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (!ch_is_object(thisVal)) return 0;
    const uint64_t search = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
    const int searchIsNum = ch_is_number(search);
    const int searchIsStr = ch_is_string(search);
    if (!searchIsNum && !searchIsStr && !ch_is_object(search) && !ch_is_closure(search) &&
        search != CH_ETAG_UNDEFINED && search != CH_ETAG_NULL &&
        search != CH_ETAG_TRUE && search != CH_ETAG_FALSE) {
        return 0;
    }
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u) return 0;
    const uint32_t len = ac.header.extra;
    if (len == 0u) {
        *out = ch_f64_to_u64_nonan(-1.0);
        return 1;
    }
    int64_t start = (int64_t)len - 1;
    if (argc >= 2u) {
        if (args[1] == CH_ETAG_UNDEFINED) {
            start = 0;
        } else if (ch_is_number(args[1])) {
            const double d = ch_u64_to_f64(args[1]);
            if (d != d) {
                start = 0;
            } else if (d >= 0.0) {
                start = (d >= (double)(len - 1u)) ? (int64_t)(len - 1u) : (int64_t)trunc(d);
            } else {
                if (d < -(double)len) {
                    *out = ch_f64_to_u64_nonan(-1.0);
                    return 1;
                }
                start = (int64_t)len + (int64_t)trunc(d);
            }
        } else {
            return 0;
        }
    }
    if (start < 0) {
        *out = ch_f64_to_u64_nonan(-1.0);
        return 1;
    }
    if (ac.storage == 0u) return 0;
    const double sd = searchIsNum ? ch_u64_to_f64(search) : 0.0;
    int64_t found = -1;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (dlen < len) return 0;
        if (searchIsNum && sd == sd) {
            const uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
            for (int64_t i = start; i >= 0; i--) {
                double d;
                memcpy(&d, el + (size_t)i * 8u, 8);
                if (d == sd) { found = i; break; }
            }
        }
    } else {
        uint32_t slen;
        memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
        if (slen < len) return 0;
        const uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
        for (int64_t i = start; i >= 0; i--) {
            uint32_t sv;
            memcpy(&sv, el + (size_t)i * 4u, 4);
            if (sv == CH_SV_EMPTY) return 0;
            const uint64_t v = ch_unpack_sv(cage, sv);
            if (searchIsNum ? (ch_is_number(v) && ch_u64_to_f64(v) == sd)
                            : (v == search || (searchIsStr && ch_str_eq_fast(cage, v, search)))) {
                found = i;
                break;
            }
        }
    }
    *out = ch_f64_to_u64_nonan((double)found);
    return 1;
}

/* 1 when `ac` has pristine Array.prototype and Object.prototype with zero canonical array-index
 * properties (matching ch_try_array_append_fast). */
static inline int ch_interp_array_safe_protos(const ChVmState *vm, const uint8_t *cage, const ChArrayCell *ac) {
    if (ac->proto != vm->arrayProto || vm->arrayProto == 0u || vm->objectProto == 0u) return 0;
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return ap.header.extra == vm->safeArrayProtoShape && ap.proto == vm->objectProto &&
           op.header.extra == vm->safeObjectProtoShape && op.proto == 0u;
}

static __attribute__((noinline)) int ch_interp_array_fill(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (!ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u ||
        !ch_interp_array_safe_protos(vm, cage, &ac)) {
        return 0;
    }
    const uint32_t len = ac.header.extra;
    const uint64_t val = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
    uint32_t s = 0u;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        const double d = ch_u64_to_f64(args[1]);
        if (d == d) {
            if (d < 0.0) {
                const double r = (double)len + trunc(d);
                s = r <= 0.0 ? 0u : (uint32_t)r;
            } else {
                s = d >= (double)len ? len : (uint32_t)trunc(d);
            }
        }
    }
    uint32_t e = len;
    if (argc >= 3u && args[2] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[2])) return 0;
        const double d = ch_u64_to_f64(args[2]);
        if (d != d) {
            e = 0u;
        } else if (d < 0.0) {
            const double r = (double)len + trunc(d);
            e = r <= 0.0 ? 0u : (uint32_t)r;
        } else {
            e = d >= (double)len ? len : (uint32_t)trunc(d);
        }
    }
    if (s >= e) {
        *out = thisVal;
        return 1;
    }
    if (ac.storage == 0u) return 0;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        if (!ch_is_number(val)) return 0;
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (dlen != len) return 0;
        uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
        for (uint32_t i = s; i < e; i++) {
            memcpy(el + (size_t)i * 8u, &val, 8);
        }
        *out = thisVal;
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (slen != len) return 0;
    uint32_t sv;
    if (!ch_interp_pack_sv_noalloc(val, &sv)) return 0;
    uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    for (uint32_t i = s; i < e; i++) {
        memcpy(el + (size_t)i * 4u, &sv, 4);
    }
    ch_check_write_barrier(vm, ac.storage, sv);
    *out = thisVal;
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_shift(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    if (!ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u) {
        return 0;
    }
    const uint32_t len = ac.header.extra;
    if (len == 0u) {
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    if (ac.storage == 0u) return 0;
    const uint32_t newLen = len - 1u;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (dlen != len) return 0;
        uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
        double d0;
        memcpy(&d0, el, 8);
        if (newLen > 0u) {
            memmove(el, el + 8u, (size_t)newLen * 8u);
        }
        memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &newLen, 4);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
        *out = ch_f64_to_u64(d0);
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (slen != len) return 0;
    uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    if (!ch_interp_svs_packed(el, 0u, len)) return 0;
    uint32_t sv0;
    memcpy(&sv0, el, 4);
    const uint64_t v = ch_unpack_sv(cage, sv0);
    if (newLen > 0u) {
        memmove(el, el + 4u, (size_t)newLen * 4u);
    }
    memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
    memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
    *out = v;
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_unshift(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (vm->gcStress != 0 || argc > 8u || !ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u) {
        return 0;
    }
    const uint32_t len = ac.header.extra;
    if (argc == 0u) {
        *out = ch_f64_to_u64_nonan((double)len);
        return 1;
    }
    if (!ch_interp_array_safe_protos(vm, cage, &ac)) return 0;
    if (len > CH_ARRAY_DENSE_LIMIT || argc > CH_ARRAY_DENSE_LIMIT - len) return 0;
    const uint32_t newLen = len + argc;
    if (len > 0u && ac.storage == 0u) return 0;

    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        for (uint32_t i = 0u; i < argc; i++) {
            if (!ch_is_number(args[i])) return 0;
        }
        uint32_t cap = 0u;
        if (ac.storage != 0u) {
            ChDoubleArrayCell ds;
            memcpy(&ds, cage + ac.storage, sizeof(ds));
            if (ds.len != len || ds.pad != 0u) return 0;
            cap = ds.header.extra;
        }
        if (ac.storage != 0u && newLen <= cap) {
            uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
            if (len > 0u) memmove(el + (size_t)argc * 8u, el, (size_t)len * 8u);
            for (uint32_t i = 0u; i < argc; i++) {
                const double d = ch_u64_to_f64(args[i]);
                memcpy(el + (size_t)i * 8u, &d, 8);
            }
            memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &newLen, 4);
            memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
            *out = ch_f64_to_u64_nonan((double)newLen);
            return 1;
        }
        uint32_t newCap = cap < 4u ? 4u : cap * 2u;
        while (newCap < newLen) newCap *= 2u;
        const uint32_t stBytes = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)newCap * 8u) + 7u) & ~(size_t)7u);
        const uint32_t newStOff = vm->nurseryPtr;
        if (newStOff + stBytes > vm->nurseryEnd || newStOff + stBytes < newStOff) return 0;
        vm->nurseryPtr = newStOff + stBytes;
        ChDoubleArrayCell nds = { { CH_CELL_DOUBLE_ARRAY, 0u, 0, newCap }, newLen, 0u };
        memcpy(cage + newStOff, &nds, sizeof(nds));
        uint8_t *dstEl = cage + newStOff + sizeof(ChDoubleArrayCell);
        for (uint32_t i = 0u; i < argc; i++) {
            const double d = ch_u64_to_f64(args[i]);
            memcpy(dstEl + (size_t)i * 8u, &d, 8);
        }
        if (len > 0u) {
            memcpy(dstEl + (size_t)argc * 8u, cage + ac.storage + sizeof(ChDoubleArrayCell), (size_t)len * 8u);
        }
        memcpy(cage + off + offsetof(ChArrayCell, storage), &newStOff, 4);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
        ch_check_write_barrier(vm, off, newStOff | CH_STAG_OBJECT);
        *out = ch_f64_to_u64_nonan((double)newLen);
        return 1;
    }

    uint32_t cap = 0u;
    if (ac.storage != 0u) {
        ChSmallValueArrayCell ss;
        memcpy(&ss, cage + ac.storage, sizeof(ss));
        if (ss.len != len || ss.pad != 0u) return 0;
        if (len > 0u && !ch_interp_svs_packed(cage + ac.storage + sizeof(ChSmallValueArrayCell), 0u, len)) return 0;
        cap = ss.header.extra;
    }
    const int needGrow = (ac.storage == 0u || newLen > cap);
    uint32_t newCap = 0u;
    uint32_t stBytes = 0u;
    if (needGrow) {
        newCap = cap < 4u ? 4u : cap * 2u;
        while (newCap < newLen) newCap *= 2u;
        stBytes = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)newCap * 4u) + 7u) & ~(size_t)7u);
    }
    const uint32_t packHeadroom = argc * 24u;
    const uint32_t totalNeed = stBytes + packHeadroom;
    const uint32_t savedNursery = vm->nurseryPtr;
    if (savedNursery + totalNeed > vm->nurseryEnd || savedNursery + totalNeed < savedNursery) return 0;

    uint32_t argSvs[8];
    for (uint32_t i = 0u; i < argc; i++) {
        if (!ch_try_pack_sv_fast(vm, args[i], &argSvs[i])) {
            vm->nurseryPtr = savedNursery;
            return 0;
        }
    }
    if (!needGrow) {
        uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
        if (len > 0u) memmove(el + (size_t)argc * 4u, el, (size_t)len * 4u);
        memcpy(el, argSvs, (size_t)argc * 4u);
        memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
        for (uint32_t i = 0u; i < argc; i++) {
            ch_check_write_barrier(vm, ac.storage, argSvs[i]);
        }
    } else {
        const uint32_t newStOff = vm->nurseryPtr;
        if (newStOff + stBytes > vm->nurseryEnd || newStOff + stBytes < newStOff) {
            vm->nurseryPtr = savedNursery;
            return 0;
        }
        vm->nurseryPtr = newStOff + stBytes;
        ChSmallValueArrayCell nss = { { CH_CELL_SV_ARRAY, 0u, 0, newCap }, newLen, 0u };
        memcpy(cage + newStOff, &nss, sizeof(nss));
        uint8_t *dstEl = cage + newStOff + sizeof(ChSmallValueArrayCell);
        memcpy(dstEl, argSvs, (size_t)argc * 4u);
        if (len > 0u) {
            memcpy(dstEl + (size_t)argc * 4u, cage + ac.storage + sizeof(ChSmallValueArrayCell), (size_t)len * 4u);
        }
        memcpy(cage + off + offsetof(ChArrayCell, storage), &newStOff, 4);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
        ch_check_write_barrier(vm, off, newStOff | CH_STAG_OBJECT);
    }
    *out = ch_f64_to_u64_nonan((double)newLen);
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_splice(
    ChVmState *vm,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (vm->gcStress != 0 || argc < 1u || argc > 10u || !ch_is_object(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if ((ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u) {
        return 0;
    }
    ChInterpDense src;
    if (!ch_interp_array_species_plain(vm, cage, &ac) || !ch_interp_dense(cage, &ac, &src)) return 0;

    double startD = 0.0;
    if (args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        startD = ch_u64_to_f64(args[0]);
    }
    const uint32_t actualStart = ch_interp_rel_index(startD, src.len);
    const uint32_t maxDel = src.len - actualStart;
    uint32_t actualDelete = 0u;
    if (argc == 1u) {
        actualDelete = maxDel;
    } else if (args[1] == CH_ETAG_UNDEFINED) {
        actualDelete = 0u;
    } else {
        if (!ch_is_number(args[1])) return 0;
        const double dd = ch_u64_to_f64(args[1]);
        if (isnan(dd) || dd <= 0.0) {
            actualDelete = 0u;
        } else if (isinf(dd) || trunc(dd) >= (double)maxDel) {
            actualDelete = maxDel;
        } else {
            actualDelete = (uint32_t)trunc(dd);
        }
    }
    const uint32_t insertCount = argc > 2u ? (argc - 2u) : 0u;
    if (src.len - actualDelete > CH_ARRAY_DENSE_LIMIT || insertCount > CH_ARRAY_DENSE_LIMIT - (src.len - actualDelete)) {
        return 0;
    }
    const uint32_t newLen = src.len - actualDelete + insertCount;
    if (!src.isDouble && src.len > 0u && !ch_interp_svs_packed(src.el, 0u, src.len)) return 0;
    if (src.isDouble) {
        for (uint32_t i = 0u; i < insertCount; i++) {
            if (!ch_is_number(args[2u + i])) return 0;
        }
    }

    uint32_t cap = 0u;
    if (ac.storage != 0u) {
        if (src.isDouble) {
            ChDoubleArrayCell ds;
            memcpy(&ds, cage + ac.storage, sizeof(ds));
            if (ds.len != src.len || ds.pad != 0u) return 0;
            cap = ds.header.extra;
        } else {
            ChSmallValueArrayCell ss;
            memcpy(&ss, cage + ac.storage, sizeof(ss));
            if (ss.len != src.len || ss.pad != 0u) return 0;
            cap = ss.header.extra;
        }
    }
    const int needGrow = (newLen > 0u && (ac.storage == 0u || newLen > cap));
    uint32_t newCap = 0u;
    uint32_t growBytes = 0u;
    if (needGrow) {
        newCap = cap < 4u ? 4u : cap * 2u;
        while (newCap < newLen) newCap *= 2u;
        const size_t hdrSz = src.isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell);
        const size_t elemSz = src.isDouble ? 8u : 4u;
        growBytes = (uint32_t)(((hdrSz + (size_t)newCap * elemSz) + 7u) & ~(size_t)7u);
    }
    const uint32_t remCap = actualDelete < 4u ? 4u : actualDelete;
    const size_t remHdrSz = src.isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell);
    const size_t remElemSz = src.isDouble ? 8u : 4u;
    const uint32_t remBytes = (uint32_t)(((remHdrSz + (size_t)remCap * remElemSz) + 7u) & ~(size_t)7u)
        + (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t packBytes = src.isDouble ? 0u : (insertCount * 24u);
    const uint32_t totalNeed = remBytes + growBytes + packBytes;
    const uint32_t savedNursery = vm->nurseryPtr;
    if (savedNursery + totalNeed > vm->nurseryEnd || savedNursery + totalNeed < savedNursery) return 0;

    uint32_t insSvs[8];
    if (!src.isDouble && insertCount > 0u) {
        for (uint32_t i = 0u; i < insertCount; i++) {
            if (!ch_try_pack_sv_fast(vm, args[2u + i], &insSvs[i])) {
                vm->nurseryPtr = savedNursery;
                return 0;
            }
        }
    }
    uint8_t *remDst = NULL;
    if (!ch_interp_new_dense(vm, actualDelete, src.isDouble, out, &remDst)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    if (actualDelete > 0u) {
        const size_t w = src.isDouble ? 8u : 4u;
        memcpy(remDst, src.el + (size_t)actualStart * w, (size_t)actualDelete * w);
        if (!src.isDouble) {
            for (uint32_t i = 0u; i < actualDelete; i++) {
                uint32_t sv;
                memcpy(&sv, remDst + (size_t)i * 4u, 4);
                ch_unshare_boxed_double(cage, sv);
            }
        }
    }

    const uint32_t tailStart = actualStart + actualDelete;
    const uint32_t tailLen = src.len - tailStart;
    if (!needGrow) {
        if (ac.storage != 0u) {
            if (src.isDouble) {
                uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
                if (tailLen > 0u && insertCount != actualDelete) {
                    memmove(el + (size_t)(actualStart + insertCount) * 8u, el + (size_t)tailStart * 8u, (size_t)tailLen * 8u);
                }
                for (uint32_t i = 0u; i < insertCount; i++) {
                    const double d = ch_u64_to_f64(args[2u + i]);
                    memcpy(el + (size_t)(actualStart + i) * 8u, &d, 8);
                }
                memcpy(cage + ac.storage + offsetof(ChDoubleArrayCell, len), &newLen, 4);
            } else {
                uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
                if (tailLen > 0u && insertCount != actualDelete) {
                    memmove(el + (size_t)(actualStart + insertCount) * 4u, el + (size_t)tailStart * 4u, (size_t)tailLen * 4u);
                }
                if (insertCount > 0u) {
                    memcpy(el + (size_t)actualStart * 4u, insSvs, (size_t)insertCount * 4u);
                    for (uint32_t i = 0u; i < insertCount; i++) {
                        ch_check_write_barrier(vm, ac.storage, insSvs[i]);
                    }
                }
                memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
            }
        }
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
    } else {
        const uint32_t newStOff = vm->nurseryPtr;
        vm->nurseryPtr = newStOff + growBytes;
        if (src.isDouble) {
            ChDoubleArrayCell nds = { { CH_CELL_DOUBLE_ARRAY, 0u, 0, newCap }, newLen, 0u };
            memcpy(cage + newStOff, &nds, sizeof(nds));
            uint8_t *dstEl = cage + newStOff + sizeof(ChDoubleArrayCell);
            if (actualStart > 0u) memcpy(dstEl, src.el, (size_t)actualStart * 8u);
            for (uint32_t i = 0u; i < insertCount; i++) {
                const double d = ch_u64_to_f64(args[2u + i]);
                memcpy(dstEl + (size_t)(actualStart + i) * 8u, &d, 8);
            }
            if (tailLen > 0u) {
                memcpy(dstEl + (size_t)(actualStart + insertCount) * 8u, src.el + (size_t)tailStart * 8u, (size_t)tailLen * 8u);
            }
        } else {
            ChSmallValueArrayCell nss = { { CH_CELL_SV_ARRAY, 0u, 0, newCap }, newLen, 0u };
            memcpy(cage + newStOff, &nss, sizeof(nss));
            uint8_t *dstEl = cage + newStOff + sizeof(ChSmallValueArrayCell);
            if (actualStart > 0u) memcpy(dstEl, src.el, (size_t)actualStart * 4u);
            if (insertCount > 0u) memcpy(dstEl + (size_t)actualStart * 4u, insSvs, (size_t)insertCount * 4u);
            if (tailLen > 0u) {
                memcpy(dstEl + (size_t)(actualStart + insertCount) * 4u, src.el + (size_t)tailStart * 4u, (size_t)tailLen * 4u);
            }
        }
        memcpy(cage + off + offsetof(ChArrayCell, storage), &newStOff, 4);
        memcpy(cage + off + offsetof(ChArrayCell, header.extra), &newLen, 4);
        ch_check_write_barrier(vm, off, newStOff | CH_STAG_OBJECT);
    }
    return 1;
}

static int ch_interp_parse_int(const uint8_t *cage, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc == 0u) {
        *out = ch_f64_to_u64(NAN);
        return 1;
    }
    int32_t radix = 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        radix = ch_f64_to_i32(ch_u64_to_f64(args[1]));
    }
    if (ch_is_number(args[0])) {
        if (radix != 0 && radix != 10) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d == 0.0) {
            *out = ch_f64_to_u64_nonan(0.0);
            return 1;
        }
        if ((d >= 1.0 && d < 9007199254740992.0) || (d <= -1.0 && d > -9007199254740992.0)) {
            *out = ch_f64_to_u64_nonan(trunc(d));
            return 1;
        }
        return 0;
    }
    const uint8_t *p;
    uint32_t len;
    if (!ch_interp_any_str_bytes(cage, args[0], &p, &len, NULL)) return 0;
    *out = ch_f64_to_u64(ch_str_parse_int(p, (size_t)len, radix));
    return 1;
}

static int ch_interp_parse_float(const uint8_t *cage, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc == 0u) {
        *out = ch_f64_to_u64(NAN);
        return 1;
    }
    if (ch_is_number(args[0])) {
        const double d = ch_u64_to_f64(args[0]);
        *out = (d == 0.0) ? ch_f64_to_u64_nonan(0.0) : ch_f64_to_u64(d);
        return 1;
    }
    const uint8_t *p;
    uint32_t len;
    if (!ch_interp_any_str_bytes(cage, args[0], &p, &len, NULL)) return 0;
    *out = ch_f64_to_u64(ch_str_parse_float(p, (size_t)len));
    return 1;
}

static int ch_interp_number_ctor(const uint8_t *cage, const uint64_t *args, uint32_t argc, uint64_t *out) {
    if (argc == 0u) {
        *out = ch_f64_to_u64_nonan(0.0);
        return 1;
    }
    const uint64_t v = args[0];
    if (ch_is_number(v)) {
        *out = v;
        return 1;
    }
    if (v == CH_ETAG_UNDEFINED) {
        *out = ch_f64_to_u64(NAN);
        return 1;
    }
    if (v == CH_ETAG_NULL || v == CH_ETAG_FALSE) {
        *out = ch_f64_to_u64_nonan(0.0);
        return 1;
    }
    if (v == CH_ETAG_TRUE) {
        *out = ch_f64_to_u64_nonan(1.0);
        return 1;
    }
    const uint8_t *p;
    uint32_t len;
    if (ch_interp_any_str_bytes(cage, v, &p, &len, NULL)) {
        *out = ch_f64_to_u64(ch_str_to_number(p, (size_t)len));
        return 1;
    }
    if (ch_bigint_is_cell(cage, v)) {
        *out = ch_f64_to_u64(ch_bigint_to_double(cage, v));
        return 1;
    }
    return 0;
}

static inline __attribute__((always_inline)) int ch_interp_microtask_has_room(ChVmState *vm) {
    if (vm->microtasks == NULL) return 0;
    if (vm->microtaskTail < vm->microtaskCap) return 1;
    if (vm->microtaskHead > 0u) {
        const uint32_t live = vm->microtaskTail - vm->microtaskHead;
        if (live > 0u) {
            memmove(vm->microtasks, vm->microtasks + vm->microtaskHead, (size_t)live * sizeof(ChMicrotaskEntry));
        }
        vm->microtaskHead = 0u;
        vm->microtaskTail = live;
        return live < vm->microtaskCap;
    }
    return 0;
}

static inline __attribute__((always_inline)) int ch_interp_queue_microtask_fast(ChVmState *vm, uint64_t cb, uint64_t arg0, uint32_t swallow, uint32_t flags) {
    if (!ch_interp_microtask_has_room(vm)) return 0;
    ChMicrotaskEntry e = { cb, arg0, swallow, flags };
    vm->microtasks[vm->microtaskTail++] = e;
    return 1;
}

/* 1 when `v` is a pristine main-realm intrinsic Promise whose prototype and constructor are untouched. */
static inline __attribute__((always_inline)) int ch_interp_is_pristine_promise(const ChVmState *vm, const uint8_t *cage, uint64_t v, uint32_t *outOff) {
    if (!ch_is_object(v) || vm->promiseCtor == 0u || vm->promiseProto == 0u ||
        vm->promiseShapeId == 0u || vm->promiseProtoPristineShape == 0u ||
        vm->promiseProtoCtorSlot >= 8u) {
        return 0;
    }
    const uint32_t vOff = ch_as_ptr(v);
    if (vOff == 0u) return 0;
    ChObjectCell voc;
    memcpy(&voc, cage + vOff, sizeof(voc));
    if (voc.header.kind != CH_CELL_OBJECT ||
        voc.header.extra != vm->promiseShapeId ||
        voc.proto != vm->promiseProto ||
        voc.header.aux < 3u) {
        return 0;
    }
    ChObjectCell pp;
    memcpy(&pp, cage + vm->promiseProto, sizeof(pp));
    if (pp.header.extra != vm->promiseProtoPristineShape ||
        vm->promiseProtoCtorSlot >= pp.header.aux) {
        return 0;
    }
    uint32_t ctorSv;
    memcpy(&ctorSv, cage + vm->promiseProto + sizeof(ChObjectCell) + (size_t)vm->promiseProtoCtorSlot * 4u, 4);
    if (ch_unpack_sv(cage, ctorSv) != vm->promiseCtor) return 0;
    *outOff = vOff;
    return 1;
}

/* ---- Promise reactions in C ---------------------------------------------------------------------
 *
 * Promises, reaction records, and the boxes of resolve and reject have the layouts of
 * installPromiseBuiltin (JSIPrimitives.swift), which does all cases that these functions do not:
 * they return 0 before they change anything. */

/* The SmallValue in slot `slot` of the plain object at cage offset `off`. */
static int ch_interp_plain_slot_sv(const uint8_t *cage, uint32_t off, const ChObjectCell *oc, uint32_t slot, uint32_t *sv) {
    if (slot < oc->header.aux) {
        memcpy(sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        return 1;
    }
    if (oc->overflow == 0u) return 0;
    ChSmallValueArrayCell ov;
    memcpy(&ov, cage + oc->overflow, sizeof(ov));
    const uint32_t i = slot - oc->header.aux;
    if (i >= ov.len) return 0;
    memcpy(sv, cage + oc->overflow + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, 4);
    return 1;
}

/* 1 when `then` of a pristine promise (ch_interp_is_pristine_promise) makes a plain promise: nobody
 * changed the constructor, and its @@species is the built-in getter. */
static int ch_interp_promise_species_is_default(const ChVmState *vm, const uint8_t *cage) {
    const uint32_t ctorOff = ch_as_ptr(vm->promiseCtor);
    if (ctorOff == 0u || vm->promiseCtorPristineShape == 0u) return 0;
    ChNativeFnCell nf;
    memcpy(&nf, cage + ctorOff, sizeof(nf));
    if (nf.header.kind != CH_CELL_NATIVE_FN || nf.hostId == 0u) return 0;
    ChObjectCell props;
    memcpy(&props, cage + nf.hostId, sizeof(props));
    uint32_t sv;
    if (props.header.kind != CH_CELL_OBJECT || props.header.extra != vm->promiseCtorPristineShape ||
        !ch_interp_plain_slot_sv(cage, nf.hostId, &props, vm->promiseCtorSpeciesSlot, &sv) ||
        (sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~CH_STAG_MASK) == 0u) {
        return 0;
    }
    ChAccessorCell acc;
    memcpy(&acc, cage + (sv & ~CH_STAG_MASK), sizeof(acc));
    return acc.header.kind == CH_CELL_ACCESSOR && (acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u &&
        acc.getterFnId == vm->promiseCtorSpeciesGetterId;
}

/* 1 when the property `then` of a pristine promise is the built-in function, and
 * ch_interp_promise_species_is_default. */
static int ch_interp_promise_then_is_default(const ChVmState *vm, const uint8_t *cage) {
    ChObjectCell pp;
    memcpy(&pp, cage + vm->promiseProto, sizeof(pp));
    uint32_t sv;
    if (!ch_interp_plain_slot_sv(cage, vm->promiseProto, &pp, vm->promiseProtoThenSlot, &sv) ||
        (sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~CH_STAG_MASK) == 0u) {
        return 0;
    }
    ChCellHeader fn;
    memcpy(&fn, cage + (sv & ~CH_STAG_MASK), sizeof(fn));
    return fn.kind == CH_CELL_NATIVE_FN && (fn.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
        fn.aux == CH_NATIVE_FAST_PROMISE_THEN && ch_interp_promise_species_is_default(vm, cage);
}

/* 1 when the object `v` has no property `then`, as vm->absentCache says. The answer for an array
 * without named properties is the answer for Array.prototype. */
static int ch_interp_then_is_absent(const ChVmState *vm, const uint8_t *cage, uint64_t v) {
    if (!ch_is_object(v) || ch_as_ptr(v) == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac.header, cage + ch_as_ptr(v), sizeof(ac.header));
    if (ac.header.kind == CH_CELL_ARRAY) {
        memcpy(&ac, cage + ch_as_ptr(v), sizeof(ac));
        if ((ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u || ac.proto == 0u || ac.proto != vm->arrayProto) return 0;
        v = CH_PTAG_OBJECT | (uint64_t)ac.proto;
    }
    return ch_interp_absent_cache_hit(vm, cage, v, vm->thenAtom);
}

/* The microtask for the reaction `sv` (a closure of `await`, or a record) of a promise that gets the
 * state `state` and the result `val`: 1 = in *e, 0 = none, -1 = Swift must do it. */
static int ch_interp_reaction_job(const ChVmState *vm, const uint8_t *cage, uint32_t sv, uint32_t state, uint64_t val, ChMicrotaskEntry *e) {
    const uint32_t off = sv & ~CH_STAG_MASK;
    if (off == 0u) return -1;
    if ((sv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
        const ChMicrotaskEntry step = { CH_PTAG_CLOSURE | (uint64_t)off, val, 1u, state == 2u ? CH_MICROTASK_FLAG_ARG1_TRUE : 0u };
        *e = step;
        return 1;
    }
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT) return -1;
    ChObjectCell rec;
    memcpy(&rec, cage + off, sizeof(rec));
    if (rec.header.kind != CH_CELL_OBJECT || rec.header.extra != vm->promiseRecShapeId || rec.header.aux < 3u) return -1;
    uint32_t r[3];
    memcpy(r, cage + off + sizeof(ChObjectCell), sizeof(r));
    if (r[2] != CH_SV_UNDEFINED) {
        const ChMicrotaskEntry job = {
            CH_PTAG_OBJECT | (uint64_t)off, val, 0u,
            CH_MICROTASK_FLAG_REACTION | (state == 2u ? CH_MICROTASK_FLAG_ARG1_TRUE : 0u)
        };
        *e = job;
        return 1;
    }
    /* `await` with two functions has no derived promise. */
    const uint64_t handler = ch_unpack_sv(cage, state == 1u ? r[0] : r[1]);
    if (ch_is_object(handler)) return -1;
    if (!ch_is_closure(handler)) return 0;
    const ChMicrotaskEntry call = { handler, val, 1u, 0u };
    *e = call;
    return 1;
}

/* Settles the promise `pVal` with the state `state` (1 = fulfilled, 2 = rejected), like settlePromise in
 * Swift. Returns 1 when done (also for a promise that is not pending), or 0 with nothing changed. */
static __attribute__((noinline)) int ch_interp_settle_promise(ChVmState *vm, uint64_t pVal, uint32_t state, uint64_t val) {
    if (vm->gcStress != 0u || vm->promiseShapeId == 0u || vm->promiseRecShapeId == 0u || !ch_is_object(pVal)) return 0;
    const uint32_t pOff = ch_as_ptr(pVal);
    if (pOff == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell poc;
    memcpy(&poc, cage + pOff, sizeof(poc));
    if (poc.header.kind != CH_CELL_OBJECT || poc.header.extra != vm->promiseShapeId || poc.header.aux < 3u) return 0;
    uint32_t pSlots[3];
    memcpy(pSlots, cage + pOff + sizeof(ChObjectCell), sizeof(pSlots));
    if (pSlots[0] != CH_STAG_SMI) return 1;
    // @ref LLP 0007#promise-rejections -- Swift calls the function of the host
    const int isTracked = state == 2u && pSlots[2] == CH_SV_UNDEFINED && vm->promiseRejectionHooks != 0u;
    if (isTracked && (vm->promiseRejectionHooks != CH_REJECTIONS_LIST || vm->rejectedCount >= vm->rejectedCap)) return 0;
    if (state == 1u && (ch_is_object(val) || ch_is_closure(val))) {
        uint32_t vOff = 0u;
        if (val == pVal) return 0;
        if (ch_interp_is_pristine_promise(vm, cage, val, &vOff)) {
            return ch_interp_promise_then_is_default(vm, cage) &&
                ch_interp_queue_microtask_fast(vm, pVal, val, 0u, CH_MICROTASK_FLAG_ADOPT);
        }
        if (!ch_interp_then_is_absent(vm, cage, val)) return 0;
    }

    /* The reactions: none, one, or an array of them. */
    const uint8_t *list = NULL;
    uint32_t n = 0u;
    ChMicrotaskEntry e;
    if (pSlots[2] != CH_SV_UNDEFINED) {
        list = (const uint8_t *)&pSlots[2];
        n = 1u;
        const uint32_t rxOff = pSlots[2] & ~CH_STAG_MASK;
        ChArrayCell rx;
        if ((pSlots[2] & CH_STAG_MASK) == CH_STAG_OBJECT && rxOff != 0u) {
            memcpy(&rx.header, cage + rxOff, sizeof(rx.header));
            if (rx.header.kind == CH_CELL_ARRAY) {
                memcpy(&rx, cage + rxOff, sizeof(rx));
                ChSmallValueArrayCell st;
                if (rx.header.aux != CH_ELEM_PACKED_SV || rx.storage == 0u) return 0;
                memcpy(&st, cage + rx.storage, sizeof(st));
                n = rx.header.extra;
                if (st.len < n) return 0;
                list = cage + rx.storage + sizeof(ChSmallValueArrayCell);
            }
        }
        for (uint32_t i = 0u; i < n; i++) {
            uint32_t sv;
            memcpy(&sv, list + (size_t)i * 4u, 4);
            if (ch_interp_reaction_job(vm, cage, sv, state, val, &e) < 0) return 0;
        }
        if (!ch_interp_microtask_has_room(vm) || vm->microtaskCap - vm->microtaskTail < n) return 0;
    }
    uint32_t valSv;
    if (!ch_try_pack_sv_fast(vm, val, &valSv)) return 0;
    for (uint32_t i = 0u; i < n; i++) {
        uint32_t sv;
        memcpy(&sv, list + (size_t)i * 4u, 4);
        if (ch_interp_reaction_job(vm, cage, sv, state, val, &e) > 0) vm->microtasks[vm->microtaskTail++] = e;
    }
    const uint32_t newSlots[3] = { (state << 3) | CH_STAG_SMI, valSv, isTracked ? CH_SV_TRUE : CH_SV_UNDEFINED };
    memcpy(vm->cageBase + pOff + sizeof(ChObjectCell), newSlots, sizeof(newSlots));
    ch_check_write_barrier(vm, pOff, valSv);
    if (isTracked) vm->rejectedPromises[vm->rejectedCount++] = pVal;
    return 1;
}

/* resolve(val) and reject(val): `box` is the {promise, done} object that the two functions share. */
static int ch_interp_promise_settle_box(ChVmState *vm, uint64_t box, uint32_t state, uint64_t val) {
    if (vm->gcStress != 0u || vm->promiseBoxShapeId == 0u || !ch_is_object(box) || ch_as_ptr(box) == 0u) return 0;
    const uint32_t off = ch_as_ptr(box);
    ChObjectCell oc;
    memcpy(&oc, vm->cageBase + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->promiseBoxShapeId || oc.header.aux < 2u) return 0;
    uint32_t slots[2];
    memcpy(slots, vm->cageBase + off + sizeof(ChObjectCell), sizeof(slots));
    if (slots[1] == CH_SV_TRUE) return 1;
    if (slots[1] != CH_SV_FALSE || !ch_interp_settle_promise(vm, ch_unpack_sv(vm->cageBase, slots[0]), state, val)) return 0;
    const uint32_t done[2] = { CH_SV_UNDEFINED, CH_SV_TRUE };
    memcpy(vm->cageBase + off + sizeof(ChObjectCell), done, sizeof(done));
    return 1;
}

/* The bytes in the nursery that ch_interp_add_reaction needs at most for a pending promise with the
 * value `rx` in its slot `reactions`, or UINT64_MAX when Swift must do it. For k more reactions, k times the
 * result for the first one is sufficient. */
static uint64_t ch_interp_reaction_room(const ChVmState *vm, const uint8_t *cage, uint32_t rx) {
    uint32_t len = 1u;
    if (rx == CH_SV_UNDEFINED) {
        len = 0u;
    } else if ((rx & CH_STAG_MASK) == CH_STAG_OBJECT && (rx & ~CH_STAG_MASK) != 0u) {
        ChArrayCell list;
        memcpy(&list.header, cage + (rx & ~CH_STAG_MASK), sizeof(list.header));
        if (list.header.kind == CH_CELL_ARRAY) {
            memcpy(&list, cage + (rx & ~CH_STAG_MASK), sizeof(list));
            ChSmallValueArrayCell st;
            if (list.header.aux != CH_ELEM_PACKED_SV || list.storage == 0u) return UINT64_MAX;
            memcpy(&st, cage + list.storage, sizeof(st));
            len = list.header.extra;
            if (st.len != len) return UINT64_MAX;
        } else if (list.header.kind != CH_CELL_OBJECT || list.header.extra != vm->promiseRecShapeId) {
            return UINT64_MAX;
        }
    } else if ((rx & CH_STAG_MASK) != CH_STAG_CLOSURE) {
        return UINT64_MAX;
    }
    return 64u + 16u * (uint64_t)len;
}

/* Adds the reaction `sv` (a record, or a closure of `await`) to the pending promise at pOff, like
 * appendReaction in Swift. The caller checked that the nursery has ch_interp_reaction_room bytes. */
static void ch_interp_add_reaction(ChVmState *vm, uint32_t pOff, uint32_t sv) {
    uint8_t *cage = vm->cageBase;
    uint32_t rx;
    memcpy(&rx, cage + pOff + sizeof(ChObjectCell) + 8u, 4);
    if (rx != CH_SV_UNDEFINED) {
        const uint32_t rxOff = rx & ~CH_STAG_MASK;
        ChArrayCell list = { { CH_CELL_ARRAY, vm->allocFlags, CH_ELEM_PACKED_SV, 1u }, 0u, vm->arrayProto };
        const uint8_t *old = (const uint8_t *)&rx;
        ChCellHeader header;
        memcpy(&header, cage + rxOff, sizeof(header));
        const int isList = (rx & CH_STAG_MASK) == CH_STAG_OBJECT && header.kind == CH_CELL_ARRAY;
        if (isList) {
            memcpy(&list, cage + rxOff, sizeof(list));
            old = cage + list.storage + sizeof(ChSmallValueArrayCell);
        }
        const uint32_t len = list.header.extra;
        const uint32_t newLen = len + 1u;
        ChSmallValueArrayCell st = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, 0u }, 0u, 0u };
        if (isList) memcpy(&st, cage + list.storage, sizeof(st));
        const int hasSpace = len < st.header.extra;
        if (!hasSpace) {
            const uint32_t cap = len < 2u ? 4u : len * 2u;
            const uint32_t stOff = vm->nurseryPtr;
            vm->nurseryPtr = stOff + (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
            const ChSmallValueArrayCell larger = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, newLen, 0u };
            memcpy(cage + stOff, &larger, sizeof(larger));
            memcpy(cage + stOff + sizeof(larger), old, (size_t)len * 4u);
            list.storage = stOff;
        } else {
            memcpy(cage + list.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
        }
        memcpy(cage + list.storage + sizeof(ChSmallValueArrayCell) + (size_t)len * 4u, &sv, 4);
        ch_check_write_barrier(vm, list.storage, sv);
        list.header.extra = newLen;
        if (isList) {
            memcpy(cage + rxOff + offsetof(ChArrayCell, header.extra), &newLen, 4);
            if (!hasSpace) {
                memcpy(cage + rxOff + offsetof(ChArrayCell, storage), &list.storage, 4);
                ch_check_write_barrier(vm, rxOff, list.storage | CH_STAG_OBJECT);
            }
            return;
        }
        const uint32_t listOff = vm->nurseryPtr;
        vm->nurseryPtr = listOff + (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
        memcpy(cage + listOff, &list, sizeof(list));
        sv = listOff | CH_STAG_OBJECT;
    }
    memcpy(cage + pOff + sizeof(ChObjectCell) + 8u, &sv, 4);
    ch_check_write_barrier(vm, pOff, sv);
}

/* 1 when a settled promise with the value `sv` in its slot `reactions` can get a handler in C. The value `true` is the
 * mark of a rejected promise that the host does not know yet. The caller removes it. */
// @ref LLP 0007#uncaught-errors -- with the mark `false`, the host must know about the handler
static inline int ch_interp_can_handle_settled(const ChVmState *vm, uint32_t sv) {
    return sv == CH_SV_UNDEFINED || (sv == CH_SV_TRUE && vm->promiseRejectionHooks == CH_REJECTIONS_LIST);
}

static inline void ch_interp_clear_reactions(ChVmState *vm, uint32_t pOff) {
    const uint32_t none = CH_SV_UNDEFINED;
    memcpy(vm->cageBase + pOff + sizeof(ChObjectCell) + 8u, &none, 4);
}

/* Adds a reaction to the pristine promise at pOff: the record {onF, onR, child}, or a job with it when
 * the promise is settled. `childOff` = 0 makes the derived promise and returns it in *out. */
static int ch_interp_promise_react(ChVmState *vm, uint32_t pOff, uint64_t onF, uint64_t onR, uint32_t childOff, uint64_t *out) {
    uint8_t *cage = vm->cageBase;
    uint32_t pSlots[3];
    memcpy(pSlots, cage + pOff + sizeof(ChObjectCell), sizeof(pSlots));
    const int isPending = pSlots[0] == CH_STAG_SMI;
    if (!isPending && (!ch_interp_can_handle_settled(vm, pSlots[2]) || !ch_interp_microtask_has_room(vm))) return 0;
    const uint64_t room = isPending && pSlots[2] != CH_SV_UNDEFINED ? ch_interp_reaction_room(vm, cage, pSlots[2]) : 0u;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t recOff = vm->nurseryPtr;
    const uint32_t end = recOff + (childOff == 0u ? 2u * size : size);
    if (end > vm->nurseryEnd || end < recOff || room > vm->nurseryEnd - end) return 0;
    vm->nurseryPtr = end;
    if (childOff == 0u) {
        childOff = recOff + size;
        const ChObjectCell child = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
        const uint32_t slots[4] = { CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
        memcpy(cage + childOff, &child, sizeof(child));
        memcpy(cage + childOff + sizeof(child), slots, sizeof(slots));
        *out = CH_PTAG_OBJECT | (uint64_t)childOff;
    }
    /* A handler that is no object is not callable, so its value does not matter. */
    const ChObjectCell rec = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseRecShapeId }, 0u, 0u };
    uint32_t slots[4] = { CH_SV_UNDEFINED, CH_SV_UNDEFINED, childOff | CH_STAG_OBJECT, CH_SV_UNDEFINED };
    if (ch_is_object(onF) || ch_is_closure(onF)) (void)ch_try_pack_sv_noalloc(onF, &slots[0]);
    if (ch_is_object(onR) || ch_is_closure(onR)) (void)ch_try_pack_sv_noalloc(onR, &slots[1]);
    memcpy(cage + recOff, &rec, sizeof(rec));
    memcpy(cage + recOff + sizeof(rec), slots, sizeof(slots));
    if (isPending) {
        ch_interp_add_reaction(vm, pOff, recOff | CH_STAG_OBJECT);
    } else {
        const uint32_t isRejected = pSlots[0] == ((2u << 3) | CH_STAG_SMI) ? CH_MICROTASK_FLAG_ARG1_TRUE : 0u;
        (void)ch_interp_queue_microtask_fast(vm, CH_PTAG_OBJECT | (uint64_t)recOff, ch_unpack_sv(cage, pSlots[1]), 0u,
            CH_MICROTASK_FLAG_REACTION | isRejected);
        if (pSlots[2] != CH_SV_UNDEFINED) ch_interp_clear_reactions(vm, pOff);
    }
    return 1;
}

/* promise.then(onF, onR), and promise.catch(onR) with `isCatch`. */
static __attribute__((noinline)) int ch_interp_promise_then(ChVmState *vm, uint64_t p, uint64_t onF, uint64_t onR, int isCatch, uint64_t *out) {
    uint32_t pOff = 0u;
    if (vm->gcStress != 0u || vm->promiseRecShapeId == 0u || !ch_interp_is_pristine_promise(vm, vm->cageBase, p, &pOff)) return 0;
    if (isCatch ? !ch_interp_promise_then_is_default(vm, vm->cageBase) : !ch_interp_promise_species_is_default(vm, vm->cageBase)) {
        return 0;
    }
    return ch_interp_promise_react(vm, pOff, onF, onR, 0u, out);
}

/* The job CH_MICROTASK_FLAG_ADOPT: the pending promise `child` takes the state of `val`. */
static int ch_interp_adopt_promise(ChVmState *vm, uint64_t child, uint64_t val) {
    uint32_t vOff = 0u;
    if (vm->gcStress != 0u || vm->promiseRecShapeId == 0u || !ch_is_object(child) || ch_as_ptr(child) == 0u ||
        !ch_interp_is_pristine_promise(vm, vm->cageBase, val, &vOff) || !ch_interp_promise_species_is_default(vm, vm->cageBase)) {
        return 0;
    }
    uint64_t ignored;
    return ch_interp_promise_react(vm, vOff, CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, ch_as_ptr(child), &ignored);
}

/* The object of Promise.allSettled for an element with the state `state` and the result `val`. */
static int ch_interp_settled_entry(ChVmState *vm, uint32_t state, uint64_t val, uint32_t *sv) {
    const uint64_t model = vm->promiseSettledEntries[state - 1u];
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    uint32_t valSv;
    if (!ch_is_object(model) || ch_as_ptr(model) == 0u || !ch_try_pack_sv_fast(vm, val, &valSv) ||
        size > vm->nurseryEnd - vm->nurseryPtr) {
        return 0;
    }
    const uint32_t off = vm->nurseryPtr;
    vm->nurseryPtr = off + size;
    uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    uint32_t slots[4];
    memcpy(&oc, cage + ch_as_ptr(model), sizeof(oc));
    memcpy(slots, cage + ch_as_ptr(model) + sizeof(oc), sizeof(slots));
    oc.header.flags = vm->allocFlags;
    slots[1] = valSv;
    memcpy(cage + off, &oc, sizeof(oc));
    memcpy(cage + off + sizeof(oc), slots, sizeof(slots));
    *sv = off | CH_STAG_OBJECT;
    return 1;
}

/* The job of an element of Promise.all, allSettled, any, or race: `r` has the slots of its reaction record.
 * Returns 0 when Swift must do it. Swift can then repeat all steps. */
// @ref LLP 0007#promise-combinators -- the same steps as combinatorStep in Swift
static int ch_interp_combinator_step(ChVmState *vm, const uint32_t r[4], uint32_t state, uint64_t val) {
    uint8_t *cage = vm->cageBase;
    const uint32_t boxOff = r[2] & ~CH_STAG_MASK;
    if (vm->gcStress != 0u || (r[2] & CH_STAG_MASK) != CH_STAG_OBJECT || boxOff == 0u) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + boxOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->promiseBoxShapeId || oc.header.aux < CH_COMB_SLOTS) return 0;
    uint32_t s[CH_COMB_SLOTS];
    memcpy(s, cage + boxOff + sizeof(oc), sizeof(s));
    if (s[CH_COMB_DONE] == CH_SV_TRUE) return 1;
    const uint32_t kind = s[CH_COMB_KIND] >> 3;
    if (s[CH_COMB_FINISH] != CH_SV_UNDEFINED || kind > CH_COMB_KIND_RACE) return 0;
    const uint64_t box = CH_PTAG_OBJECT | (uint64_t)boxOff;
    const uint32_t none = CH_SV_UNDEFINED;
    if (kind == CH_COMB_KIND_RACE || (kind == CH_COMB_KIND_ALL && state == 2u) || (kind == CH_COMB_KIND_ANY && state == 1u)) {
        if (!ch_interp_promise_settle_box(vm, box, state, val)) return 0;
        memcpy(cage + boxOff + sizeof(oc) + CH_COMB_VALUES * 4u, &none, 4);
        return 1;
    }
    /* Swift makes the AggregateError of `any`. */
    const int isLast = s[CH_COMB_REMAINING] == ((1u << 3) | CH_STAG_SMI);
    if ((isLast && kind == CH_COMB_KIND_ANY) || (s[CH_COMB_VALUES] & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
    const uint32_t valuesOff = s[CH_COMB_VALUES] & ~CH_STAG_MASK;
    const uint32_t index = r[3] >> 3;
    ChArrayCell values;
    ChSmallValueArrayCell st;
    memcpy(&values, cage + valuesOff, sizeof(values));
    if (values.header.kind != CH_CELL_ARRAY || values.header.aux != CH_ELEM_PACKED_SV || values.storage == 0u) return 0;
    memcpy(&st, cage + values.storage, sizeof(st));
    uint32_t sv;
    if (index >= st.len ||
        !(kind == CH_COMB_KIND_ALL_SETTLED ? ch_interp_settled_entry(vm, state, val, &sv) : ch_try_pack_sv_fast(vm, val, &sv))) {
        return 0;
    }
    memcpy(cage + values.storage + sizeof(st) + (size_t)index * 4u, &sv, 4);
    ch_check_write_barrier(vm, values.storage, sv);
    if (isLast) {
        if (!ch_interp_promise_settle_box(vm, box, 1u, CH_PTAG_OBJECT | (uint64_t)valuesOff)) return 0;
        memcpy(cage + boxOff + sizeof(oc) + CH_COMB_VALUES * 4u, &none, 4);
    }
    const uint32_t remaining = s[CH_COMB_REMAINING] - (1u << 3);
    memcpy(cage + boxOff + sizeof(oc) + CH_COMB_REMAINING * 4u, &remaining, 4);
    return 1;
}

/* The parts of the reaction job `e` (CH_MICROTASK_FLAG_REACTION): the handler for its state, and the
 * derived promise. Returns 0 when the derived promise is no intrinsic promise (a subclass). */
static int ch_interp_reaction_parts(const ChVmState *vm, const ChMicrotaskEntry *e, uint64_t *handler, uint64_t *child) {
    const uint8_t *cage = vm->cageBase;
    ChObjectCell rec;
    memcpy(&rec, cage + ch_as_ptr(e->callback), sizeof(rec));
    if (rec.header.extra != vm->promiseRecShapeId || rec.header.aux < 3u) return 0;
    uint32_t r[3];
    memcpy(r, cage + ch_as_ptr(e->callback) + sizeof(ChObjectCell), sizeof(r));
    *handler = ch_unpack_sv(cage, (e->pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u ? r[1] : r[0]);
    *child = ch_unpack_sv(cage, r[2]);
    if (!ch_is_object(*child) || ch_as_ptr(*child) == 0u) return 0;
    ChCellHeader ch;
    memcpy(&ch, cage + ch_as_ptr(*child), sizeof(ch));
    return ch.kind == CH_CELL_OBJECT && ch.extra == vm->promiseShapeId;
}

/* Does the promise job `e` when it calls no script function: 1 = done, 0 = nothing changed. */
static int ch_interp_promise_job_no_call(ChVmState *vm, const ChMicrotaskEntry *e) {
    const uint32_t state = (e->pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u ? 2u : 1u;
    if ((e->pad & CH_MICROTASK_FLAG_RESOLVE_PROMISE) != 0u) return ch_interp_settle_promise(vm, e->callback, state, e->arg0);
    if ((e->pad & CH_MICROTASK_FLAG_ADOPT) != 0u) return ch_interp_adopt_promise(vm, e->callback, e->arg0);
    uint64_t handler, child;
    if (!ch_interp_reaction_parts(vm, e, &handler, &child)) {
        /* The derived promise is a capability of a subclass, or the state of a combinator. */
        const uint32_t recOff = ch_as_ptr(e->callback);
        ChCellHeader rec;
        memcpy(&rec, vm->cageBase + recOff, sizeof(rec));
        if (rec.extra != vm->promiseRecShapeId || rec.aux < 4u) return 0;
        uint32_t r[4];
        memcpy(r, vm->cageBase + recOff + sizeof(ChObjectCell), sizeof(r));
        return (r[3] & CH_STAG_MASK) == CH_STAG_SMI && ch_interp_combinator_step(vm, r, state, e->arg0);
    }
    if (ch_is_object(handler) || ch_is_closure(handler)) return 0;
    return ch_interp_settle_promise(vm, child, state, e->arg0);
}

/* Runs the promise job `e`, which is not in the queue now. With CH_DISPATCH_FALLBACK, Swift must run
 * the job *rest: the same job, or only the last step (settle the derived promise) when the handler
 * ran. With a fatal status, *rest rejects the derived promise. */
static int32_t ch_interp_run_promise_job(ChVmState *vm, const ChMicrotaskEntry *e, ChMicrotaskEntry *rest) {
    *rest = *e;
    if (ch_interp_promise_job_no_call(vm, e)) return CH_DISPATCH_OK;
    uint64_t handler, child;
    if ((e->pad & CH_MICROTASK_FLAG_REACTION) == 0u || !ch_interp_reaction_parts(vm, e, &handler, &child) ||
        (!ch_is_object(handler) && !ch_is_closure(handler))) {
        return CH_DISPATCH_FALLBACK;
    }
    uint64_t roots[3] = { e->callback, e->arg0, child };
    ChRootBlock block = { vm->cRootChain, roots, 3u, 0u };
    vm->cRootChain = &block;
    uint64_t result = CH_ETAG_UNDEFINED;
    const int32_t st = chamois_jsi_call_fast(vm, handler, CH_ETAG_UNDEFINED, &roots[1], 1u, &result);
    vm->cRootChain = block.prev;
    if (st == CH_DISPATCH_FALLBACK) {
        rest->callback = roots[0];
        rest->arg0 = roots[1];
        return st;
    }
    if (st == CH_DISPATCH_THROW) {
        result = vm->exception;
        vm->exception = CH_ETAG_UNDEFINED;
    }
    const ChMicrotaskEntry settle = {
        roots[2], st == CH_DISPATCH_OK || st == CH_DISPATCH_THROW ? result : CH_ETAG_UNDEFINED, 0u,
        CH_MICROTASK_FLAG_RESOLVE_PROMISE | (st == CH_DISPATCH_OK ? 0u : CH_MICROTASK_FLAG_ARG1_TRUE)
    };
    *rest = settle;
    if (st != CH_DISPATCH_OK && st != CH_DISPATCH_THROW) return st;
    return ch_interp_promise_job_no_call(vm, &settle) ? CH_DISPATCH_OK : CH_DISPATCH_FALLBACK;
}

/* Removes the first entry of the microtask queue. */
static inline void ch_interp_microtask_pop(ChVmState *vm) {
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
}

/* ---- Promise.all, allSettled, any, and race in C ---- */

/* 1 when Promise.resolve and the properties `then` and `constructor` of Promise.prototype are the built-in
 * functions, and `thisVal` is Promise. */
static int ch_interp_combinator_is_default(const ChVmState *vm, const uint8_t *cage, uint64_t thisVal) {
    if (vm->promiseCtor == 0u || thisVal != vm->promiseCtor || vm->promiseProto == 0u || vm->promiseShapeId == 0u ||
        vm->promiseRecShapeId == 0u || vm->promiseBoxShapeId == 0u || vm->promiseProtoPristineShape == 0u ||
        vm->promiseCtorPristineShape == 0u || vm->promiseCtorResolveSlot == UINT32_MAX) {
        return 0;
    }
    /* The combinators call the method `then` of each promise, also for elements that are no promises. */
    ChObjectCell proto;
    uint32_t sv;
    memcpy(&proto, cage + vm->promiseProto, sizeof(proto));
    if (proto.header.extra != vm->promiseProtoPristineShape || !ch_interp_promise_then_is_default(vm, cage) ||
        !ch_interp_plain_slot_sv(cage, vm->promiseProto, &proto, vm->promiseProtoCtorSlot, &sv) ||
        ch_unpack_sv(cage, sv) != vm->promiseCtor) {
        return 0;
    }
    ChNativeFnCell ctor;
    memcpy(&ctor, cage + ch_as_ptr(vm->promiseCtor), sizeof(ctor));
    if (ctor.header.kind != CH_CELL_NATIVE_FN || ctor.hostId == 0u) return 0;
    ChObjectCell props;
    memcpy(&props, cage + ctor.hostId, sizeof(props));
    if (props.header.kind != CH_CELL_OBJECT || props.header.extra != vm->promiseCtorPristineShape ||
        !ch_interp_plain_slot_sv(cage, ctor.hostId, &props, vm->promiseCtorResolveSlot, &sv) ||
        (sv & CH_STAG_MASK) != CH_STAG_OBJECT || (sv & ~CH_STAG_MASK) == 0u) {
        return 0;
    }
    ChCellHeader fn;
    memcpy(&fn, cage + (sv & ~CH_STAG_MASK), sizeof(fn));
    return fn.kind == CH_CELL_NATIVE_FN && (fn.flags & CH_FLAG_JSI_HOST_FN) == 0u && fn.aux == CH_NATIVE_FAST_PROMISE_RESOLVE;
}

/* The promise that Promise.resolve(item) gives after ch_interp_combinator_is_default, without the promise object for
 * a value: 0 = the pending promise at *pOff, 1 = fulfilled with *val, 2 = rejected with *val, -1 = Swift must do it. */
static int ch_interp_combinator_element(const ChVmState *vm, const uint8_t *cage, uint64_t item, uint64_t *val, uint32_t *pOff) {
    *val = item;
    if (!ch_is_object(item)) return ch_is_closure(item) ? -1 : 1;
    const uint32_t off = ch_as_ptr(item);
    if (off == 0u) return -1;
    ChObjectCell oc;
    memcpy(&oc.header, cage + off, sizeof(oc.header));
    if (oc.header.kind == CH_CELL_OBJECT && oc.header.extra == vm->promiseShapeId) {
        memcpy(&oc, cage + off, sizeof(oc));
        if (oc.proto != vm->promiseProto || oc.header.aux < 3u) return -1;
        uint32_t p[3];
        memcpy(p, cage + off + sizeof(oc), sizeof(p));
        *pOff = off;
        if (p[0] == CH_STAG_SMI) return 0;
        *val = ch_unpack_sv(cage, p[1]);
        if (p[0] == ((1u << 3) | CH_STAG_SMI)) return 1;
        /* The host must know about the first handler of some rejected promises. */
        return ch_interp_can_handle_settled(vm, p[2]) ? 2 : -1;
    }
    if (!ch_interp_then_is_absent(vm, cage, item)) return -1;
    if (oc.header.kind == CH_CELL_ARRAY) return 1;
    /* Promise.resolve can return a promise with a different prototype. */
    const ChShapeDesc *shape = ch_shape_desc(vm->shapeStore, oc.header.extra);
    const ChShapeDesc *promise = ch_shape_desc(vm->shapeStore, vm->promiseShapeId);
    if (shape == NULL || promise == NULL) return -1;
    return ch_shape_find(vm->shapeStore, shape, ch_prop_entries(vm->shapeStore, promise->table)[0].atom) == NULL ? 1 : -1;
}

/* The same for an element that ch_interp_combinator_element accepted. */
static inline int ch_interp_accepted_element(const ChVmState *vm, const uint8_t *cage, uint64_t item, uint64_t *val, uint32_t *pOff) {
    *val = item;
    if (!ch_is_object(item)) return 1;
    ChCellHeader header;
    memcpy(&header, cage + ch_as_ptr(item), sizeof(header));
    if (header.kind != CH_CELL_OBJECT || header.extra != vm->promiseShapeId) return 1;
    uint32_t p[2];
    memcpy(p, cage + ch_as_ptr(item) + sizeof(ChObjectCell), sizeof(p));
    *pOff = ch_as_ptr(item);
    *val = ch_unpack_sv(cage, p[1]);
    return (int)(p[0] >> 3);
}

/* Element `i` of the array, or CH_ETAG_EMPTY for a hole. */
static inline uint64_t ch_interp_dense_item(const uint8_t *cage, const ChInterpDense *d, uint32_t i) {
    if (d->isDouble) {
        double v;
        memcpy(&v, d->el + (size_t)i * 8u, 8);
        return ch_f64_to_u64(v);
    }
    uint32_t sv;
    memcpy(&sv, d->el + (size_t)i * 4u, 4);
    return sv == CH_SV_EMPTY ? CH_ETAG_EMPTY : ch_unpack_sv(cage, sv);
}

/* Promise.all(array), and allSettled, any, and race (`kind`), when script code did not change Promise or the
 * iteration of arrays, and all elements are values or intrinsic promises. No script code can run before the jobs of
 * the elements that are settled now. So these elements need no jobs: the function stores their results, and only
 * the last step of the group is a job. */
// @ref LLP 0007#promise-combinators -- the order of the jobs is that of the specification
static __attribute__((noinline)) int ch_interp_promise_combinator(
    ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    uint8_t *cage = vm->cageBase;
    if (vm->gcStress != 0u || argc < 1u || vm->arrayProto == 0u || !ch_is_object(args[0]) || ch_as_ptr(args[0]) == 0u ||
        !ch_interp_combinator_is_default(vm, cage, thisVal)) {
        return 0;
    }
    ChArrayCell sc;
    ChInterpDense src;
    memcpy(&sc, cage + ch_as_ptr(args[0]), sizeof(sc));
    if (!ch_interp_array_has_intrinsic_iter(vm, cage, &sc) || !ch_interp_array_iter_next_is_intrinsic(vm, cage) ||
        !ch_interp_dense(cage, &sc, &src)) {
        return 0;
    }
    const uint32_t n = src.len;
    if (n == 0u && (kind == CH_COMB_KIND_ANY ||
        (kind != CH_COMB_KIND_RACE && !ch_interp_absent_cache_hit(vm, cage, CH_PTAG_OBJECT | (uint64_t)vm->arrayProto, vm->thenAtom)))) {
        return 0;
    }

    /* 1: the results that are known now, and the memory for the other steps. */
    const uint32_t start = vm->nurseryPtr;
    const uint32_t promiseSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t boxSize = (uint32_t)((sizeof(ChObjectCell) + CH_COMB_SLOTS * 4u + 7u) & ~(size_t)7u);
    const uint32_t cap = n < 4u ? 4u : n;
    const uint32_t stSize = (uint32_t)((sizeof(ChSmallValueArrayCell) + (uint64_t)cap * 4u + 7u) & ~(uint64_t)7u);
    const uint32_t arrSize = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t valuesOff = start + stSize;
    uint8_t *el = NULL;
    uint32_t valuesSv = CH_SV_UNDEFINED;
    if (kind != CH_COMB_KIND_RACE) {
        if ((uint64_t)n * 4u + 256u > (uint64_t)(vm->nurseryEnd - start)) return 0;
        vm->nurseryPtr = valuesOff + arrSize;
        const ChSmallValueArrayCell st = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, n, 0u };
        const ChArrayCell values = { { CH_CELL_ARRAY, vm->allocFlags, CH_ELEM_PACKED_SV, n }, start, vm->arrayProto };
        memcpy(cage + start, &st, sizeof(st));
        memcpy(cage + valuesOff, &values, sizeof(values));
        el = cage + start + sizeof(st);
        for (uint32_t i = n; i < cap; i++) {
            const uint32_t empty = CH_SV_EMPTY;
            memcpy(el + (size_t)i * 4u, &empty, 4);
        }
        valuesSv = valuesOff | CH_STAG_OBJECT;
    }
    uint64_t size = (uint64_t)promiseSize + boxSize;
    uint32_t pending = 0u, rejected = 0u, decidedState = 0u;
    uint64_t decidedVal = CH_ETAG_UNDEFINED;
    for (uint32_t i = 0u; i < n; i++) {
        const uint64_t item = ch_interp_dense_item(cage, &src, i);
        uint64_t val;
        uint32_t pOff = 0u, sv = CH_SV_UNDEFINED;
        const int state = item == CH_ETAG_EMPTY ? -1 : ch_interp_combinator_element(vm, cage, item, &val, &pOff);
        int done = state >= 0;
        rejected += state == 2;
        if (state == 0) {
            uint32_t rx;
            memcpy(&rx, cage + pOff + sizeof(ChObjectCell) + 8u, 4);
            const uint64_t room = ch_interp_reaction_room(vm, cage, rx);
            done = room != UINT64_MAX;
            pending++;
            size += promiseSize + room;
        } else if (state > 0 && decidedState == 0u) {
            if (kind == CH_COMB_KIND_RACE || (kind == CH_COMB_KIND_ALL && state == 2) || (kind == CH_COMB_KIND_ANY && state == 1)) {
                decidedState = (uint32_t)state;
                decidedVal = val;
            } else {
                done = kind == CH_COMB_KIND_ALL_SETTLED ? ch_interp_settled_entry(vm, (uint32_t)state, val, &sv) : ch_try_pack_sv_fast(vm, val, &sv);
            }
        }
        if (!done) {
            vm->nurseryPtr = start;
            return 0;
        }
        if (el != NULL) memcpy(el + (size_t)i * 4u, &sv, 4);
    }
    const int needsJob = decidedState != 0u || (pending == 0u && n != 0u);
    if (decidedState != 0u) {
        /* Nobody needs the array. */
        vm->nurseryPtr = start;
        valuesSv = CH_SV_UNDEFINED;
    }
    if (size > (uint64_t)(vm->nurseryEnd - vm->nurseryPtr) || (needsJob && !ch_interp_microtask_has_room(vm)) ||
        (kind == CH_COMB_KIND_ANY && decidedState == 0u && pending == 0u)) {
        vm->nurseryPtr = start;
        return 0;
    }

    /* 2: the promise, and a reaction for each pending element. Nothing here can fail. */
    const uint32_t resultOff = vm->nurseryPtr;
    vm->nurseryPtr = resultOff + promiseSize;
    const ChObjectCell result = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
    const int isEmpty = n == 0u && kind != CH_COMB_KIND_RACE;
    const uint32_t resultSlots[4] = {
        ((isEmpty ? 1u : 0u) << 3) | CH_STAG_SMI, isEmpty ? valuesSv : CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED
    };
    memcpy(cage + resultOff, &result, sizeof(result));
    memcpy(cage + resultOff + sizeof(result), resultSlots, sizeof(resultSlots));
    *out = CH_PTAG_OBJECT | (uint64_t)resultOff;
    if (needsJob) {
        const uint64_t val = decidedState != 0u ? decidedVal : ch_unpack_sv(cage, valuesSv);
        (void)ch_interp_queue_microtask_fast(vm, *out, val, 1u,
            CH_MICROTASK_FLAG_RESOLVE_PROMISE | (decidedState == 2u ? CH_MICROTASK_FLAG_ARG1_TRUE : 0u));
    }
    /* The rejected promises have a handler now. */
    for (uint32_t i = 0u; i < n && rejected != 0u && vm->promiseRejectionHooks != 0u; i++) {
        uint64_t val;
        uint32_t pOff = 0u;
        if (ch_interp_accepted_element(vm, cage, ch_interp_dense_item(cage, &src, i), &val, &pOff) == 2) ch_interp_clear_reactions(vm, pOff);
    }
    if (pending == 0u) return 1;
    const uint32_t boxOff = vm->nurseryPtr;
    vm->nurseryPtr = boxOff + boxSize;
    const ChObjectCell box = { { CH_CELL_OBJECT, vm->allocFlags, CH_COMB_SLOTS, vm->promiseBoxShapeId }, 0u, 0u };
    /* With a job that settles the result, the reactions only show that the promises have a handler. */
    const uint32_t boxSlots[CH_COMB_SLOTS] = {
        decidedState != 0u ? CH_SV_UNDEFINED : resultOff | CH_STAG_OBJECT, decidedState != 0u ? CH_SV_TRUE : CH_SV_FALSE,
        valuesSv, (pending << 3) | CH_STAG_SMI, (kind << 3) | CH_STAG_SMI, CH_SV_UNDEFINED
    };
    memcpy(cage + boxOff, &box, sizeof(box));
    memcpy(cage + boxOff + sizeof(box), boxSlots, sizeof(boxSlots));
    for (uint32_t i = 0u; i < n; i++) {
        uint64_t val;
        uint32_t pOff = 0u;
        if (ch_interp_accepted_element(vm, cage, ch_interp_dense_item(cage, &src, i), &val, &pOff) != 0) continue;
        const uint32_t recOff = vm->nurseryPtr;
        vm->nurseryPtr = recOff + promiseSize;
        const ChObjectCell rec = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseRecShapeId }, 0u, 0u };
        const uint32_t slots[4] = { CH_SV_UNDEFINED, CH_SV_UNDEFINED, boxOff | CH_STAG_OBJECT, (i << 3) | CH_STAG_SMI };
        memcpy(cage + recOff, &rec, sizeof(rec));
        memcpy(cage + recOff + sizeof(rec), slots, sizeof(slots));
        ch_interp_add_reaction(vm, pOff, recOff | CH_STAG_OBJECT);
    }
    return 1;
}

static __attribute__((noinline)) int ch_interp_object_freeze(
    ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (argc == 0u) {
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    const uint64_t arg0 = args[0];
    if (!ch_is_object(arg0) && !ch_is_closure(arg0)) {
        *out = arg0;
        return 1;
    }
    if (!ch_is_object(arg0)) return 0;
    const uint32_t off = ch_as_ptr(arg0);
    if (off == 0u) return 0;
    uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc.header));
    if (oc.header.kind != CH_CELL_PROXY && (oc.header.flags & CH_FLAG_FROZEN) != 0u) {
        *out = arg0;
        return 1;
    }
    if (oc.header.kind == CH_CELL_ARRAY && (oc.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0u) {
        /* The flags alone make the elements and `length` read-only, see JSVM.freezeObject. No
         * property cache depends on them: the write paths test the flags of the array. */
        cage[off + offsetof(ChCellHeader, flags)] = oc.header.flags | (uint8_t)(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN);
        *out = arg0;
        return 1;
    }
    if (vm->freezeCache == NULL) return 0;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.overflow != 0u ||
        (oc.header.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER | CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) != 0u ||
        oc.header.extra == 0u || CH_SHAPE_IS_DICT(oc.header.extra)) {
        return 0;
    }
    const ChFreezeCacheEntry *e = &vm->freezeCache[oc.header.extra & CH_FREEZE_CACHE_MASK];
    if (e->srcShape != oc.header.extra || e->epoch != vm->picEpoch || e->propCount > oc.header.aux) return 0;
    const uint32_t *slots = (const uint32_t *)(cage + off + sizeof(ChObjectCell));
    for (uint32_t i = 0u; i < e->propCount; i++) {
        const uint32_t sv = slots[i];
        if ((sv & CH_STAG_MASK) == CH_STAG_CELL) {
            const uint32_t cOff = sv & ~CH_STAG_MASK;
            if (cOff != 0u && cage[cOff] == CH_CELL_ACCESSOR) return 0;
        }
    }
    oc.header.extra = e->dstShape;
    oc.header.flags |= (uint8_t)(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN);
    memcpy(cage + off, &oc.header, sizeof(oc.header));
    *out = arg0;
    return 1;
}

static __attribute__((noinline)) int ch_interp_object_is_frozen(
    const ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (argc == 0u) {
        *out = CH_ETAG_TRUE;
        return 1;
    }
    const uint64_t arg0 = args[0];
    if (!ch_is_object(arg0) && !ch_is_closure(arg0)) {
        *out = CH_ETAG_TRUE;
        return 1;
    }
    if (!ch_is_object(arg0)) return 0;
    const uint32_t off = ch_as_ptr(arg0);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_PROXY) return 0;
    if ((hdr.flags & CH_FLAG_FROZEN) != 0u) {
        *out = CH_ETAG_TRUE;
        return 1;
    }
    if ((hdr.flags & CH_FLAG_NON_EXTENSIBLE) == 0u) {
        *out = CH_ETAG_FALSE;
        return 1;
    }
    return 0;
}

static __attribute__((noinline)) int ch_interp_object_from_entries(
    ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || argc < 1u || !ch_is_object(args[0]) || vm->byValSet == NULL) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t srcOff = ch_as_ptr(args[0]);
    if (srcOff == 0u) return 0;
    ChArrayCell sc;
    memcpy(&sc, cage + srcOff, sizeof(sc));
    if (sc.header.aux != CH_ELEM_PACKED_SV || !ch_interp_array_has_intrinsic_iter(vm, cage, &sc) ||
        !ch_interp_array_iter_next_is_intrinsic(vm, cage)) {
        return 0;
    }
    const uint32_t n = sc.header.extra;
    if (n > 128u) return 0;
    if (n > 0u && sc.storage == 0u) return 0;

    uint64_t keys[128], vals[128];
    if (n > 0u) {
        ChSmallValueArrayCell ss;
        memcpy(&ss, cage + sc.storage, sizeof(ss));
        if (ss.len < n) return 0;
        const uint32_t *el = (const uint32_t *)(cage + sc.storage + sizeof(ChSmallValueArrayCell));
        for (uint32_t i = 0u; i < n; i++) {
            const uint32_t esv = el[i];
            if ((esv & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
            const uint32_t eOff = esv & ~CH_STAG_MASK;
            if (eOff == 0u) return 0;
            ChArrayCell ec;
            memcpy(&ec, cage + eOff, sizeof(ec));
            if (ec.header.kind != CH_CELL_ARRAY || ec.header.aux != CH_ELEM_PACKED_SV ||
                (ec.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u || ec.header.extra < 2u || ec.storage == 0u) {
                return 0;
            }
            ChSmallValueArrayCell es;
            memcpy(&es, cage + ec.storage, sizeof(es));
            if (es.len < 2u) return 0;
            const uint32_t *pair = (const uint32_t *)(cage + ec.storage + sizeof(ChSmallValueArrayCell));
            if (pair[0] == CH_SV_EMPTY || pair[1] == CH_SV_EMPTY) return 0;
            const uint64_t k = ch_unpack_sv(cage, pair[0]);
            const uint8_t *kp;
            uint32_t kLen;
            if (!ch_is_string(k) || !ch_interp_ascii_bytes(cage, k, &kp, &kLen)) return 0;
            if (kLen == 9u && memcmp(kp, "__proto__", 9) == 0) return 0;
            keys[i] = k;
            vals[i] = ch_unpack_sv(cage, pair[1]);
        }
    }

    const uint32_t savedNursery = vm->nurseryPtr;
    uint64_t objVal = CH_ETAG_UNDEFINED;
    if (!ch_new_object_fast(vm, 4u, &objVal)) return 0;
    for (uint32_t i = 0u; i < n; i++) {
        if (!ch_set_elem_fast(vm, objVal, keys[i], vals[i])) {
            vm->nurseryPtr = savedNursery;
            return 0;
        }
    }
    *out = objVal;
    return 1;
}

static __attribute__((noinline)) int ch_interp_str_replace_all(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || argc < 2u || !ch_is_string(thisVal) || !ch_is_string(args[0]) || !ch_is_string(args[1])) {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    const uint8_t *s, *pat, *rep;
    uint32_t sLen, patLen, repLen;
    if (!ch_interp_ascii_bytes(cage, thisVal, &s, &sLen) ||
        !ch_interp_ascii_bytes(cage, args[0], &pat, &patLen) ||
        !ch_interp_ascii_bytes(cage, args[1], &rep, &repLen)) {
        return ch_str_call_replace_all_non_ascii(vm, thisVal, args, argc, out);
    }
    if (patLen == 0u) return 0;
    if (repLen > 0u && memchr(rep, '$', repLen) != NULL) return 0;

    uint32_t count = 0u;
    uint32_t pos = 0u;
    while (pos + patLen <= sLen) {
        const uint8_t *hit = (const uint8_t *)ch_memmem(s + pos, sLen - pos, pat, patLen);
        if (hit == NULL) break;
        count++;
        pos = (uint32_t)(hit - s) + patLen;
    }
    if (count == 0u) {
        *out = thisVal;
        return 1;
    }
    const uint64_t outLen64 = (uint64_t)sLen - (uint64_t)count * (uint64_t)patLen + (uint64_t)count * (uint64_t)repLen;
    if (outLen64 > 1024u * 1024u) return 0;
    const uint32_t outLen = (uint32_t)outLen64;
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)outLen + 7u) & ~(size_t)7u);
    const uint32_t dstOff = vm->nurseryPtr;
    if (dstOff + sz > vm->nurseryEnd || dstOff + sz < dstOff) return 0;
    vm->nurseryPtr = dstOff + sz;

    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0u, outLen }, 0u, 0u };
    memcpy(cage + dstOff, &hdr, sizeof(hdr));
    uint8_t *dst = cage + dstOff + sizeof(ChStringInlineCell);
    uint32_t w = 0u;
    pos = 0u;
    while (pos + patLen <= sLen) {
        const uint8_t *hit = (const uint8_t *)ch_memmem(s + pos, sLen - pos, pat, patLen);
        if (hit == NULL) break;
        const uint32_t seg = (uint32_t)(hit - (s + pos));
        if (seg > 0u) { memcpy(dst + w, s + pos, seg); w += seg; }
        if (repLen > 0u) { memcpy(dst + w, rep, repLen); w += repLen; }
        pos += seg + patLen;
    }
    if (pos < sLen) {
        memcpy(dst + w, s + pos, sLen - pos);
    }
    *out = CH_PTAG_STRING | (uint64_t)dstOff;
    return 1;
}

static __attribute__((noinline)) int ch_interp_str_pad(
    ChVmState *vm, int isStart, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_string(thisVal)) return 0;
    uint8_t *cage = vm->cageBase;
    const uint8_t *s;
    uint32_t sLen;
    if (!ch_interp_ascii_bytes(cage, thisVal, &s, &sLen)) {
        return ch_str_call_pad_non_ascii(vm, isStart, thisVal, args, argc, out);
    }
    if (argc == 0u || args[0] == CH_ETAG_UNDEFINED) {
        *out = thisVal;
        return 1;
    }
    if (!ch_is_number(args[0])) return 0;
    const double td = ch_u64_to_f64(args[0]);
    if (isnan(td) || trunc(td) <= (double)sLen) {
        *out = thisVal;
        return 1;
    }
    if (td > 65536.0) return 0;
    const uint32_t targetLen = (uint32_t)td;
    const uint8_t space = (uint8_t)' ';
    const uint8_t *fill = &space;
    uint32_t fillLen = 1u;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_string(args[1])) return 0;
        if (!ch_interp_ascii_bytes(cage, args[1], &fill, &fillLen)) {
            return ch_str_call_pad_non_ascii(vm, isStart, thisVal, args, argc, out);
        }
        if (fillLen == 0u) {
            *out = thisVal;
            return 1;
        }
    }
    const uint32_t padLen = targetLen - sLen;
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)targetLen + 7u) & ~(size_t)7u);
    const uint32_t dstOff = vm->nurseryPtr;
    if (dstOff + sz > vm->nurseryEnd || dstOff + sz < dstOff) return 0;
    vm->nurseryPtr = dstOff + sz;

    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0u, targetLen }, 0u, 0u };
    memcpy(cage + dstOff, &hdr, sizeof(hdr));
    uint8_t *dst = cage + dstOff + sizeof(ChStringInlineCell);
    uint8_t *padDst = isStart ? dst : (dst + sLen);
    if (fillLen == 1u) {
        memset(padDst, fill[0], padLen);
    } else {
        uint32_t w = 0u;
        while (w < padLen) {
            const uint32_t chunk = (padLen - w < fillLen) ? (padLen - w) : fillLen;
            memcpy(padDst + w, fill, chunk);
            w += chunk;
        }
    }
    if (sLen > 0u) {
        memcpy(isStart ? (dst + padLen) : dst, s, sLen);
    }
    *out = CH_PTAG_STRING | (uint64_t)dstOff;
    return 1;
}

static inline int ch_interp_for_in_has(const ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t *out) {
    if (!ch_is_string(keyVal)) return 0;
    uint64_t cachedKeys = CH_ETAG_UNDEFINED;
    if (!ch_for_in_cache_lookup(vm, objVal, &cachedKeys)) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = ch_as_ptr(cachedKeys);
    if (arrOff == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || ac.header.aux != CH_ELEM_PACKED_SV || ac.storage == 0u) return 0;
    const uint32_t len = ac.header.extra;
    ChSmallValueArrayCell sc;
    memcpy(&sc, cage + ac.storage, sizeof(sc));
    if (sc.len < len) return 0;
    const uint32_t keySv = CH_STAG_STRING | ch_as_ptr(keyVal);
    const uint32_t *slots = (const uint32_t *)(cage + ac.storage + sizeof(ChSmallValueArrayCell));
    for (uint32_t i = 0u; i < len; i++) {
        if (slots[i] == keySv) {
            *out = CH_ETAG_TRUE;
            return 1;
        }
    }
    return 0;
}

static int ch_interp_call_builtin(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);

static __attribute__((noinline)) int ch_interp_apply_builtin_list(
    ChVmState *vm, uint32_t targetKind, uint64_t thisArg, uint64_t list, uint64_t *out
) {
    uint64_t buf[128];
    uint32_t n = 0;
    if (!ch_interp_list_elems(vm, list, buf, 128u, &n)) return 0;
    return ch_interp_call_builtin(vm, targetKind, thisArg, buf, n, out);
}

/* Cold verifier for vm->regExpPristineEpoch: checks RegExp.prototype pristine shape and
 * unmodified default `exec` (and optionally `[Symbol.replace]`) native method slots once per
 * picEpoch. Every mutation to RegExp.prototype (property write, defineProperty, delete,
 * accessor define, realm switch) bumps vm->picEpoch or sets vm->regExpProtoMutated = 1. */
static CH_NOINLINE int ch_regexp_verify_pristine(ChVmState *vm, int needReplace) {
    const uint8_t *cage = vm->cageBase;
    if (vm->regExpFastCache == NULL || vm->regExpCacheEpoch != vm->majorGCs ||
        vm->regExpProtoMutated != 0u || vm->regExpProtoPristineShape == 0u ||
        vm->regexpProto == 0u || vm->regExpShapeId == 0u ||
        vm->regExpProtoExecSlot == UINT32_MAX || vm->defaultRegExpExecNativeId == UINT32_MAX) {
        return 0;
    }
    if (needReplace && (vm->regExpProtoReplaceSlot == UINT32_MAX || vm->defaultRegExpReplaceNativeId == UINT32_MAX)) {
        return 0;
    }
    ChObjectCell rpObj;
    memcpy(&rpObj, cage + vm->regexpProto, sizeof(rpObj));
    if (rpObj.header.extra != vm->regExpProtoPristineShape) return 0;
    const uint32_t checkSlots[2] = { vm->regExpProtoExecSlot, vm->regExpProtoReplaceSlot };
    const uint32_t wantIds[2] = { vm->defaultRegExpExecNativeId, vm->defaultRegExpReplaceNativeId };
    const int nCheck = needReplace ? 2 : 1;
    for (int k = 0; k < nCheck; k++) {
        uint32_t sv = 0u;
        const uint32_t sl = checkSlots[k];
        if (sl < rpObj.header.aux) {
            memcpy(&sv, cage + vm->regexpProto + sizeof(ChObjectCell) + (size_t)sl * 4u, 4);
        } else {
            if (rpObj.overflow == 0u) return 0;
            uint32_t ovfLen = 0u;
            memcpy(&ovfLen, cage + rpObj.overflow + offsetof(ChSmallValueArrayCell, len), 4);
            const uint32_t oi = sl - rpObj.header.aux;
            if (oi >= ovfLen) return 0;
            memcpy(&sv, cage + rpObj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
        }
        if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT) return 0;
        const uint32_t fnOff = sv & ~7u;
        if (fnOff == 0u) return 0;
        ChCellHeader fh;
        memcpy(&fh, cage + fnOff, sizeof(fh));
        if (fh.kind != CH_CELL_NATIVE_FN || (fh.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
            fh.extra != wantIds[k]) {
            return 0;
        }
    }
    const uint32_t epBits = vm->picEpoch << 2;
    const uint32_t prev = ((vm->regExpPristineEpoch & ~3u) == epBits) ? (vm->regExpPristineEpoch & 3u) : 0u;
    vm->regExpPristineEpoch = epBits | prev | (needReplace ? 3u : 1u);
    return 1;
}

static __attribute__((noinline)) int ch_interp_regexp_exec_materialize(
    ChVmState *vm,
    const ChRegex *nre,
    uint32_t rxOff,
    uint32_t strOff,
    const uint8_t *sPtr,
    uint32_t sLen,
    size_t startIdx,
    int isGlobal,
    int isSticky,
    uint32_t numRanges,
    uint64_t *out
) {
    int32_t caps[CH_RE_MAX_CAPTURES * 2];
    const int32_t rc = ch_re_exec_ascii(
        nre, sPtr, (size_t)sLen, startIdx, isSticky ? 1 : 0,
        caps, (int32_t)(numRanges * 2u), 0
    );
    if (rc == 0) {
        if (isGlobal || isSticky) {
            const uint32_t zeroSv = CH_STAG_SMI;
            memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
        }
        *out = CH_ETAG_NULL;
        return 1;
    }
    if (rc != 1 || caps[0] < 0 || caps[1] < caps[0]) return 0;
    const uint32_t stCap = numRanges < 4u ? 4u : numRanges;
    const uint32_t stBytes = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)stCap * 4u + 7u) & ~7u);
    const uint32_t arrBytes = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);
    const uint32_t expBytes = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    uint32_t subBytes = 0;
    const uint64_t *asciiTab = vm->asciiCharStrings;
    for (uint32_t i = 0; i < numRanges; i++) {
        const int32_t cs = caps[i * 2u];
        const int32_t ce = caps[i * 2u + 1u];
        if (cs < 0 || ce < cs) continue;
        const uint32_t sl = (uint32_t)(ce - cs);
        if (sl == 0 && vm->regExpEmptyStrOff != 0) continue;
        if (sl == 1 && asciiTab != NULL && sPtr[cs] < 128u && asciiTab[sPtr[cs]] != 0) continue;
        subBytes += (uint32_t)((sizeof(ChStringInlineCell) + (size_t)sl + 7u) & ~7u);
    }
    const uint32_t totalBytes = stBytes + arrBytes + expBytes + subBytes;
    const uint32_t baseOff = vm->nurseryPtr;
    if (__builtin_expect(baseOff + totalBytes > vm->nurseryEnd || baseOff + totalBytes < baseOff, 0)) {
        return 0;
    }
    vm->nurseryPtr = baseOff + totalBytes;
    if (isGlobal || isSticky) {
        const uint32_t endSv = ((uint32_t)caps[1] << 3) | CH_STAG_SMI;
        memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &endSv, 4);
    }
    uint8_t *wCage = vm->cageBase;
    const uint32_t stOff = baseOff;
    const uint32_t arrOff = stOff + stBytes;
    const uint32_t expOff = arrOff + arrBytes;
    uint32_t curSub = expOff + expBytes;
    ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, 0, 0, stCap }, numRanges, expOff };
    memcpy(wCage + stOff, &sa, sizeof(sa));
    uint32_t capSvs[CH_RE_MAX_CAPTURES];
    for (uint32_t i = 0; i < numRanges; i++) {
        const int32_t cs = caps[i * 2u];
        const int32_t ce = caps[i * 2u + 1u];
        if (cs < 0 || ce < cs) {
            capSvs[i] = CH_SV_UNDEFINED;
        } else {
            const uint32_t sl = (uint32_t)(ce - cs);
            if (sl == 0 && vm->regExpEmptyStrOff != 0) {
                capSvs[i] = vm->regExpEmptyStrOff | CH_STAG_STRING;
            } else if (sl == 1 && asciiTab != NULL && sPtr[cs] < 128u && asciiTab[sPtr[cs]] != 0) {
                capSvs[i] = ((uint32_t)asciiTab[sPtr[cs]]) | CH_STAG_STRING;
            } else {
                ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, sl }, 0, 0 };
                memcpy(wCage + curSub, &sc, sizeof(sc));
                if (sl > 0) memcpy(wCage + curSub + sizeof(ChStringInlineCell), sPtr + cs, (size_t)sl);
                capSvs[i] = curSub | CH_STAG_STRING;
                curSub += (uint32_t)((sizeof(ChStringInlineCell) + (size_t)sl + 7u) & ~7u);
            }
        }
    }
    memcpy(wCage + stOff + sizeof(ChSmallValueArrayCell), capSvs, (size_t)numRanges * 4u);
    for (uint32_t i = numRanges; i < stCap; i++) {
        const uint32_t emp = CH_SV_EMPTY;
        memcpy(wCage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, &emp, 4);
    }
    ChArrayCell ac = { { CH_CELL_ARRAY, CH_FLAG_ARRAY_HAS_PROPS, CH_ELEM_PACKED_SV, numRanges }, stOff, vm->arrayProto };
    memcpy(wCage + arrOff, &ac, sizeof(ac));
    ChObjectCell expCell = { { CH_CELL_OBJECT, 0, 4u, vm->regExpResultExpandoShapeId }, 0, 0 };
    memcpy(wCage + expOff, &expCell, sizeof(expCell));
    const uint32_t expSlots[4] = {
        ((uint32_t)caps[0] << 3) | CH_STAG_SMI,
        strOff | CH_STAG_STRING,
        CH_SV_UNDEFINED,
        CH_SV_EMPTY
    };
    memcpy(wCage + expOff + sizeof(ChObjectCell), expSlots, sizeof(expSlots));
    *out = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

static __attribute__((always_inline)) inline void ch_regexp_reset_last_index(ChVmState *vm, uint32_t rxOff) {
    const uint32_t zeroSv = CH_STAG_SMI;
    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
}

/* `test` and `exec` on a string that is not ASCII. The caller has checked the RegExp and the string
 * cell. C does the cases that need no code unit offsets and no result array: `exec` without a match,
 * and `test` when the RegExp does not use lastIndex. */
static CH_NOINLINE int ch_interp_regexp_test_exec_wtf8(
    ChVmState *vm, int isExec, uint32_t rxOff, const ChRegExpFastEntry *entry, uint32_t strOff,
    int32_t lastIndex, uint64_t *out
) {
    const ChRegex *re = (const ChRegex *)entry->nativeRegex;
    const int usesLastIndex = (entry->flagsRaw & (CH_RE_FLAG_GLOBAL | CH_RE_FLAG_STICKY)) != 0;
    if ((usesLastIndex && lastIndex != 0) || ch_re_is_utf8_safe(re) == 0) return 0;
    ChCellHeader sh;
    memcpy(&sh, vm->cageBase + strOff, sizeof(sh));
    const uint8_t *s = NULL;
    if (!ch_string_cell_bytes(vm->cageBase, strOff, &sh, &s)) return 0;
    const int32_t rc = ch_re_has_match(re, s, (size_t)sh.extra, CH_RE_SUBJECT_WTF8, 0u,
                                       (entry->flagsRaw & CH_RE_FLAG_STICKY) != 0, 0);
    if (rc < 0 || (rc == 1 && (isExec || usesLastIndex))) return 0;
    if (usesLastIndex) ch_regexp_reset_last_index(vm, rxOff);
    *out = rc == 1 ? CH_ETAG_TRUE : isExec ? CH_ETAG_NULL : CH_ETAG_FALSE;
    return 1;
}

static __attribute__((always_inline)) inline int ch_interp_regexp_test_exec_core(
    ChVmState *vm, int isExec, int discardResult, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    const uint8_t *cage = vm->cageBase;
    if (argc < 1u || !ch_is_string(args[0]) || !ch_is_object(thisVal)) return 0;
    if (__builtin_expect((vm->regExpPristineEpoch & ~2u) != ((vm->picEpoch << 2) | 1u) ||
                         vm->regExpCacheEpoch != vm->majorGCs ||
                         vm->regExpProtoMutated != 0u, 0)) {
        if (!ch_regexp_verify_pristine(vm, 0)) return 0;
    }
    const uint32_t rxOff = ch_as_ptr(thisVal);
    const uint32_t strOff = ch_as_ptr(args[0]);
    if (rxOff == 0 || strOff == 0) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + rxOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->regExpShapeId ||
        oc.proto != vm->regexpProto || (oc.header.flags & CH_FLAG_FROZEN) != 0 ||
        oc.header.aux < 4u) {
        return 0;
    }
    /* Read pristine RegExp slots: [0]=source, [1]=flags, [2]=lastIndex, [3]=cache hint */
    uint32_t rxSlots[4];
    memcpy(rxSlots, cage + rxOff + sizeof(ChObjectCell), sizeof(rxSlots));
    if ((rxSlots[0] & CH_STAG_MASK) != CH_STAG_STRING) return 0;
    const uint32_t patOff = rxSlots[0] & ~7u;
    const uint32_t flgOff = ((rxSlots[1] & CH_STAG_MASK) == CH_STAG_STRING) ? (rxSlots[1] & ~7u) : 0u;
    /* ToLength(lastIndex) is always observable in RegExpBuiltinExec; require SMI */
    if ((rxSlots[2] & CH_STAG_MASK) != CH_STAG_SMI) return 0;
    int32_t liVal = (int32_t)rxSlots[2] >> 3;
    if (liVal < 0) liVal = 0;
    const ChRegExpFastEntry *reEntry = ch_regexp_fast_lookup_rx(vm, rxOff, rxSlots, patOff, flgOff);
    if (reEntry == NULL) return 0;
    const uint32_t flagsRaw = reEntry->flagsRaw;
    if (isExec && (flagsRaw & CH_RE_FLAG_HAS_INDICES) != 0) return 0;
    /* Read ASCII input string bytes */
    ChCellHeader sh;
    memcpy(&sh, cage + strOff, sizeof(sh));
    if (__builtin_expect((sh.flags & CH_FLAG_ASCII) == 0, 0)) {
        return ch_interp_regexp_test_exec_wtf8(vm, isExec, rxOff, reEntry, strOff, liVal, out);
    }
    const uint32_t sLen = sh.extra;
    if (sLen > 0x0fffffffu) return 0;
    const uint8_t *sPtr = NULL;
    if (sh.kind == CH_CELL_STRING_INLINE) {
        sPtr = cage + strOff + sizeof(ChStringInlineCell);
    } else if (sh.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + strOff, sizeof(ext));
        sPtr = ext.ptr;
    } else {
        return 0;
    }
    if (sLen > 0 && sPtr == NULL) return 0;
    const int isGlobal = (flagsRaw & CH_RE_FLAG_GLOBAL) != 0;
    const int isSticky = (flagsRaw & CH_RE_FLAG_STICKY) != 0;
    size_t startIdx = 0;
    if (isGlobal || isSticky) {
        if ((uint32_t)liVal > sLen) {
            const uint32_t zeroSv = CH_STAG_SMI;
            memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
            *out = isExec ? CH_ETAG_NULL : CH_ETAG_FALSE;
            return 1;
        }
        startIdx = (size_t)(uint32_t)liVal;
    }
    const ChRegex *nre = (const ChRegex *)reEntry->nativeRegex;
    const uint8_t fmKind = reEntry->fastMatchKind;
    if (!isExec) {
        if (fmKind == CH_RE_INLINE_ALWAYS_EMPTY && !isGlobal && !isSticky) {
            *out = CH_ETAG_TRUE;
            return 1;
        }
        if (fmKind == CH_RE_INLINE_BOL_LIT) {
            const uint32_t fl = reEntry->fastLitLen;
            const int matched = (startIdx == 0u && sLen >= fl &&
                (fl == 1u ? (sPtr[0] == reEntry->fastLit[0])
                 : fl == 2u ? (sPtr[0] == reEntry->fastLit[0] && sPtr[1] == reEntry->fastLit[1])
                 : (memcmp(sPtr, reEntry->fastLit, fl) == 0)));
            if (isGlobal || isSticky) {
                const uint32_t liSv = matched ? ((fl << 3) | CH_STAG_SMI) : CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &liSv, 4);
            }
            *out = matched ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        if (fmKind == CH_RE_INLINE_BYTE_LIT) {
            const uint8_t b0 = reEntry->fastLit[0];
            int matched = 0;
            uint32_t mEnd = 0u;
            if (isSticky) {
                if (startIdx < sLen && sPtr[startIdx] == b0) {
                    matched = 1;
                    mEnd = (uint32_t)(startIdx + 1u);
                }
            } else if (startIdx < sLen) {
                const uint8_t *hit = (const uint8_t *)memchr(sPtr + startIdx, b0, (size_t)sLen - startIdx);
                if (hit != NULL) {
                    matched = 1;
                    mEnd = (uint32_t)((size_t)(hit - sPtr) + 1u);
                }
            }
            if (isGlobal || isSticky) {
                const uint32_t liSv = matched ? ((mEnd << 3) | CH_STAG_SMI) : CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &liSv, 4);
            }
            *out = matched ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        int32_t matchEnd = 0;
        const int32_t rc = ch_re_test_ascii(
            nre, sPtr, (size_t)sLen, startIdx, isSticky ? 1 : 0,
            NULL, (isGlobal || isSticky) ? &matchEnd : NULL, 0
        );
        if (rc == 0) {
            if (isGlobal || isSticky) {
                const uint32_t zeroSv = CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
            }
            *out = CH_ETAG_FALSE;
            return 1;
        }
        if (rc == 1) {
            if (isGlobal || isSticky) {
                const uint32_t endSv = ((uint32_t)matchEnd << 3) | CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &endSv, 4);
            }
            *out = CH_ETAG_TRUE;
            return 1;
        }
        return 0;
    }
    /* RegExp.prototype.exec ASCII fast path */
    if (vm->gcStress != 0 || vm->regExpResultExpandoShapeId == 0 || vm->arrayProto == 0) return 0;
    const uint32_t numRanges = reEntry->numRanges;
    if (numRanges == 0 || numRanges > CH_RE_MAX_CAPTURES) return 0;
    if (discardResult) {
        const uint32_t stCap = numRanges < 4u ? 4u : numRanges;
        const uint64_t stBytes = (uint64_t)((sizeof(ChSmallValueArrayCell) + (size_t)stCap * 4u + 7u) & ~7u);
        const uint64_t arrBytes = (uint64_t)((sizeof(ChArrayCell) + 7u) & ~7u);
        const uint64_t expBytes = (uint64_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
        const uint32_t avail = vm->nurseryEnd >= vm->nurseryPtr ? (vm->nurseryEnd - vm->nurseryPtr) : 0u;
        const uint64_t maxSpanBytes = stBytes + arrBytes + expBytes +
            (uint64_t)numRanges * (sizeof(ChStringInlineCell) + (uint64_t)sLen + 7u);
        if (maxSpanBytes <= (uint64_t)avail) {
            if (fmKind == CH_RE_INLINE_ALWAYS_EMPTY && !isGlobal && !isSticky) {
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            if (fmKind == CH_RE_INLINE_BOL_LIT) {
                const uint32_t fl = reEntry->fastLitLen;
                const int matched = (startIdx == 0u && sLen >= fl &&
                    (fl == 1u ? (sPtr[0] == reEntry->fastLit[0])
                     : fl == 2u ? (sPtr[0] == reEntry->fastLit[0] && sPtr[1] == reEntry->fastLit[1])
                     : (memcmp(sPtr, reEntry->fastLit, fl) == 0)));
                if (isGlobal || isSticky) {
                    const uint32_t liSv = matched ? ((fl << 3) | CH_STAG_SMI) : CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &liSv, 4);
                }
                *out = matched ? CH_ETAG_UNDEFINED : CH_ETAG_NULL;
                return 1;
            }
            if (fmKind == CH_RE_INLINE_BYTE_LIT) {
                const uint8_t b0 = reEntry->fastLit[0];
                int matched = 0;
                uint32_t mEnd = 0u;
                if (isSticky) {
                    if (startIdx < sLen && sPtr[startIdx] == b0) {
                        matched = 1;
                        mEnd = (uint32_t)(startIdx + 1u);
                    }
                } else if (startIdx < sLen) {
                    const uint8_t *hit = (const uint8_t *)memchr(sPtr + startIdx, b0, (size_t)sLen - startIdx);
                    if (hit != NULL) {
                        matched = 1;
                        mEnd = (uint32_t)((size_t)(hit - sPtr) + 1u);
                    }
                }
                if (isGlobal || isSticky) {
                    const uint32_t liSv = matched ? ((mEnd << 3) | CH_STAG_SMI) : CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &liSv, 4);
                }
                *out = matched ? CH_ETAG_UNDEFINED : CH_ETAG_NULL;
                return 1;
            }
        }
        if (!isGlobal && !isSticky && maxSpanBytes <= (uint64_t)avail) {
            /* Pass NULL out_start/out_end so ch_re_test_ascii hits the pure O(N) DFA fast path. */
            const int32_t rc = ch_re_test_ascii(nre, sPtr, (size_t)sLen, startIdx, 0, NULL, NULL, 0);
            if (rc == 0) {
                *out = CH_ETAG_NULL;
                return 1;
            }
            if (rc == 1) {
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
            return 0;
        }
        int32_t matchStart = 0;
        int32_t matchEnd = 0;
        const int32_t rc = ch_re_test_ascii(
            nre, sPtr, (size_t)sLen, startIdx, isSticky ? 1 : 0,
            maxSpanBytes <= (uint64_t)avail ? NULL : &matchStart,
            &matchEnd, 0
        );
        if (rc == 0) {
            if (isGlobal || isSticky) {
                const uint32_t zeroSv = CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
            }
            *out = CH_ETAG_NULL;
            return 1;
        }
        if (rc == 1) {
            int fits = (maxSpanBytes <= (uint64_t)avail);
            if (!fits && matchStart >= 0 && matchEnd >= matchStart) {
                const uint64_t matchSpan = (uint64_t)(uint32_t)(matchEnd - matchStart);
                const uint64_t worstTotal = stBytes + arrBytes + expBytes +
                    (uint64_t)numRanges * (sizeof(ChStringInlineCell) + matchSpan + 7u);
                fits = (worstTotal <= (uint64_t)avail);
            }
            if (fits) {
                if (isGlobal || isSticky) {
                    const uint32_t endSv = ((uint32_t)matchEnd << 3) | CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &endSv, 4);
                }
                *out = CH_ETAG_UNDEFINED;
                return 1;
            }
        }
        return 0;
    }
    return ch_interp_regexp_exec_materialize(
        vm, nre, rxOff, strOff, sPtr, sLen, startIdx, isGlobal, isSticky, numRanges, out
    );
}

static __attribute__((noinline)) int ch_interp_regexp_test_exec_ex(
    ChVmState *vm, int isExec, int discardResult, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    return ch_interp_regexp_test_exec_core(vm, isExec, discardResult, thisVal, args, argc, out);
}

static int ch_interp_regexp_test_exec(
    ChVmState *vm, int isExec, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    return ch_interp_regexp_test_exec_ex(vm, isExec, 0, thisVal, args, argc, out);
}

static __attribute__((noinline)) int ch_interp_str_replace_regexp_materialize(
    ChVmState *vm,
    const ChRegex *nre,
    uint32_t rxOff,
    uint64_t thisVal,
    const uint8_t *sPtr,
    uint32_t sLen,
    int sIsAscii,
    const uint8_t *rPtr,
    uint32_t rLen,
    int rIsAscii,
    size_t startIdx,
    int isGlobal,
    int isSticky,
    uint64_t *out
) {
    uint8_t inlineBuf[1024];
    uint8_t *outBuf = NULL;
    size_t outLen = 0;
    int32_t outHeap = 0;
    int32_t outMatched = 0;
    int32_t outLastIdx = 0;
    const int32_t rc = sIsAscii
        ? ch_re_replace_ascii(
            nre, sPtr, (size_t)sLen, startIdx, isGlobal ? 1 : 0, isSticky ? 1 : 0,
            rPtr, (size_t)rLen, inlineBuf, sizeof(inlineBuf),
            &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0)
        : ch_re_replace_utf8(
            nre, sPtr, (size_t)sLen, startIdx, isGlobal ? 1 : 0, isSticky ? 1 : 0,
            rPtr, (size_t)rLen, inlineBuf, sizeof(inlineBuf),
            &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0);
    if (rc != 0) {
        if (outHeap != 0 && outBuf != NULL) free(outBuf);
        return 0;
    }
    if (outMatched == 0) {
        if (outHeap != 0 && outBuf != NULL) free(outBuf);
        if (isGlobal || isSticky) {
            const uint32_t zeroSv = CH_STAG_SMI;
            memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
        }
        *out = thisVal;
        return 1;
    }
    if (outLen > 0x0fffffffu) {
        if (outHeap != 0 && outBuf != NULL) free(outBuf);
        return 0;
    }
    uint64_t resStr = 0;
    if (outLen == 0 && vm->regExpEmptyStrOff != 0) {
        resStr = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
    } else if (outLen == 1 && outBuf != NULL && outBuf[0] < 128u &&
               vm->asciiCharStrings != NULL && vm->asciiCharStrings[outBuf[0]] != 0) {
        resStr = vm->asciiCharStrings[outBuf[0]];
    } else {
        const uint32_t cellSize = (uint32_t)((sizeof(ChStringInlineCell) + outLen + 7u) & ~7u);
        const uint32_t dstOff = vm->nurseryPtr;
        if (__builtin_expect(dstOff + cellSize > vm->nurseryEnd || dstOff + cellSize < dstOff, 0)) {
            if (outHeap != 0 && outBuf != NULL) free(outBuf);
            return 0;
        }
        vm->nurseryPtr = dstOff + cellSize;
        uint8_t *wCage = vm->cageBase;
        const uint8_t strFlags = (sIsAscii && rIsAscii) ? CH_FLAG_ASCII : 0u;
        ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, strFlags, 0, (uint32_t)outLen }, 0, 0 };
        memcpy(wCage + dstOff, &sc, sizeof(sc));
        if (outLen > 0 && outBuf != NULL) {
            memcpy(wCage + dstOff + sizeof(ChStringInlineCell), outBuf, outLen);
        }
        resStr = CH_PTAG_STRING | (uint64_t)dstOff;
    }
    if (outHeap != 0 && outBuf != NULL) free(outBuf);
    if (isGlobal) {
        const uint32_t zeroSv = CH_STAG_SMI;
        memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
    } else if (isSticky) {
        const uint32_t endSv = ((uint32_t)outLastIdx << 3) | CH_STAG_SMI;
        memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &endSv, 4);
    }
    *out = resStr;
    return 1;
}

/* The receiver and the RegExp of `str.replace(regexp, x)`. */
typedef struct {
    const ChRegExpFastEntry *entry;
    const ChRegex *re;
    const uint8_t *s;
    size_t start;
    uint32_t rxOff;
    uint32_t sLen;
    uint8_t sIsAscii;
    uint8_t isGlobal;
    uint8_t isSticky;
    uint8_t startPastEnd; /* sticky and lastIndex > length: no match */
} ChReplaceSubject;

/* 1 when `rxArg` is a RegExp without changes that C can run on the string `thisVal`. */
static __attribute__((always_inline)) inline int ch_replace_prepare(
    ChVmState *vm, uint64_t thisVal, uint64_t rxArg, ChReplaceSubject *q
) {
    const uint8_t *cage = vm->cageBase;
    if (__builtin_expect(vm->regExpPristineEpoch != ((vm->picEpoch << 2) | 3u) ||
                         vm->regExpCacheEpoch != vm->majorGCs ||
                         vm->regExpProtoMutated != 0u, 0)) {
        if (!ch_regexp_verify_pristine(vm, 1)) return 0;
    }
    const uint32_t rxOff = ch_as_ptr(rxArg);
    const uint32_t strOff = ch_as_ptr(thisVal);
    if (rxOff == 0 || strOff == 0) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + rxOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->regExpShapeId ||
        oc.proto != vm->regexpProto || (oc.header.flags & CH_FLAG_FROZEN) != 0 ||
        oc.header.aux < 4u) {
        return 0;
    }
    uint32_t rxSlots[4];
    memcpy(rxSlots, cage + rxOff + sizeof(ChObjectCell), sizeof(rxSlots));
    if ((rxSlots[0] & CH_STAG_MASK) != CH_STAG_STRING) return 0;
    const uint32_t patOff = rxSlots[0] & ~7u;
    const uint32_t flgOff = ((rxSlots[1] & CH_STAG_MASK) == CH_STAG_STRING) ? (rxSlots[1] & ~7u) : 0u;
    const ChRegExpFastEntry *reEntry = ch_regexp_fast_lookup_rx(vm, rxOff, rxSlots, patOff, flgOff);
    if (reEntry == NULL) return 0;
    q->entry = reEntry;
    q->re = (const ChRegex *)reEntry->nativeRegex;
    q->rxOff = rxOff;
    q->isGlobal = (reEntry->flagsRaw & CH_RE_FLAG_GLOBAL) != 0;
    q->isSticky = (reEntry->flagsRaw & CH_RE_FLAG_STICKY) != 0;
    if (!q->isGlobal && (rxSlots[2] & CH_STAG_MASK) != CH_STAG_SMI) return 0;
    ChCellHeader sh;
    memcpy(&sh, cage + strOff, sizeof(sh));
    q->sIsAscii = (sh.flags & CH_FLAG_ASCII) != 0;
    q->sLen = sh.extra;
    if (!q->sIsAscii && ch_re_is_utf8_safe(q->re) == 0) return 0;
    if (!ch_string_cell_bytes(cage, strOff, &sh, &q->s)) return 0;
    q->start = 0;
    q->startPastEnd = 0;
    if (!q->isGlobal && q->isSticky) {
        int32_t liVal = (int32_t)rxSlots[2] >> 3;
        if (liVal < 0) liVal = 0;
        if (!q->sIsAscii && liVal > 0) return 0;
        q->start = (size_t)(uint32_t)liVal;
        q->startPastEnd = (uint32_t)liVal > q->sLen;
    }
    return 1;
}

/* `str.replace(regexp, fn)` when the string has no match: the function does not run. */
static __attribute__((noinline)) int ch_interp_str_replace_regexp_fn(
    ChVmState *vm, uint64_t thisVal, uint64_t rxArg, uint64_t *out
) {
    ChReplaceSubject q;
    if (!ch_replace_prepare(vm, thisVal, rxArg, &q)) return 0;
    if (!q.startPastEnd &&
        ch_re_has_match(q.re, q.s, (size_t)q.sLen, q.sIsAscii ? CH_RE_SUBJECT_ASCII : CH_RE_SUBJECT_WTF8,
                        q.start, q.isSticky, 0) != 0) {
        return 0;
    }
    if (q.isGlobal || q.isSticky) ch_regexp_reset_last_index(vm, q.rxOff);
    *out = thisVal;
    return 1;
}

static __attribute__((always_inline)) inline int ch_interp_str_replace_regexp_ex(
    ChVmState *vm, int discardResult, uint64_t thisVal, uint64_t rxArg, uint64_t repArg, uint64_t *out
) {
    ChReplaceSubject q;
    if (!ch_replace_prepare(vm, thisVal, rxArg, &q)) return 0;
    const uint32_t repOff = ch_as_ptr(repArg);
    if (repOff == 0) return 0;
    ChCellHeader rh;
    memcpy(&rh, vm->cageBase + repOff, sizeof(rh));
    const int rIsAscii = (rh.flags & CH_FLAG_ASCII) != 0;
    const uint32_t rLen = rh.extra;
    const uint8_t *rPtr = NULL;
    if (!ch_string_cell_bytes(vm->cageBase, repOff, &rh, &rPtr)) return 0;
    const ChRegExpFastEntry *reEntry = q.entry;
    const ChRegex *nre = q.re;
    const uint32_t rxOff = q.rxOff;
    const int isGlobal = q.isGlobal;
    const int isSticky = q.isSticky;
    const int sIsAscii = q.sIsAscii;
    const uint32_t sLen = q.sLen;
    const uint8_t *sPtr = q.s;
    const size_t startIdx = q.start;
    if (q.startPastEnd) {
        ch_regexp_reset_last_index(vm, rxOff);
        *out = thisVal;
        return 1;
    }
    if (discardResult && sIsAscii && rIsAscii && (rLen == 0u || memchr(rPtr, '$', (size_t)rLen) == NULL)) {
        const uint32_t avail = vm->nurseryEnd >= vm->nurseryPtr ? (vm->nurseryEnd - vm->nurseryPtr) : 0u;
        const uint8_t fmKind = reEntry->fastMatchKind;
        if (isGlobal && !isSticky && rLen == 0u) {
            if (fmKind == CH_RE_INLINE_TRIM_WS) {
                uint32_t lead = 0u;
                while (lead < sLen) {
                    const uint8_t c = sPtr[lead];
                    if (c != ' ' && (uint8_t)(c - 9u) > 4u) break;
                    lead++;
                }
                uint32_t tail = sLen;
                while (tail > lead) {
                    const uint8_t c = sPtr[tail - 1u];
                    if (c != ' ' && (uint8_t)(c - 9u) > 4u) break;
                    tail--;
                }
                if (reEntry->fastLitLen >= 1u && lead == 0u && tail == sLen) {
                    const uint32_t zeroSv = CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                const uint32_t discLen = tail - lead;
                const uint64_t needCell = discLen <= 1u ? 0u : (((uint64_t)sizeof(ChStringInlineCell) + (uint64_t)discLen + 7u) & ~(uint64_t)7u);
                if (needCell <= (uint64_t)avail) {
                    const uint32_t zeroSv = CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                return 0;
            }
            if (fmKind == CH_RE_INLINE_BYTE_LIT) {
                const uint8_t b0 = reEntry->fastLit[0];
                uint32_t matches = 0u;
                size_t pos = 0u;
                while (pos < (size_t)sLen) {
                    const uint8_t *hit = (const uint8_t *)memchr(sPtr + pos, b0, (size_t)sLen - pos);
                    if (hit == NULL) break;
                    matches++;
                    pos = (size_t)(hit - sPtr) + 1u;
                }
                if (matches == 0u) {
                    const uint32_t zeroSv = CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                const uint32_t discLen = sLen - matches;
                const uint64_t needCell = discLen <= 1u ? 0u : (((uint64_t)sizeof(ChStringInlineCell) + (uint64_t)discLen + 7u) & ~(uint64_t)7u);
                if (needCell <= (uint64_t)avail) {
                    const uint32_t zeroSv = CH_STAG_SMI;
                    memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                return 0;
            }
        }
        if (!isGlobal && !isSticky) {
            const uint64_t maxCell = ((uint64_t)sizeof(ChStringInlineCell) + (uint64_t)sLen + (uint64_t)rLen + 7u) & ~(uint64_t)7u;
            if (maxCell <= (uint64_t)avail) {
                const int32_t trc = ch_re_test_ascii(nre, sPtr, (size_t)sLen, 0u, 0, NULL, NULL, 0);
                if (trc == 0 || trc == 1) {
                    *out = CH_ETAG_UNDEFINED;
                    return 1;
                }
                return 0;
            }
        }
        size_t discLen = 0;
        int32_t discMatched = 0;
        int32_t discLastIdx = 0;
        const int32_t drc = ch_re_replace_discard_ascii(
            nre, sPtr, (size_t)sLen, startIdx, isGlobal ? 1 : 0, isSticky ? 1 : 0,
            (size_t)rLen, &discLen, &discMatched, &discLastIdx, 0
        );
        if (drc != 0) return 0;
        if (discMatched == 0) {
            if (isGlobal || isSticky) {
                const uint32_t zeroSv = CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
            }
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        const uint64_t needCell = discLen <= 1u ? 0u : (((uint64_t)sizeof(ChStringInlineCell) + (uint64_t)discLen + 7u) & ~(uint64_t)7u);
        if (needCell <= (uint64_t)avail) {
            if (isGlobal) {
                const uint32_t zeroSv = CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &zeroSv, 4);
            } else if (isSticky) {
                const uint32_t endSv = ((uint32_t)discLastIdx << 3) | CH_STAG_SMI;
                memcpy(vm->cageBase + rxOff + sizeof(ChObjectCell) + 8u, &endSv, 4);
            }
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        return 0;
    }
    return ch_interp_str_replace_regexp_materialize(
        vm, nre, rxOff, thisVal, sPtr, sLen, sIsAscii, rPtr, rLen, rIsAscii, startIdx, isGlobal, isSticky, out
    );
}

static __attribute__((noinline)) int ch_interp_number_to_fixed(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_number(thisVal)) return 0;
    int digits = 0;
    if (argc > 0u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double da = ch_u64_to_f64(args[0]);
        if (isnan(da)) {
            digits = 0;
        } else if (!isfinite(da)) {
            return 0;
        } else {
            const double dt = trunc(da);
            if (dt < 0.0 || dt > 6.0) return 0;
            digits = (int)dt;
        }
    }
    const double n = ch_u64_to_f64(thisVal);
    if (!isfinite(n)) return 0;
    const int neg = (n < 0.0);
    const double mag = neg ? -n : n;
    if (mag >= 1e11) return 0;
    static const double kPow10[7] = { 1.0, 10.0, 100.0, 1000.0, 10000.0, 100000.0, 1000000.0 };
    const double scaled = mag * kPow10[digits];
    if (scaled >= 1e12) return 0;
    const double fl = floor(scaled);
    const double frac = scaled - fl;
    /* Keep exact parity with Swift fallback near half-way rounding boundaries. */
    if (frac >= 0.499 && frac <= 0.501) return 0;
    uint64_t val = (uint64_t)fl + (frac > 0.5 ? 1ULL : 0ULL);
    char rev[40];
    uint32_t len = 0u;
    if (digits > 0) {
        for (int i = 0; i < digits; i++) {
            rev[len++] = (char)('0' + (val % 10ULL));
            val /= 10ULL;
        }
        rev[len++] = '.';
    }
    if (val == 0ULL) {
        rev[len++] = '0';
    } else {
        while (val > 0ULL) {
            rev[len++] = (char)('0' + (val % 10ULL));
            val /= 10ULL;
        }
    }
    if (neg) rev[len++] = '-';
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    uint8_t *cage = vm->cageBase;
    ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0, len }, 0, 0 };
    memcpy(cage + off, &sc, sizeof(sc));
    uint8_t *dst = cage + off + sizeof(ChStringInlineCell);
    for (uint32_t i = 0u; i < len; i++) {
        dst[i] = (uint8_t)rev[len - 1u - i];
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

#include "RegExpSplitMatch.h"

static __attribute__((noinline)) int ch_interp_str_replace_fast_ex(
    ChVmState *vm, int discardResult, uint64_t thisVal, uint64_t arg0, uint64_t arg1, uint64_t *out
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (vm->gcStress != 0 || !ch_is_string(thisVal)) return 0;
    if (!ch_is_string(arg1)) {
        return ch_is_closure(arg1) && ch_is_object(arg0) && ch_interp_str_replace_regexp_fn(vm, thisVal, arg0, out);
    }
    const uint8_t *cage = vm->cageBase;
    /* Fast ASCII string-search replace (no '$' substitution): memchr / ch_memmem + single bump. */
    if (ch_is_string(arg0)) {
        const uint8_t *sPtr, *qPtr, *rPtr;
        uint32_t sLen, qLen, rLen;
        if (!ch_interp_ascii_bytes(cage, thisVal, &sPtr, &sLen) ||
            !ch_interp_ascii_bytes(cage, arg0, &qPtr, &qLen) ||
            !ch_interp_ascii_bytes(cage, arg1, &rPtr, &rLen)) {
            return 0;
        }
        uint32_t pos = 0u;
        if (qLen == 0u) {
            pos = 0u;
        } else if (qLen > sLen) {
            *out = thisVal;
            return 1;
        } else if (qLen == 1u) {
            const uint8_t *hit = (const uint8_t *)memchr(sPtr, qPtr[0], (size_t)sLen);
            if (hit == NULL) {
                *out = thisVal;
                return 1;
            }
            pos = (uint32_t)(hit - sPtr);
        } else {
            const uint8_t *hit = (const uint8_t *)ch_memmem(sPtr, (size_t)sLen, qPtr, (size_t)qLen);
            if (hit == NULL) {
                *out = thisVal;
                return 1;
            }
            pos = (uint32_t)(hit - sPtr);
        }
        if (rLen > 0u && memchr(rPtr, '$', (size_t)rLen) != NULL) return 0;
        if (qLen == 0u && rLen == 0u) {
            *out = thisVal;
            return 1;
        }
        const uint64_t outLen64 = (uint64_t)(sLen - qLen) + (uint64_t)rLen;
        if (outLen64 > 0x0fffffffu) return 0;
        const uint32_t outLen = (uint32_t)outLen64;
        if (outLen == 0u) {
            if (vm->regExpEmptyStrOff != 0u) {
                *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
                return 1;
            }
            return ch_alloc_empty_ascii_str(vm, vm->cageBase, out);
        }
        const uint32_t cellSize = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)outLen) + 7u) & ~(size_t)7u);
        const uint32_t dstOff = vm->nurseryPtr;
        if (__builtin_expect(dstOff + cellSize > vm->nurseryEnd || dstOff + cellSize < dstOff, 0)) {
            return 0;
        }
        if (discardResult) {
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        vm->nurseryPtr = dstOff + cellSize;
        uint8_t *wCage = vm->cageBase;
        ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, outLen }, 0, 0 };
        memcpy(wCage + dstOff, &sc, sizeof(sc));
        uint8_t *dst = wCage + dstOff + sizeof(ChStringInlineCell);
        if (pos > 0u) memcpy(dst, sPtr, (size_t)pos);
        if (rLen > 0u) memcpy(dst + pos, rPtr, (size_t)rLen);
        const uint32_t suffixStart = pos + qLen;
        const uint32_t suffixLen = sLen - suffixStart;
        if (suffixLen > 0u) memcpy(dst + pos + rLen, sPtr + suffixStart, (size_t)suffixLen);
        *out = CH_PTAG_STRING | (uint64_t)dstOff;
        return 1;
    }
    if (!ch_is_object(arg0)) {
        return 0;
    }
    return ch_interp_str_replace_regexp_ex(vm, discardResult, thisVal, arg0, arg1, out);
}

static inline int ch_interp_str_replace_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t arg1, uint64_t *out
) {
    return ch_interp_str_replace_fast_ex(vm, 0, thisVal, arg0, arg1, out);
}

static __attribute__((noinline)) int ch_interp_array_includes_from(
    ChVmState *vm, uint64_t thisVal, uint64_t search, const uint64_t *fromArg, uint64_t *out
) {
    const uint8_t *cage = vm->cageBase;
    if (!ch_is_object(thisVal) || ch_is_cell(search)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || !ch_interp_dense(cage, &ac, &src)) return 0;
    uint32_t start = 0u;
    if (fromArg != NULL && *fromArg != CH_ETAG_UNDEFINED) {
        if (src.len == 0u) { *out = CH_ETAG_FALSE; return 1; }
        if (!ch_is_number(*fromArg)) return 0;
        start = ch_interp_rel_index(ch_u64_to_f64(*fromArg), src.len);
    }
    int found = 0;
    if (start >= src.len) {
        *out = CH_ETAG_FALSE;
        return 1;
    }
    if (src.isDouble) {
        if (ch_is_number(search)) {
            const double sd = ch_u64_to_f64(search);
            if (sd != sd) {
                for (uint32_t i = start; i < src.len; i++) {
                    double d;
                    memcpy(&d, src.el + (size_t)i * 8u, 8);
                    if (d != d) { found = 1; break; }
                }
            } else {
                for (uint32_t i = start; i < src.len; i++) {
                    double d;
                    memcpy(&d, src.el + (size_t)i * 8u, 8);
                    if (d == sd) { found = 1; break; }
                }
            }
        }
    } else if (ch_is_object(search) || ch_is_closure(search) ||
               search == CH_ETAG_UNDEFINED || search == CH_ETAG_NULL ||
               search == CH_ETAG_FALSE || search == CH_ETAG_TRUE) {
        uint32_t targetSv;
        if (ch_is_object(search)) targetSv = ch_as_ptr(search) | CH_STAG_OBJECT;
        else if (ch_is_closure(search)) targetSv = ch_as_ptr(search) | CH_STAG_CLOSURE;
        else if (search == CH_ETAG_UNDEFINED) targetSv = CH_SV_UNDEFINED;
        else if (search == CH_ETAG_NULL) targetSv = CH_SV_NULL;
        else if (search == CH_ETAG_FALSE) targetSv = CH_SV_FALSE;
        else targetSv = CH_SV_TRUE;
        for (uint32_t i = start; i < src.len; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            if (sv == targetSv) { found = 1; break; }
            if (sv == CH_SV_EMPTY) return 0;
        }
    } else if (ch_is_string(search)) {
        const uint8_t *sBytes = NULL;
        uint32_t sLen = 0u;
        uint8_t sFlags = 0u;
        if (!ch_interp_str_bytes(cage, search, &sBytes, &sLen, &sFlags)) return 0;
        const uint32_t targetSv = ch_as_ptr(search) | CH_STAG_STRING;
        for (uint32_t i = start; i < src.len; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            if (sv == targetSv) { found = 1; break; }
            if (sv == CH_SV_EMPTY) return 0;
            if ((sv & CH_STAG_MASK) == CH_STAG_STRING) {
                const uint32_t eOff = sv & ~7u;
                if (eOff != 0) {
                    ChCellHeader eh;
                    memcpy(&eh, cage + eOff, sizeof(eh));
                    if (eh.extra == sLen) {
                        const uint8_t *eBytes = NULL;
                        if (eh.kind == CH_CELL_STRING_INLINE) {
                            eBytes = cage + eOff + sizeof(ChStringInlineCell);
                        } else if (eh.kind == CH_CELL_STRING_EXT) {
                            memcpy(&eBytes, cage + eOff + offsetof(ChStringExternalCell, ptr), sizeof(eBytes));
                        } else {
                            continue;
                        }
                        if (sLen == 0u || (eBytes != NULL && memcmp(eBytes, sBytes, sLen) == 0)) {
                            found = 1;
                            break;
                        }
                    }
                }
            }
        }
    } else if (ch_is_number(search)) {
        const double sd = ch_u64_to_f64(search);
        const int isNaN = (sd != sd);
        int hasSmi = 0;
        uint32_t smiSv = 0u;
        if (!isNaN && sd >= -268435456.0 && sd <= 268435455.0) {
            const int32_t si = (int32_t)sd;
            if ((double)si == sd) {
                hasSmi = 1;
                smiSv = ((uint32_t)si << 3) | CH_STAG_SMI;
            }
        }
        for (uint32_t i = start; i < src.len; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            if (sv == CH_SV_EMPTY) return 0;
            if (hasSmi && sv == smiSv) { found = 1; break; }
            if ((sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
                double d;
                memcpy(&d, cage + (sv & ~7u) + offsetof(ChBoxedDoubleCell, value), 8);
                if (isNaN ? (d != d) : (d == sd)) { found = 1; break; }
            }
        }
    } else {
        for (uint32_t i = start; i < src.len && !found; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            if (sv == CH_SV_EMPTY) return 0;
            found = ch_interp_same_value_zero(cage, ch_unpack_sv(cage, sv), search);
        }
    }
    *out = found ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_includes_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *out
) {
    return ch_interp_array_includes_from(vm, thisVal, search, NULL, out);
}

static __attribute__((noinline)) int ch_interp_array_index_of_from(
    ChVmState *vm, uint64_t thisVal, uint64_t search, const uint64_t *fromArg, uint64_t *out
) {
    const uint8_t *cage = vm->cageBase;
    if (!ch_is_object(thisVal)) return 0;
    const int searchIsNum = ch_is_number(search);
    const int searchIsStr = ch_is_string(search);
    if (!searchIsNum && !searchIsStr && !ch_is_object(search) && !ch_is_closure(search) &&
        search != CH_ETAG_UNDEFINED && search != CH_ETAG_NULL &&
        search != CH_ETAG_TRUE && search != CH_ETAG_FALSE) {
        return 0;
    }
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0) return 0;
    const uint32_t len = ac.header.extra;
    int64_t found = -1;
    if (len != 0u) {
        uint32_t start = 0u;
        if (fromArg != NULL && *fromArg != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(*fromArg)) return 0;
            start = ch_interp_rel_index(ch_u64_to_f64(*fromArg), len);
        }
        if (start < len) {
            if (ac.storage == 0) return 0;
            const double sd = searchIsNum ? ch_u64_to_f64(search) : 0.0;
            if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                uint32_t dlen;
                memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
                if (dlen < len) return 0;
                if (searchIsNum) {
                    const uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
                    for (uint32_t i = start; i < len; i++) {
                        double d;
                        memcpy(&d, el + (size_t)i * 8u, 8);
                        if (d == sd) { found = i; break; }
                    }
                }
            } else {
                uint32_t slen;
                memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
                if (slen < len) return 0;
                const uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
                for (uint32_t i = start; i < len; i++) {
                    uint32_t sv;
                    memcpy(&sv, el + (size_t)i * 4u, 4);
                    if (sv == CH_SV_EMPTY) return 0;
                    const uint64_t v = ch_unpack_sv(cage, sv);
                    if (searchIsNum ? (ch_is_number(v) && ch_u64_to_f64(v) == sd)
                                    : (v == search || (searchIsStr && ch_str_eq_fast(cage, v, search)))) {
                        found = i;
                        break;
                    }
                }
            }
        }
    }
    *out = ch_f64_to_u64_nonan((double)found);
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_index_of_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *out
) {
    return ch_interp_array_index_of_from(vm, thisVal, search, NULL, out);
}

static __attribute__((noinline)) int ch_interp_array_copy_within(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (!ch_is_object(thisVal)) return 0;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED && !ch_is_number(args[0])) return 0;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED && !ch_is_number(args[1])) return 0;
    if (argc >= 3u && args[2] != CH_ETAG_UNDEFINED && !ch_is_number(args[2])) return 0;
    uint8_t *const cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0u ||
        !ch_interp_dense(cage, &ac, &src)) {
        return 0;
    }
    const uint32_t len = src.len;
    const uint32_t to = (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) ? ch_interp_rel_index(ch_u64_to_f64(args[0]), len) : 0u;
    const uint32_t from = (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) ? ch_interp_rel_index(ch_u64_to_f64(args[1]), len) : 0u;
    const uint32_t fin = (argc >= 3u && args[2] != CH_ETAG_UNDEFINED) ? ch_interp_rel_index(ch_u64_to_f64(args[2]), len) : len;
    if (fin <= from || len <= to) {
        *out = thisVal;
        return 1;
    }
    const uint32_t a = fin - from;
    const uint32_t b = len - to;
    const uint32_t count = a < b ? a : b;
    if (count == 0u) {
        *out = thisVal;
        return 1;
    }
    if (!src.isDouble) {
        if (!ch_interp_svs_packed(src.el, from, from + count) ||
            !ch_interp_svs_packed(src.el, to, to + count)) {
            return 0;
        }
    }
    uint8_t *dstEl = cage + ac.storage + (src.isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell));
    const size_t w = src.isDouble ? 8u : 4u;
    memmove(dstEl + (size_t)to * w, dstEl + (size_t)from * w, (size_t)count * w);
    *out = thisVal;
    return 1;
}

static int ch_interp_flat_count(
    const uint8_t *cage,
    uint32_t arrOff,
    uint32_t depth,
    uint32_t *totalLen,
    int *allDouble,
    int *hasDoubleLeaf,
    int *doubleLeavesAllSmi,
    uint32_t *budget
) {
    if (*budget == 0u) return 0;
    (*budget)--;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u ||
        !ch_interp_dense(cage, &ac, &src)) {
        return 0;
    }
    if (src.isDouble) {
        if (src.len > 65536u - *totalLen) return 0;
        if (src.len > 0u) *hasDoubleLeaf = 1;
        if (!*allDouble && *doubleLeavesAllSmi) {
            for (uint32_t i = 0u; i < src.len; i++) {
                double d;
                memcpy(&d, src.el + (size_t)i * 8u, 8u);
                uint32_t sv;
                if (!ch_try_pack_sv_noalloc(ch_f64_to_u64(d), &sv)) {
                    *doubleLeavesAllSmi = 0;
                    return 0;
                }
            }
        }
        *totalLen += src.len;
        return 1;
    }
    for (uint32_t i = 0u; i < src.len; i++) {
        uint32_t sv;
        memcpy(&sv, src.el + (size_t)i * 4u, 4u);
        if (sv == CH_SV_EMPTY) return 0;
        if (depth > 0u && (sv & CH_STAG_MASK) == CH_STAG_OBJECT) {
            const uint32_t subOff = sv & ~7u;
            if (subOff != 0u) {
                const uint8_t sk = cage[subOff];
                if (sk == CH_CELL_ARRAY) {
                    if (!ch_interp_flat_count(cage, subOff, depth - 1u, totalLen, allDouble, hasDoubleLeaf, doubleLeavesAllSmi, budget)) {
                        return 0;
                    }
                    continue;
                }
                if (sk == CH_CELL_PROXY) return 0;
            }
        }
        *allDouble = 0;
        if (*totalLen >= 65536u) return 0;
        (*totalLen)++;
    }
    return 1;
}

static void ch_interp_flat_fill(
    const uint8_t *cage,
    uint32_t arrOff,
    uint32_t depth,
    int outDouble,
    uint8_t *dst,
    uint32_t *pos
) {
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    ChInterpDense src;
    (void)ch_interp_dense(cage, &ac, &src);
    if (src.isDouble) {
        if (outDouble) {
            if (src.len > 0u) {
                memcpy(dst + (size_t)(*pos) * 8u, src.el, (size_t)src.len * 8u);
                *pos += src.len;
            }
        } else {
            for (uint32_t i = 0u; i < src.len; i++) {
                double d;
                memcpy(&d, src.el + (size_t)i * 8u, 8u);
                uint32_t sv = CH_SV_UNDEFINED;
                (void)ch_try_pack_sv_noalloc(ch_f64_to_u64(d), &sv);
                memcpy(dst + (size_t)(*pos) * 4u, &sv, 4u);
                (*pos)++;
            }
        }
        return;
    }
    for (uint32_t i = 0u; i < src.len; i++) {
        uint32_t sv;
        memcpy(&sv, src.el + (size_t)i * 4u, 4u);
        if (depth > 0u && (sv & CH_STAG_MASK) == CH_STAG_OBJECT) {
            const uint32_t subOff = sv & ~7u;
            if (subOff != 0u && cage[subOff] == CH_CELL_ARRAY) {
                ch_interp_flat_fill(cage, subOff, depth - 1u, outDouble, dst, pos);
                continue;
            }
        }
        memcpy(dst + (size_t)(*pos) * 4u, &sv, 4u);
        (*pos)++;
    }
}

static __attribute__((noinline)) int ch_interp_array_flat(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    uint32_t depth = 1u;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        const double d = ch_u64_to_f64(args[0]);
        if (d != d || d <= 0.0) depth = 0u;
        else if (d >= 64.0) depth = 64u;
        else depth = (uint32_t)trunc(d);
    }
    const uint8_t *const cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || !ch_interp_array_species_plain(vm, cage, &ac)) return 0;

    uint32_t totalLen = 0u;
    int allDouble = 1;
    int hasDoubleLeaf = 0;
    int doubleLeavesAllSmi = 1;
    uint32_t budget = 65536u;
    if (!ch_interp_flat_count(cage, off, depth, &totalLen, &allDouble, &hasDoubleLeaf, &doubleLeavesAllSmi, &budget)) {
        return 0;
    }
    /* If a double sub-array appeared before an SV element, re-check SMI packability cleanly. */
    if (!allDouble && hasDoubleLeaf) {
        uint32_t checkTotal = 0u;
        int checkDouble = 0;
        int checkHasD = 0;
        int checkSmi = 1;
        uint32_t checkBudget = 65536u;
        if (!ch_interp_flat_count(cage, off, depth, &checkTotal, &checkDouble, &checkHasD, &checkSmi, &checkBudget)) {
            return 0;
        }
    }
    const int outDouble = (totalLen > 0u && allDouble && hasDoubleLeaf);
    uint8_t *dst = NULL;
    if (!ch_interp_new_dense(vm, totalLen, outDouble, out, &dst)) return 0;
    if (totalLen > 0u) {
        uint32_t pos = 0u;
        ch_interp_flat_fill(vm->cageBase, off, depth, outDouble, dst, &pos);
    }
    return 1;
}

static __attribute__((noinline)) int ch_interp_array_of(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    const uint8_t *const cage = vm->cageBase;
    const uint32_t cOff = ch_as_ptr(thisVal);
    if (cOff == 0u) return 0;
    ChCellHeader ch;
    memcpy(&ch, cage + cOff, sizeof(ch));
    if (ch.kind != CH_CELL_NATIVE_FN || ch.extra != vm->arrayCtorNativeId) return 0;

    int allNums = (argc > 0u);
    int allPackNoAlloc = 1;
    for (uint32_t i = 0u; i < argc; i++) {
        if (!ch_is_number(args[i])) allNums = 0;
        uint32_t sv;
        if (allPackNoAlloc && !ch_try_pack_sv_noalloc(args[i], &sv)) allPackNoAlloc = 0;
    }
    if (!allPackNoAlloc && !allNums) return 0;
    const int useDouble = (!allPackNoAlloc && allNums);
    uint8_t *dst = NULL;
    if (!ch_interp_new_dense(vm, argc, useDouble, out, &dst)) return 0;
    if (useDouble) {
        for (uint32_t i = 0u; i < argc; i++) {
            const double d = ch_u64_to_f64(args[i]);
            memcpy(dst + (size_t)i * 8u, &d, 8u);
        }
    } else {
        for (uint32_t i = 0u; i < argc; i++) {
            uint32_t sv = CH_SV_UNDEFINED;
            (void)ch_try_pack_sv_noalloc(args[i], &sv);
            memcpy(dst + (size_t)i * 4u, &sv, 4u);
        }
    }
    return 1;
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_array_index_of_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal
) {
    return ch_interp_array_index_of_fast(vm, thisVal, search, outVal);
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_array_includes_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t search, uint64_t *outVal
) {
    return ch_interp_array_includes_fast(vm, thisVal, search, outVal);
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_regexp_test_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal
) {
    return ch_interp_regexp_test_exec_core(vm, 0, 0, thisVal, &arg0, 1u, outVal);
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_regexp_exec_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, int discardResult, uint64_t *outVal
) {
    return ch_interp_regexp_test_exec_core(vm, 1, discardResult, thisVal, &arg0, 1u, outVal);
}

CH_NOINLINE CH_PRESERVE_MOST int ch_aot_str_replace_fast(
    ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t arg1, int discardResult, uint64_t *outVal
) {
    if (__builtin_expect(vm->gcStress == 0 && ch_is_string(thisVal) && ch_is_object(arg0) && ch_is_string(arg1), 1)) {
        return ch_interp_str_replace_regexp_ex(vm, discardResult, thisVal, arg0, arg1, outVal);
    }
    return ch_interp_str_replace_fast_ex(vm, discardResult, thisVal, arg0, arg1, outVal);
}

/* Fast C DataView.{get,set}{Uint8,Int8,Uint16,Int16,Uint32,Int32,Float32,Float64} operations. */
static inline int ch_interp_dv_resolve(
    const ChVmState *vm, uint64_t thisVal, uint64_t offVal, uint32_t width, int isWrite, uint8_t **outPtr
) {
    if (!ch_is_object(thisVal)) return 0;
    const uint32_t dvOffCell = ch_as_ptr(thisVal);
    if (dvOffCell == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChDataViewCell dv;
    memcpy(&dv, cage + dvOffCell, sizeof(dv));
    if (dv.header.kind != CH_CELL_DATA_VIEW || dv.buffer == 0u) return 0;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + dv.buffer, sizeof(ab));
    if (ab.header.kind != CH_CELL_ARRAY_BUFFER || ab.data == NULL) return 0;
    if ((ab.header.flags & CH_FLAG_DETACHED) != 0u) return 0;
    if (isWrite && (ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0u) return 0;
    uint32_t off = 0u;
    if (offVal != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(offVal)) return 0;
        const double d = ch_u64_to_f64(offVal);
        if (!isnan(d)) {
            if (!isfinite(d)) return 0;
            const double t = trunc(d);
            if (t < 0.0 || t > (double)UINT32_MAX) return 0;
            off = (uint32_t)t;
        }
    }
    const uint64_t abLen = (uint64_t)ab.header.extra;
    const uint64_t baseOff = (uint64_t)dv.byteOffset;
    if (baseOff > abLen) return 0;
    uint64_t dvLen;
    if ((dv.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0u) {
        dvLen = abLen - baseOff;
    } else {
        dvLen = (uint64_t)dv.header.extra;
        if (baseOff + dvLen > abLen) return 0;
    }
    if ((uint64_t)off + (uint64_t)width > dvLen) return 0;
    *outPtr = ab.data + baseOff + off;
    return 1;
}

static inline int ch_interp_dv_le_flag(const uint64_t *args, uint32_t argc, uint32_t idx, int *outLe) {
    if (idx >= argc) { *outLe = 0; return 1; }
    const uint64_t v = args[idx];
    if (v == CH_ETAG_FALSE || v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL) { *outLe = 0; return 1; }
    if (v == CH_ETAG_TRUE) { *outLe = 1; return 1; }
    if (ch_is_number(v)) {
        const double d = ch_u64_to_f64(v);
        *outLe = (d != 0.0 && !isnan(d)) ? 1 : 0;
        return 1;
    }
    return 0;
}

static inline int ch_interp_dv_num_arg(const uint64_t *args, uint32_t argc, double *outVal) {
    if (argc < 2u || args[1] == CH_ETAG_UNDEFINED) { *outVal = NAN; return 1; }
    const uint64_t v = args[1];
    if (ch_is_number(v)) { *outVal = ch_u64_to_f64(v); return 1; }
    if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL) { *outVal = 0.0; return 1; }
    if (v == CH_ETAG_TRUE) { *outVal = 1.0; return 1; }
    return 0;
}

static __attribute__((noinline)) int ch_interp_dv_op(
    ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    const uint64_t offVal = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
    uint8_t *p = NULL;
    switch (kind) {
    case CH_NATIVE_FAST_DV_GET_U8:
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 1u, 0, &p)) return 0;
        *out = ch_f64_to_u64_nonan((double)p[0]);
        return 1;
    case CH_NATIVE_FAST_DV_SET_U8: {
        double dv;
        if (!ch_interp_dv_num_arg(args, argc, &dv)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 1u, 1, &p)) return 0;
        p[0] = (uint8_t)ch_f64_to_u32(dv);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_DV_GET_I8:
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 1u, 0, &p)) return 0;
        *out = ch_f64_to_u64_nonan((double)(int8_t)p[0]);
        return 1;
    case CH_NATIVE_FAST_DV_SET_I8: {
        double dv;
        if (!ch_interp_dv_num_arg(args, argc, &dv)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 1u, 1, &p)) return 0;
        p[0] = (uint8_t)(int8_t)ch_f64_to_i32(dv);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_DV_GET_U16:
    case CH_NATIVE_FAST_DV_GET_I16: {
        int le = 0;
        if (!ch_interp_dv_le_flag(args, argc, 1u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 2u, 0, &p)) return 0;
        uint16_t raw = le ? (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8))
                          : (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
        *out = ch_f64_to_u64_nonan(kind == CH_NATIVE_FAST_DV_GET_U16 ? (double)raw : (double)(int16_t)raw);
        return 1;
    }
    case CH_NATIVE_FAST_DV_SET_U16:
    case CH_NATIVE_FAST_DV_SET_I16: {
        double dv;
        int le = 0;
        if (!ch_interp_dv_num_arg(args, argc, &dv) || !ch_interp_dv_le_flag(args, argc, 2u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 2u, 1, &p)) return 0;
        uint16_t v = (kind == CH_NATIVE_FAST_DV_SET_U16) ? (uint16_t)ch_f64_to_u32(dv) : (uint16_t)(int16_t)ch_f64_to_i32(dv);
        if (le) { p[0] = (uint8_t)(v & 0xffu); p[1] = (uint8_t)(v >> 8); }
        else    { p[0] = (uint8_t)(v >> 8);    p[1] = (uint8_t)(v & 0xffu); }
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_DV_GET_U32:
    case CH_NATIVE_FAST_DV_GET_I32:
    case CH_NATIVE_FAST_DV_GET_F32: {
        int le = 0;
        if (!ch_interp_dv_le_flag(args, argc, 1u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 4u, 0, &p)) return 0;
        uint32_t raw;
        memcpy(&raw, p, 4);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        if (le) raw = __builtin_bswap32(raw);
#else
        if (!le) raw = __builtin_bswap32(raw);
#endif
        if (kind == CH_NATIVE_FAST_DV_GET_U32) {
            *out = ch_f64_to_u64_nonan((double)raw);
        } else if (kind == CH_NATIVE_FAST_DV_GET_I32) {
            *out = ch_f64_to_u64_nonan((double)(int32_t)raw);
        } else {
            float f;
            memcpy(&f, &raw, 4);
            *out = ch_f64_to_u64((double)f);
        }
        return 1;
    }
    case CH_NATIVE_FAST_DV_SET_U32:
    case CH_NATIVE_FAST_DV_SET_I32:
    case CH_NATIVE_FAST_DV_SET_F32: {
        double dv;
        int le = 0;
        if (!ch_interp_dv_num_arg(args, argc, &dv) || !ch_interp_dv_le_flag(args, argc, 2u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 4u, 1, &p)) return 0;
        uint32_t raw;
        if (kind == CH_NATIVE_FAST_DV_SET_U32) {
            raw = ch_f64_to_u32(dv);
        } else if (kind == CH_NATIVE_FAST_DV_SET_I32) {
            raw = (uint32_t)ch_f64_to_i32(dv);
        } else {
            float f = (float)dv;
            memcpy(&raw, &f, 4);
        }
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        if (le) raw = __builtin_bswap32(raw);
#else
        if (!le) raw = __builtin_bswap32(raw);
#endif
        memcpy(p, &raw, 4);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_DV_GET_F64: {
        int le = 0;
        if (!ch_interp_dv_le_flag(args, argc, 1u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 8u, 0, &p)) return 0;
        uint64_t raw;
        memcpy(&raw, p, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        if (le) raw = __builtin_bswap64(raw);
#else
        if (!le) raw = __builtin_bswap64(raw);
#endif
        double d;
        memcpy(&d, &raw, 8);
        *out = ch_f64_to_u64(d);
        return 1;
    }
    case CH_NATIVE_FAST_DV_SET_F64: {
        double dv;
        int le = 0;
        if (!ch_interp_dv_num_arg(args, argc, &dv) || !ch_interp_dv_le_flag(args, argc, 2u, &le)) return 0;
        if (!ch_interp_dv_resolve(vm, thisVal, offVal, 8u, 1, &p)) return 0;
        uint64_t raw;
        memcpy(&raw, &dv, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        if (le) raw = __builtin_bswap64(raw);
#else
        if (!le) raw = __builtin_bswap64(raw);
#endif
        memcpy(p, &raw, 8);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    default:
        return 0;
    }
}

/* Fast C String.fromCharCode(c0, c1, ...) and String.fromCharCode.apply(null, packedArray). */
static __attribute__((noinline)) int ch_interp_str_from_char_code_units(
    ChVmState *vm, const uint16_t *units, uint32_t n, uint64_t *out
) {
    if (vm->gcStress != 0) return 0;
    if (n == 0u) {
        if (vm->regExpEmptyStrOff != 0u) {
            *out = CH_PTAG_STRING | (uint64_t)vm->regExpEmptyStrOff;
            return 1;
        }
        return 0;
    }
    uint32_t utf8Len = 0u;
    int isAscii = 1;
    for (uint32_t i = 0u; i < n; i++) {
        const uint16_t u = units[i];
        if (u < 0x80u) {
            utf8Len += 1u;
        } else if (u < 0x800u) {
            isAscii = 0;
            utf8Len += 2u;
        } else if (u >= 0xD800u && u <= 0xDFFFu) {
            return 0; /* surrogates: let Swift handle WTF-8/UTF-16 faithfully */
        } else {
            isAscii = 0;
            utf8Len += 3u;
        }
    }
    const uint32_t cellBytes = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)utf8Len + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + cellBytes > vm->nurseryEnd || off + cellBytes < off) return 0;
    vm->nurseryPtr = off + cellBytes;
    uint8_t *dst = vm->cageBase + off;
    ChStringInlineCell sc;
    sc.header.kind = CH_CELL_STRING_INLINE;
    sc.header.flags = isAscii ? CH_FLAG_ASCII : 0u;
    sc.header.aux = 0u;
    sc.header.extra = utf8Len;
    sc.hash = 0u;
    sc.pad = 0u;
    memcpy(dst, &sc, sizeof(sc));
    uint8_t *p = dst + sizeof(ChStringInlineCell);
    if (isAscii) {
        for (uint32_t i = 0u; i < n; i++) p[i] = (uint8_t)units[i];
    } else {
        uint32_t w = 0u;
        for (uint32_t i = 0u; i < n; i++) {
            const uint16_t u = units[i];
            if (u < 0x80u) {
                p[w++] = (uint8_t)u;
            } else if (u < 0x800u) {
                p[w++] = (uint8_t)(0xC0u | (u >> 6));
                p[w++] = (uint8_t)(0x80u | (u & 0x3Fu));
            } else {
                p[w++] = (uint8_t)(0xE0u | (u >> 12));
                p[w++] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
                p[w++] = (uint8_t)(0x80u | (u & 0x3Fu));
            }
        }
    }
    *out = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

static __attribute__((noinline)) int ch_interp_str_from_char_code(
    ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || argc > 512u) return 0;
    uint16_t buf[512];
    for (uint32_t i = 0u; i < argc; i++) {
        if (!ch_is_number(args[i])) return 0;
        buf[i] = (uint16_t)ch_f64_to_i32(ch_u64_to_f64(args[i]));
    }
    return ch_interp_str_from_char_code_units(vm, buf, argc, out);
}

static __attribute__((noinline)) int ch_interp_str_from_char_code_list(
    ChVmState *vm, uint64_t listVal, uint64_t *out
) {
    if (vm->gcStress != 0 || !ch_is_object(listVal)) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = ch_as_ptr(listVal);
    if (arrOff == 0u) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY || ac.storage == 0u || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u) {
        return 0;
    }
    const uint32_t n = ac.header.extra;
    if (n > 8192u) return 0;
    if (n == 0u) return ch_interp_str_from_char_code_units(vm, NULL, 0u, out);
    uint16_t stackBuf[512];
    uint16_t *units = n <= 512u ? stackBuf : (uint16_t *)malloc((size_t)n * sizeof(uint16_t));
    if (!units) return 0;
    int ok = 1;
    if (ac.header.aux == CH_ELEM_PACKED_SV) {
        ChSmallValueArrayCell sa;
        memcpy(&sa, cage + ac.storage, sizeof(sa));
        if (sa.len < n) {
            ok = 0;
        } else {
            const uint32_t *svs = (const uint32_t *)(cage + ac.storage + sizeof(ChSmallValueArrayCell));
            for (uint32_t i = 0u; i < n; i++) {
                const uint32_t sv = svs[i];
                if ((sv & CH_STAG_MASK) == CH_STAG_SMI) {
                    units[i] = (uint16_t)((int32_t)sv >> 3);
                } else {
                    const uint64_t v = ch_unpack_sv(cage, sv);
                    if (!ch_is_number(v)) { ok = 0; break; }
                    units[i] = (uint16_t)ch_f64_to_i32(ch_u64_to_f64(v));
                }
            }
        }
    } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        ChDoubleArrayCell da;
        memcpy(&da, cage + ac.storage, sizeof(da));
        if (da.len < n) {
            ok = 0;
        } else {
            const double *ds = (const double *)(cage + ac.storage + sizeof(ChDoubleArrayCell));
            for (uint32_t i = 0u; i < n; i++) {
                units[i] = (uint16_t)ch_f64_to_i32(ds[i]);
            }
        }
    } else {
        ok = 0;
    }
    const int res = ok ? ch_interp_str_from_char_code_units(vm, units, n, out) : 0;
    if (units != stackBuf) free(units);
    return res;
}

static __attribute__((noinline)) int ch_interp_array_concat(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    const uint8_t *cage = vm->cageBase;
    if (argc > 8u || !ch_is_object(thisVal)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense parts[9];
    if (!ch_interp_array_species_plain(vm, cage, &ac) || !ch_interp_dense(cage, &ac, &parts[0])) return 0;
    uint64_t total = parts[0].len;
    int allDouble = parts[0].isDouble;
    for (uint32_t i = 0; i < argc; i++) {
        const uint64_t v = args[i];
        ChInterpDense *p = &parts[i + 1u];
        if (ch_is_object(v)) {
            const uint32_t aoff = ch_as_ptr(v);
            if (aoff == 0) return 0;
            ChArrayCell aac;
            memcpy(&aac, cage + aoff, sizeof(aac));
            if (aac.header.kind != CH_CELL_ARRAY || (aac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 ||
                aac.proto != vm->arrayProto || !ch_interp_dense(cage, &aac, p)) {
                return 0;
            }
            allDouble &= p->isDouble;
        } else if (ch_is_closure(v)) {
            return 0;
        } else {
            p->el = NULL;
            p->len = 1;
            p->isDouble = 0;
            p->isValue = 1;
            allDouble &= ch_is_number(v);
        }
        total += p->len;
    }
    if (total > 0xffffffu) return 0;
    if (!allDouble) {
        for (uint32_t i = 0; i <= argc; i++) {
            const ChInterpDense *p = &parts[i];
            if (p->isValue) {
                uint32_t sv;
                if (!ch_try_pack_sv_noalloc(args[i - 1u], &sv)) return 0;
            } else if (p->isDouble) {
                for (uint32_t k = 0; k < p->len; k++) {
                    uint64_t bits;
                    memcpy(&bits, p->el + (size_t)k * 8u, 8);
                    uint32_t sv;
                    if (!ch_try_pack_sv_noalloc(bits, &sv)) return 0;
                }
            } else if (!ch_interp_svs_packed(p->el, 0, p->len)) {
                return 0;
            }
        }
    }
    uint8_t *dst;
    if (!ch_interp_new_dense(vm, (uint32_t)total, allDouble, out, &dst)) return 0;
    size_t at = 0;
    for (uint32_t i = 0; i <= argc; i++) {
        const ChInterpDense *p = &parts[i];
        if (p->isValue) {
            const uint64_t v = args[i - 1u];
            if (allDouble) {
                memcpy(dst + at * 8u, &v, 8);
            } else {
                uint32_t sv = CH_SV_UNDEFINED;
                (void)ch_try_pack_sv_noalloc(v, &sv);
                memcpy(dst + at * 4u, &sv, 4);
            }
            at++;
            continue;
        }
        if (allDouble || !p->isDouble) {
            const size_t w = allDouble ? 8u : 4u;
            if (p->len > 0) memcpy(dst + at * w, p->el, (size_t)p->len * w);
        } else {
            for (uint32_t k = 0; k < p->len; k++) {
                uint64_t bits;
                memcpy(&bits, p->el + (size_t)k * 8u, 8);
                uint32_t sv = CH_SV_UNDEFINED;
                (void)ch_try_pack_sv_noalloc(bits, &sv);
                memcpy(dst + (at + k) * 4u, &sv, 4);
            }
        }
        at += p->len;
    }
    return 1;
}

/* `arr.with(index, value)`, `arr.toReversed()`, and `arr.toSpliced(start, skipCount, ...items)` on a packed
 * array without named properties. These methods read only `length` and the elements, and always make a
 * plain array of the realm of the function, so VMs with extra realms return 0. */
static CH_NOINLINE int ch_interp_array_changed_copy(
    ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    const uint8_t *cage = vm->cageBase;
    if (vm->gcStress != 0 || vm->allFunctionProtoCount != 0 || argc > 10u || !ch_is_object(thisVal)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || !ch_interp_dense(cage, &ac, &src)) {
        return 0;
    }
    /* The result is src[0 ..< start], the new items, and src[start + skip ..< len]. */
    uint32_t start = 0u, skip = 0u, itemCount = 0u;
    const uint64_t undef = CH_ETAG_UNDEFINED;
    const uint64_t *items = &undef;
    if (kind != CH_NATIVE_FAST_ARRAY_TO_REVERSED) {
        double d = 0.0;
        if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(args[0])) return 0;
            d = ch_u64_to_f64(args[0]);
        }
        if (kind == CH_NATIVE_FAST_ARRAY_WITH) {
            /* An index outside the array throws (in Swift). */
            const double t = isnan(d) ? 0.0 : trunc(d);
            const double at = t < 0.0 ? (double)src.len + t : t;
            if (!(at >= 0.0 && at < (double)src.len)) return 0;
            start = (uint32_t)at;
            skip = 1u;
            itemCount = 1u;
            if (argc >= 2u) items = args + 1;
        } else {
            start = ch_interp_rel_index(d, src.len);
            const uint32_t maxSkip = src.len - start;
            if (argc == 1u) {
                skip = maxSkip;
            } else if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
                if (!ch_is_number(args[1])) return 0;
                const double n = ch_u64_to_f64(args[1]);
                skip = isnan(n) || n <= 0.0 ? 0u : n >= (double)maxSkip ? maxSkip : (uint32_t)trunc(n);
            }
            if (argc > 2u) {
                items = args + 2;
                itemCount = argc - 2u;
            }
        }
    }
    const uint32_t tail = src.len - start - skip;
    const uint64_t total = (uint64_t)start + itemCount + tail;
    if (total > 0xffffffu) return 0;
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t itemSvs[8];
    if (src.isDouble) {
        for (uint32_t i = 0; i < itemCount; i++) {
            if (!ch_is_number(items[i])) return 0;
        }
    } else {
        /* A hole reads as the value of the prototype (in Swift). */
        if (!ch_interp_svs_packed(src.el, 0u, start) || !ch_interp_svs_packed(src.el, start + skip, tail)) return 0;
        for (uint32_t i = 0; i < itemCount; i++) {
            if (!ch_try_pack_sv_fast(vm, items[i], &itemSvs[i])) {
                vm->nurseryPtr = savedNursery;
                return 0;
            }
        }
    }
    uint8_t *dst;
    if (!ch_interp_new_dense(vm, (uint32_t)total, src.isDouble, out, &dst)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    const size_t w = src.isDouble ? 8u : 4u;
    if (kind == CH_NATIVE_FAST_ARRAY_TO_REVERSED) {
        for (uint32_t i = 0; i < src.len; i++) {
            memcpy(dst + (size_t)i * w, src.el + (size_t)(src.len - 1u - i) * w, w);
        }
        return 1;
    }
    if (start > 0u) memcpy(dst, src.el, (size_t)start * w);
    if (itemCount > 0u) memcpy(dst + (size_t)start * w, src.isDouble ? (const void *)items : (const void *)itemSvs, (size_t)itemCount * w);
    if (tail > 0u) memcpy(dst + (size_t)(start + itemCount) * w, src.el + (size_t)(start + skip) * w, (size_t)tail * w);
    return 1;
}

/* Object.prototype.toString for undefined, null, and the objects that vm->absentCache knows (see
 * CH_ATOM_OBJECT_TAG): plain objects, arrays, dates, RegExps, and errors without Symbol.toStringTag. */
static CH_NOINLINE int ch_interp_object_to_string(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    static const char *const names[] = { "", "Object", "Array", "Date", "RegExp", "Error", "Undefined", "Null" };
    uint8_t *cage = vm->cageBase;
    uint32_t tag = 0u;
    if (vm->gcStress != 0) return 0;
    if (thisVal == CH_ETAG_UNDEFINED) {
        tag = CH_OBJECT_TAG_UNDEFINED;
    } else if (thisVal == CH_ETAG_NULL) {
        tag = CH_OBJECT_TAG_NULL;
    } else {
        if (!ch_is_object(thisVal) || vm->absentCache == NULL || vm->allFunctionProtoCount != 0) return 0;
        uint32_t off = ch_as_ptr(thisVal);
        if (off == 0u || off == vm->arrayProto || off == vm->functionProto) return 0;
        uint32_t atom = CH_ATOM_OBJECT_TAG;
        ChObjectCell oc;
        memcpy(&oc.header, cage + off, sizeof(oc.header));
        if (oc.header.kind == CH_CELL_ARRAY) {
            ChArrayCell ac;
            memcpy(&ac, cage + off, sizeof(ac));
            if ((ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || ac.proto != vm->arrayProto || ac.proto == 0u) return 0;
            off = ac.proto;
            atom = CH_ATOM_ARRAY_TAG;
        }
        memcpy(&oc, cage + off, sizeof(oc));
        if (oc.header.kind != CH_CELL_OBJECT || (oc.header.flags & (CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) != 0 || oc.proto == 0u) return 0;
        const ChAbsentCacheEntry *e = &vm->absentCache[CH_ABSENT_CACHE_INDEX(oc.header.extra, atom)];
        if (e->shapeId != oc.header.extra || e->atomId != atom || e->protoOff != oc.proto || e->epoch != vm->picEpoch) return 0;
        ChCellHeader ph;
        memcpy(&ph, cage + oc.proto, sizeof(ph));
        if (ph.kind != CH_CELL_OBJECT || ph.extra != e->protoShape) return 0;
        tag = e->pad;
    }
    if (tag == 0u || tag >= sizeof(names) / sizeof(names[0])) return 0;
    char text[24] = "[object ";
    const uint32_t n = (uint32_t)strlen(names[tag]);
    memcpy(text + 8, names[tag], n);
    text[8u + n] = ']';
    const uint32_t len = n + 9u;
    const uint32_t dst = vm->nurseryPtr;
    const uint32_t next = dst + (uint32_t)((sizeof(ChStringInlineCell) + len + 7u) & ~(size_t)7u);
    if (next > vm->nurseryEnd || next < dst) return 0;
    vm->nurseryPtr = next;
    const ChStringInlineCell cell = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0, len }, 0, 0 };
    memcpy(cage + dst, &cell, sizeof(cell));
    memcpy(cage + dst + sizeof(cell), text, len);
    *out = CH_PTAG_STRING | (uint64_t)dst;
    return 1;
}

static CH_NOINLINE int ch_random_pool_fill(ChVmState *vm, ChRandomPool **pool) {
    if (vm->randomPool == NULL) vm->randomPool = (ChRandomPool *)calloc(1u, sizeof(ChRandomPool));
    *pool = vm->randomPool;
    if (*pool == NULL || ch_random_bytes((*pool)->bits, sizeof((*pool)->bits)) == 0) return 0;
    (*pool)->left = CH_RANDOM_POOL_COUNT;
    return 1;
}

/* Call-free inline microtask queue push for preserve_none tail-call handlers (falls back when full). */
CH_HOT_INLINE int ch_interp_queue_microtask_noalloc(ChVmState *vm, uint64_t cb, uint64_t arg0, uint32_t swallow, uint32_t flags) {
    if (__builtin_expect(vm->microtasks == NULL || vm->microtaskTail >= vm->microtaskCap, 0)) return 0;
    ChMicrotaskEntry e = { cb, arg0, swallow, flags };
    vm->microtasks[vm->microtaskTail++] = e;
    return 1;
}

/* Call-free inline generational write-barrier check + remBuf append (returns 0 only on remBuf full). */
CH_HOT_INLINE int ch_interp_wb_inline_noalloc(ChVmState *vm, uint32_t containerOff, uint32_t sv) {
    const uint8_t flags = vm->cageBase[containerOff + offsetof(ChCellHeader, flags)];
    if (__builtin_expect((flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN &&
            ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
        if (__builtin_expect(vm->remBuf == NULL || vm->remCount >= vm->remCap, 0)) return 0;
        vm->cageBase[containerOff + offsetof(ChCellHeader, flags)] = (uint8_t)(flags | CH_FLAG_REMEMBERED);
        vm->remBuf[vm->remCount++] = containerOff;
    }
    return 1;
}

/* Shared C fast path for resolving a pending pristine Promise with a primitive or a plain object
 * proven non-thenable via vm->absentCache (thenAtom). 100% call-free for preserve_none handlers. */
CH_HOT_INLINE int ch_interp_async_resolve_fast(ChVmState *vm, uint64_t p, uint64_t val) {
    if (vm->gcStress != 0 || vm->promiseShapeId == 0u || vm->promiseRecShapeId == 0u) return 0;
    if (!ch_is_object(p) || ch_is_closure(val)) return 0;
    const uint8_t *cage = vm->cageBase;
    if (ch_is_object(val)) {
        if (val == p || vm->thenAtom == 0u || !ch_interp_absent_cache_hit(vm, cage, val, vm->thenAtom)) {
            return 0;
        }
    }
    const uint32_t pOff = ch_as_ptr(p);
    if (pOff == 0u) return 0;
    ChObjectCell poc;
    memcpy(&poc, cage + pOff, sizeof(poc));
    if (poc.header.kind != CH_CELL_OBJECT || poc.header.extra != vm->promiseShapeId || poc.header.aux < 3u) return 0;
    uint32_t pSlots[3];
    memcpy(pSlots, cage + pOff + sizeof(ChObjectCell), sizeof(pSlots));
    if (pSlots[0] != CH_STAG_SMI) {
        /* Already settled: no-op. */
        return 1;
    }
    uint64_t onF = CH_ETAG_UNDEFINED;
    int hasReaction = 0;
    const uint32_t rxSv = pSlots[2];
    if (rxSv != CH_SV_UNDEFINED) {
        if ((rxSv & CH_STAG_MASK) == CH_STAG_CLOSURE) {
            const uint32_t stepOff = rxSv & ~7u;
            if (stepOff == 0u) return 0;
            onF = CH_PTAG_CLOSURE | (uint64_t)stepOff;
            if (__builtin_expect(vm->microtasks == NULL || vm->microtaskTail >= vm->microtaskCap, 0)) return 0;
            hasReaction = 1;
        } else if ((rxSv & CH_STAG_MASK) == CH_STAG_OBJECT) {
            const uint32_t recOff = rxSv & ~7u;
            if (recOff == 0u) return 0;
            ChObjectCell roc;
            memcpy(&roc, cage + recOff, sizeof(roc));
            if (roc.header.kind != CH_CELL_OBJECT || roc.header.extra != vm->promiseRecShapeId || roc.header.aux < 3u) return 0;
            uint32_t rSlots[3];
            memcpy(rSlots, cage + recOff + sizeof(ChObjectCell), sizeof(rSlots));
            if (rSlots[2] != CH_SV_UNDEFINED) return 0;
            onF = ch_unpack_sv(cage, rSlots[0]);
            if (!ch_is_closure(onF)) return 0;
            if (__builtin_expect(vm->microtasks == NULL || vm->microtaskTail >= vm->microtaskCap, 0)) return 0;
            hasReaction = 1;
        } else {
            return 0;
        }
    }
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t valSv;
    if (!ch_try_pack_sv_fast(vm, val, &valSv)) return 0;
    if (!ch_interp_wb_inline_noalloc(vm, pOff, valSv)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    const uint32_t newSlots[3] = { (1u << 3) | CH_STAG_SMI, valSv, CH_SV_UNDEFINED };
    memcpy(vm->cageBase + pOff + sizeof(ChObjectCell), newSlots, sizeof(newSlots));
    if (hasReaction) {
        (void)ch_interp_queue_microtask_noalloc(vm, onF, val, 1u, 0u);
    }
    return 1;
}

/* Shared inline C fast path for allocating a pending async Promise cell. 100% call-free. */
CH_HOT_INLINE int ch_interp_async_promise_fast(ChVmState *vm, uint64_t *out) {
    if (__builtin_expect(vm->gcStress != 0 || vm->promiseCtor == 0u ||
            vm->promiseProto == 0u || vm->promiseShapeId == 0u, 0)) return 0;
    const uint32_t pSz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (__builtin_expect(off + pSz > vm->nurseryEnd || off + pSz < off, 0)) return 0;
    vm->nurseryPtr = off + pSz;
    ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
    memcpy(vm->cageBase + off, &oc, sizeof(oc));
    const uint32_t slots[4] = { CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(vm->cageBase + off + sizeof(ChObjectCell), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

/* Shared inline C fast path for Promise.resolve(v), and for __ch_promise_resolve(v) with a primitive `v`
 * (an async function always returns a new promise). 100% call-free. */
CH_HOT_INLINE int ch_interp_promise_resolve_fast(
    ChVmState *vm, uint32_t kind, uint64_t thisVal, uint64_t v, uint64_t *out
) {
    if (__builtin_expect(vm->gcStress != 0 || vm->promiseCtor == 0u ||
            vm->promiseProto == 0u || vm->promiseShapeId == 0u, 0)) return 0;
    if (__builtin_expect(kind == CH_NATIVE_FAST_PROMISE_RESOLVE && thisVal != vm->promiseCtor, 0)) return 0;
    if (!ch_is_object(v) && !ch_is_closure(v)) {
        const uint32_t pSz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
        /* Reserve headroom for both optional boxed double (16 B) and Promise cell (32 B). */
        if (__builtin_expect(vm->nurseryPtr + pSz + 24u > vm->nurseryEnd ||
                vm->nurseryPtr + pSz + 24u < vm->nurseryPtr, 0)) return 0;
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, v, &sv)) return 0;
        const uint32_t off = vm->nurseryPtr;
        if (__builtin_expect(off + pSz > vm->nurseryEnd || off + pSz < off, 0)) return 0;
        vm->nurseryPtr = off + pSz;
        ChObjectCell oc = { { CH_CELL_OBJECT, 0u, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
        memcpy(vm->cageBase + off, &oc, sizeof(oc));
        const uint32_t slots[4] = { (1u << 3) | CH_STAG_SMI, sv, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
        memcpy(vm->cageBase + off + sizeof(ChObjectCell), slots, sizeof(slots));
        *out = CH_PTAG_OBJECT | (uint64_t)off;
        return 1;
    }
    uint32_t vOff = 0u;
    if (ch_interp_is_pristine_promise(vm, vm->cageBase, v, &vOff)) {
        *out = v;
        return 1;
    }
    return 0;
}

/* Shared C fast path for awaiting `awaited` and resuming single closure `stepFn(val, isRej)`.
 * 100% call-free for spill-free preserve_none tail-call handlers. */
CH_HOT_INLINE int ch_interp_await_then_step_fast(ChVmState *vm, uint64_t awaited, uint64_t stepFn) {
    if (vm->gcStress != 0 || !ch_is_closure(stepFn)) return 0;
    if (!ch_is_object(awaited) && !ch_is_closure(awaited)) {
        return ch_interp_queue_microtask_noalloc(vm, stepFn, awaited, 1u, 0u);
    }
    const uint8_t *cage = vm->cageBase;
    uint32_t vOff = 0u;
    if (!ch_interp_is_pristine_promise(vm, cage, awaited, &vOff)) return 0;
    uint32_t pSlots[3];
    memcpy(pSlots, cage + vOff + sizeof(ChObjectCell), sizeof(pSlots));
    if (pSlots[0] == ((1u << 3) | CH_STAG_SMI)) {
        const uint64_t res = ch_unpack_sv(cage, pSlots[1]);
        return ch_interp_queue_microtask_noalloc(vm, stepFn, res, 1u, 0u);
    }
    if (pSlots[0] == ((2u << 3) | CH_STAG_SMI) && pSlots[2] == CH_SV_UNDEFINED) {
        const uint64_t res = ch_unpack_sv(cage, pSlots[1]);
        return ch_interp_queue_microtask_noalloc(vm, stepFn, res, 1u, CH_MICROTASK_FLAG_ARG1_TRUE);
    }
    if (pSlots[0] == CH_STAG_SMI && pSlots[2] == CH_SV_UNDEFINED) {
        const uint32_t sOff = ch_as_ptr(stepFn);
        if (sOff == 0u) return 0;
        const uint32_t stepSv = sOff | CH_STAG_CLOSURE;
        if (!ch_interp_wb_inline_noalloc(vm, vOff, stepSv)) return 0;
        memcpy(vm->cageBase + vOff + sizeof(ChObjectCell) + 8u, &stepSv, 4);
        return 1;
    }
    return 0;
}

/* `await` of a pending promise that has reactions already, and of a rejected promise that the host does not know yet:
 * the cases that ch_interp_await_then_step_fast leaves. */
static __attribute__((noinline)) int ch_interp_await_next_reaction(ChVmState *vm, uint64_t awaited, uint64_t stepFn) {
    uint32_t pOff = 0u;
    if (vm->gcStress != 0u || !ch_is_closure(stepFn) || ch_as_ptr(stepFn) == 0u ||
        !ch_interp_is_pristine_promise(vm, vm->cageBase, awaited, &pOff)) {
        return 0;
    }
    uint32_t pSlots[3];
    memcpy(pSlots, vm->cageBase + pOff + sizeof(ChObjectCell), sizeof(pSlots));
    if (pSlots[0] == ((2u << 3) | CH_STAG_SMI) && ch_interp_can_handle_settled(vm, pSlots[2])) {
        if (!ch_interp_queue_microtask_fast(vm, stepFn, ch_unpack_sv(vm->cageBase, pSlots[1]), 1u, CH_MICROTASK_FLAG_ARG1_TRUE)) return 0;
        ch_interp_clear_reactions(vm, pOff);
        return 1;
    }
    if (pSlots[0] != CH_STAG_SMI ||
        ch_interp_reaction_room(vm, vm->cageBase, pSlots[2]) > (uint64_t)(vm->nurseryEnd - vm->nurseryPtr)) {
        return 0;
    }
    ch_interp_add_reaction(vm, pOff, ch_as_ptr(stepFn) | CH_STAG_CLOSURE);
    return 1;
}

/* `arr.pop()`: the same fast case as the Swift Array.prototype.pop. */
static __attribute__((noinline)) int ch_interp_array_pop(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    const uint8_t *cage = vm->cageBase;
    if (!ch_is_object(thisVal)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0 ||
        ac.header.extra == 0 || ac.storage == 0) {
        return 0;
    }
    /* The element read is the CH_CELL_ARRAY case of ch_get_elem_fast. */
    const uint32_t idx = ac.header.extra - 1u;
    if (idx >= 2147483647u) return 0;
    uint64_t v;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (idx >= dlen) return 0;
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
        v = ch_f64_to_u64(d);
    } else {
        uint32_t slen;
        memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
        if (idx >= slen) return 0;
        uint32_t sv;
        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
        if (sv == CH_SV_EMPTY) return 0;
        v = ch_unpack_sv(cage, sv);
    }
    uint8_t *mcage = vm->cageBase;
    memcpy(mcage + off + offsetof(ChArrayCell, header.extra), &idx, 4);
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        memcpy(mcage + ac.storage + offsetof(ChDoubleArrayCell, len), &idx, 4);
    } else {
        memcpy(mcage + ac.storage + offsetof(ChSmallValueArrayCell, len), &idx, 4);
    }
    *out = v;
    return 1;
}

/* `arr.slice(start, end)` with Number or undefined bounds on a packed array whose species is %Array%
 * (ch_interp_array_species_plain). */
static __attribute__((noinline)) int ch_interp_array_slice(ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const uint8_t *cage = vm->cageBase;
    if (argc > 2u || !ch_is_object(thisVal)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (!ch_interp_array_species_plain(vm, cage, &ac) || !ch_interp_dense(cage, &ac, &src)) return 0;
    double sd = 0.0, ed = (double)src.len;
    if (argc >= 1u && args[0] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[0])) return 0;
        sd = ch_u64_to_f64(args[0]);
    }
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        ed = ch_u64_to_f64(args[1]);
    }
    const uint32_t s = ch_interp_rel_index(sd, src.len);
    const uint32_t e = ch_interp_rel_index(ed, src.len);
    const uint32_t n = e > s ? e - s : 0u;
    if (!src.isDouble && !ch_interp_svs_packed(src.el, s, n)) return 0;
    uint8_t *dst;
    if (!ch_interp_new_dense(vm, n, src.isDouble, out, &dst)) return 0;
    const size_t w = src.isDouble ? 8u : 4u;
    if (n > 0) memcpy(dst, src.el + (size_t)s * w, (size_t)n * w);
    return 1;
}

static int ch_interp_call_builtin_body(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);
static int ch_interp_call_builtin(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const uint32_t savedNP = vm->nurseryPtr;
    const int ok = ch_interp_call_builtin_body(vm, kind, thisVal, args, argc, out);
    /* ch_interp_to_string_fast and ch_interp_number_to_fixed stamp vm->allocFlags on their one cell. */
    if (__builtin_expect(vm->nurseryPtr != savedNP, 0) && kind != CH_NATIVE_FAST_TO_STRING && kind != CH_NATIVE_FAST_NUMBER_TO_FIXED) {
        CH_MARK_DIRECT_UNSTAMPED(vm);
    }
    return ok;
}
static int ch_interp_call_builtin_body(ChVmState *vm, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const uint8_t *cage = vm->cageBase;
    switch (kind) {
    case CH_NATIVE_FAST_FN_APPLY:
    case CH_NATIVE_FAST_FN_CALL:
    case CH_NATIVE_FAST_REFLECT_APPLY: {
        /* apply / call on a builtin that has its own C fast path (for example `Math.max(...xs)`,
         * which the compiler emits as __ch_call_with_this(Math.max, Math, xs)). Closure targets push a frame in
         * ch_interp_apply_frame instead. */
        uint64_t target, thisArg, list;
        const uint64_t *raw;
        uint32_t rawN;
        if (!ch_interp_apply_parts(kind, thisVal, args, argc, &target, &thisArg, &list, &raw, &rawN)) return 0;
        if (!ch_is_object(target)) return 0;
        const uint32_t tOff = ch_as_ptr(target);
        if (tOff == 0) return 0;
        ChCellHeader th;
        memcpy(&th, cage + tOff, sizeof(th));
        if (th.kind != CH_CELL_NATIVE_FN || (th.flags & CH_FLAG_JSI_HOST_FN) != 0 || th.aux == CH_NATIVE_FAST_NONE ||
            th.aux == CH_NATIVE_FAST_FN_APPLY || th.aux == CH_NATIVE_FAST_FN_CALL || th.aux == CH_NATIVE_FAST_REFLECT_APPLY) {
            return 0;
        }
        if (raw != NULL) return ch_interp_call_builtin(vm, th.aux, thisArg, raw, rawN, out);
        if (th.aux == CH_NATIVE_FAST_STR_FROM_CHAR_CODE) {
            return ch_interp_str_from_char_code_list(vm, list, out);
        }
        return ch_interp_apply_builtin_list(vm, th.aux, thisArg, list, out);
    }
    case CH_NATIVE_FAST_REQUIRE_OBJ:
        /* Destructuring source check: null and undefined throw (on the Swift path). */
        if (argc < 1u || args[0] == CH_ETAG_UNDEFINED || args[0] == CH_ETAG_NULL) return 0;
        *out = args[0];
        return 1;
    case CH_NATIVE_FAST_TO_PROP_KEY: {
        const uint64_t v = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
        if (ch_is_string(v)) {
            *out = v;
            return 1;
        }
        if (ch_is_number(v)) {
            const double d = ch_u64_to_f64(v);
            if (d >= 0.0 && d <= 4294967294.0 && trunc(d) == d) {
                *out = v;
                return 1;
            }
            return 0;
        }
        if (ch_is_cell(v)) {
            const uint32_t off = ch_as_ptr(v);
            if (off != 0) {
                ChCellHeader h;
                memcpy(&h, cage + off, sizeof(h));
                if (h.kind == CH_CELL_SYMBOL) {
                    *out = v;
                    return 1;
                }
            }
        }
        return 0;
    }
    case CH_NATIVE_FAST_MATH_FLOOR:
    case CH_NATIVE_FAST_MATH_CEIL:
    case CH_NATIVE_FAST_MATH_TRUNC:
    case CH_NATIVE_FAST_MATH_ABS:
    case CH_NATIVE_FAST_MATH_SQRT:
    case CH_NATIVE_FAST_MATH_ROUND: {
        double x = NAN;
        if (argc > 0) {
            if (!ch_is_number(args[0])) return 0;
            x = ch_u64_to_f64(args[0]);
        }
        double r;
        switch (kind) {
        case CH_NATIVE_FAST_MATH_FLOOR: r = floor(x); break;
        case CH_NATIVE_FAST_MATH_CEIL: r = ceil(x); break;
        case CH_NATIVE_FAST_MATH_TRUNC: r = trunc(x); break;
        case CH_NATIVE_FAST_MATH_ABS: r = fabs(x); break;
        case CH_NATIVE_FAST_MATH_SQRT: r = sqrt(x); break;
        default:
            /* Same steps as the Swift Math.round. */
            if (!isfinite(x) || x == 0.0) { r = x; }
            else if (x < 0.0 && x >= -0.5) { r = -0.0; }
            else if (x > 0.0 && x < 0.5) { r = 0.0; }
            else {
                const double f = floor(x);
                r = (x - f >= 0.5) ? f + 1.0 : f;
            }
            break;
        }
        *out = ch_f64_to_u64(r);
        return 1;
    }
    case CH_NATIVE_FAST_MATH_MIN:
    case CH_NATIVE_FAST_MATH_MAX: {
        for (uint32_t i = 0; i < argc; i++) {
            if (!ch_is_number(args[i])) return 0;
        }
        const int isMax = (kind == CH_NATIVE_FAST_MATH_MAX);
        double m = isMax ? -INFINITY : INFINITY;
        int sawNaN = 0;
        for (uint32_t i = 0; i < argc; i++) {
            const double n = ch_u64_to_f64(args[i]);
            if (isnan(n)) { sawNaN = 1; continue; }
            if (!sawNaN) {
                if (isMax ? (n > m || (n == 0.0 && m == 0.0 && !signbit(n) && signbit(m)))
                          : (n < m || (n == 0.0 && m == 0.0 && signbit(n) && !signbit(m)))) {
                    m = n;
                }
            }
        }
        *out = ch_f64_to_u64(sawNaN ? NAN : m);
        return 1;
    }
    case CH_NATIVE_FAST_MATH_POW: {
        if (argc < 2u || !ch_is_number(args[0]) || !ch_is_number(args[1])) return 0;
        *out = ch_f64_to_u64(ch_js_math_pow(ch_u64_to_f64(args[0]), ch_u64_to_f64(args[1])));
        return 1;
    }
    /* The same libm functions as the Swift builtins and the AOT code. */
    case CH_NATIVE_FAST_MATH_SIN:
    case CH_NATIVE_FAST_MATH_COS:
    case CH_NATIVE_FAST_MATH_LOG:
    case CH_NATIVE_FAST_MATH_EXP:
    case CH_NATIVE_FAST_MATH_CLZ32: {
        if (argc < 1u || !ch_is_number(args[0])) return 0;
        const double x = ch_u64_to_f64(args[0]);
        double r;
        switch (kind) {
        case CH_NATIVE_FAST_MATH_SIN: r = sin(x); break;
        case CH_NATIVE_FAST_MATH_COS: r = cos(x); break;
        case CH_NATIVE_FAST_MATH_LOG: r = log(x); break;
        case CH_NATIVE_FAST_MATH_EXP: r = exp(x); break;
        default: r = ch_js_math_clz32(x); break;
        }
        *out = ch_f64_to_u64(r);
        return 1;
    }
    case CH_NATIVE_FAST_MATH_ATAN2:
    case CH_NATIVE_FAST_MATH_IMUL: {
        if (argc < 2u || !ch_is_number(args[0]) || !ch_is_number(args[1])) return 0;
        const double a = ch_u64_to_f64(args[0]);
        const double b = ch_u64_to_f64(args[1]);
        *out = ch_f64_to_u64(kind == CH_NATIVE_FAST_MATH_IMUL ? ch_js_math_imul(a, b) : atan2(a, b));
        return 1;
    }
    case CH_NATIVE_FAST_TDZ_GET: {
        /* The sentinel of an uninitialized variable is an object without a prototype. The Swift
         * function compares such objects with the sentinel and throws the ReferenceError. */
        if (argc < 1u) return 0;
        if (ch_is_object(args[0])) {
            const uint32_t off = ch_as_ptr(args[0]);
            if (off == 0u) return 0;
            ChObjectCell oc;
            memcpy(&oc, cage + off, sizeof(ChCellHeader));
            if (oc.header.kind == CH_CELL_OBJECT) {
                memcpy(&oc, cage + off, sizeof(oc));
                if (oc.proto == 0u) return 0;
            }
        }
        *out = args[0];
        return 1;
    }
    case CH_NATIVE_FAST_STR_CHAR_CODE_AT: {
        return ch_string_char_code_at_c(vm, thisVal, argc > 0u ? args[0] : CH_ETAG_UNDEFINED, out);
    }
    case CH_NATIVE_FAST_STR_CHAR_AT:
        if (argc >= 1u && ch_ascii_string_index(vm, thisVal, args[0], out)) return 1;
        return ch_string_char_at_c(vm, thisVal, argc > 0u ? args[0] : CH_ETAG_UNDEFINED, 0, out);
    case CH_NATIVE_FAST_BOOLEAN:
        *out = (argc > 0u && ch_inline_truthy_cage(cage, args[0])) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    case CH_NATIVE_FAST_STR_STARTS_WITH:
    case CH_NATIVE_FAST_STR_ENDS_WITH:
    case CH_NATIVE_FAST_STR_INCLUDES:
    case CH_NATIVE_FAST_STR_INDEX_OF:
        return ch_interp_string_match_ascii(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_SUBSTRING:
    case CH_NATIVE_FAST_STR_SLICE:
    case CH_NATIVE_FAST_STR_SUBSTR:
        return ch_interp_string_slice_ascii(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_CONCAT: {
        /* The same path as `a + b + c` */
        if (!ch_is_string(thisVal)) return 0;
        uint64_t acc = thisVal;
        for (uint32_t i = 0; i < argc; i++) {
            if (!ch_concat_str_fast(vm, acc, args[i], &acc)) return 0;
        }
        *out = acc;
        return 1;
    }
    case CH_NATIVE_FAST_HAS_OWN_PROPERTY:
        return argc >= 1 && ch_object_has_own(vm, thisVal, args[0], out);
    case CH_NATIVE_FAST_OBJECT_HAS_OWN:
        return argc >= 2 && ch_object_has_own(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_IN:
        return argc >= 2 && ch_object_has_property(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_REFLECT_HAS:
        return argc >= 2 && ch_object_has_property(vm, args[1], args[0], out);
    case CH_NATIVE_FAST_REFLECT_GET: {
        /* Data properties only: a getter needs the receiver. */
        if (argc < 2) return 0;
        const uint32_t atom = ch_elem_key_atom(vm, vm->cageBase, args[0], args[1]);
        uint64_t val;
        if (atom == 0u || chamois_cached_get(vm, args[0], atom, &val) != 1) return 0;
        *out = val;
        return 1;
    }
    case CH_NATIVE_FAST_OBJECT_IS: {
        /* SameValue (JSVM.sameValue). Distinct strings and distinct cells (BigInts) can still be
         * equal by content, so they take the Swift path. */
        const uint64_t a = argc > 0 ? args[0] : CH_ETAG_UNDEFINED;
        const uint64_t b = argc > 1 ? args[1] : CH_ETAG_UNDEFINED;
        if (ch_is_number(a) && ch_is_number(b)) {
            const double x = ch_u64_to_f64(a);
            const double y = ch_u64_to_f64(b);
            int same;
            if (isnan(x) && isnan(y)) same = 1;
            else if (x == 0.0 && y == 0.0) same = (signbit(x) != 0) == (signbit(y) != 0);
            else same = (x == y);
            *out = same ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        if (a == b) {
            *out = CH_ETAG_TRUE;
            return 1;
        }
        if ((ch_is_string(a) && ch_is_string(b)) || (ch_is_cell(a) && ch_is_cell(b))) return 0;
        *out = CH_ETAG_FALSE;
        return 1;
    }
    case CH_NATIVE_FAST_OBJECT_DEFINE_PROPERTY:
        return ch_object_define_property(vm, args, argc, out, 0);
    case CH_NATIVE_FAST_REFLECT_DEFINE_PROPERTY:
        return ch_object_define_property(vm, args, argc, out, 1);
    case CH_NATIVE_FAST_OBJECT_GET_OWN_PROP_DESC:
        return ch_object_get_own_property_descriptor(vm, args, argc, out);
    case CH_NATIVE_FAST_DATE_GET_TIME: {
        if (!ch_is_object(thisVal) || vm->dateShapeId == 0) return 0;
        const uint32_t off = ch_as_ptr(thisVal);
        if (off == 0) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind != CH_CELL_OBJECT || hdr.extra != vm->dateShapeId || hdr.aux < 1u) return 0;
        uint32_t sv = 0;
        memcpy(&sv, cage + off + sizeof(ChObjectCell), 4);
        uint64_t val = ch_unpack_sv(cage, sv);
        if (!ch_is_number(val)) return 0;
        *out = val;
        return 1;
    }
    case CH_NATIVE_FAST_DATE_PARSE:
        return argc >= 1u && ch_interp_date_parse_iso(cage, args[0], out);
    case CH_NATIVE_FAST_BIGINT_CTOR:
        return argc >= 1u && ch_interp_bigint_from_str(vm, args[0], out);
    case CH_NATIVE_FAST_SYMBOL_FOR: {
        if (argc < 1u || !ch_is_string(args[0])) return 0;
        uint64_t lo, hi;
        uint32_t len, cIdx;
        if (!ch_byval_pack_key16(cage, args[0], &lo, &hi, &len, &cIdx, 0)) return 0;
        const ChSymForEntry *e = &vm->symForCache[cIdx & (CH_SYMFOR_CACHE_SIZE - 1u)];
        if (e->sym == 0 || e->keyLo != lo || e->keyHi != hi || e->keyLen != len) return 0;
        *out = e->sym;
        return 1;
    }
    case CH_NATIVE_FAST_TO_STRING:
        return argc >= 1 && ch_interp_to_string_fast(vm, args[0], out);
    case CH_NATIVE_FAST_TPL_PRIM: {
        const uint64_t v = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
        if (ch_is_number(v) || ch_is_string(v) ||
            v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL ||
            v == CH_ETAG_TRUE || v == CH_ETAG_FALSE) {
            *out = v;
            return 1;
        }
        return 0;
    }
    case CH_NATIVE_FAST_TEMPLATE_CONCAT:
        return ch_interp_tpl_concat(vm, args, argc, out);
    case CH_NATIVE_FAST_STR_SPLIT:
        if (argc >= 1u && ch_is_object(args[0])) {
            return ch_interp_str_split_regexp(vm, thisVal, args, argc, out);
        }
        return ch_interp_string_split(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_MATCH:
        return argc >= 1u && ch_interp_str_match_regexp(vm, thisVal, args[0], out);
    case CH_NATIVE_FAST_STR_LOCALE_COMPARE:
        return argc == 1u && ch_interp_str_locale_compare(vm, thisVal, args[0], out);
    case CH_NATIVE_FAST_MAP_KEYS:
        return ch_interp_coll_make_iter(vm, thisVal, 0u, 0u, out);
    case CH_NATIVE_FAST_MAP_VALUES:
        return ch_interp_coll_make_iter(vm, thisVal, 0u, 1u, out);
    case CH_NATIVE_FAST_MAP_ENTRIES:
        return ch_interp_coll_make_iter(vm, thisVal, 0u, 2u, out);
    case CH_NATIVE_FAST_SET_VALUES:
        return ch_interp_coll_make_iter(vm, thisVal, 1u, 1u, out);
    case CH_NATIVE_FAST_SET_ENTRIES:
        return ch_interp_coll_make_iter(vm, thisVal, 1u, 2u, out);
    case CH_NATIVE_FAST_ARRAY_KEYS:
    case CH_NATIVE_FAST_ARRAY_VALUES:
    case CH_NATIVE_FAST_ARRAY_ENTRIES:
        return ch_interp_array_make_iter(vm, thisVal, 0u, kind - CH_NATIVE_FAST_ARRAY_KEYS, out);
    case CH_NATIVE_FAST_TA_KEYS:
    case CH_NATIVE_FAST_TA_VALUES:
    case CH_NATIVE_FAST_TA_ENTRIES:
        return ch_interp_array_make_iter(vm, thisVal, 1u, kind - CH_NATIVE_FAST_TA_KEYS, out);
    case CH_NATIVE_FAST_ITER_SELF:
        *out = thisVal;
        return 1;
    case CH_NATIVE_FAST_NUMBER_TO_FIXED:
        return ch_interp_number_to_fixed(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_DV_GET_U8:
    case CH_NATIVE_FAST_DV_SET_U8:
    case CH_NATIVE_FAST_DV_GET_I8:
    case CH_NATIVE_FAST_DV_SET_I8:
    case CH_NATIVE_FAST_DV_GET_U16:
    case CH_NATIVE_FAST_DV_SET_U16:
    case CH_NATIVE_FAST_DV_GET_I16:
    case CH_NATIVE_FAST_DV_SET_I16:
    case CH_NATIVE_FAST_DV_GET_U32:
    case CH_NATIVE_FAST_DV_SET_U32:
    case CH_NATIVE_FAST_DV_GET_I32:
    case CH_NATIVE_FAST_DV_SET_I32:
    case CH_NATIVE_FAST_DV_GET_F32:
    case CH_NATIVE_FAST_DV_SET_F32:
    case CH_NATIVE_FAST_DV_GET_F64:
    case CH_NATIVE_FAST_DV_SET_F64:
        return ch_interp_dv_op(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_FROM_CHAR_CODE:
        return ch_interp_str_from_char_code(vm, args, argc, out);
    case CH_NATIVE_FAST_MAP_GET:
    case CH_NATIVE_FAST_MAP_HAS:
    case CH_NATIVE_FAST_MAP_SET:
    case CH_NATIVE_FAST_SET_HAS:
    case CH_NATIVE_FAST_SET_ADD:
    case CH_NATIVE_FAST_MAP_DELETE:
    case CH_NATIVE_FAST_SET_DELETE:
    case CH_NATIVE_FAST_MAP_CLEAR:
    case CH_NATIVE_FAST_SET_CLEAR:
    case CH_NATIVE_FAST_WEAKMAP_GET:
    case CH_NATIVE_FAST_WEAKMAP_HAS:
    case CH_NATIVE_FAST_WEAKMAP_SET:
    case CH_NATIVE_FAST_WEAKMAP_DELETE:
    case CH_NATIVE_FAST_WEAKSET_HAS:
    case CH_NATIVE_FAST_WEAKSET_ADD:
    case CH_NATIVE_FAST_WEAKSET_DELETE:
        return ch_interp_coll_op(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_TRIM:
        return ch_interp_string_trim_ascii(vm, thisVal, 3u, out);
    case CH_NATIVE_FAST_STR_TRIM_START:
        return ch_interp_string_trim_ascii(vm, thisVal, 1u, out);
    case CH_NATIVE_FAST_STR_TRIM_END:
        return ch_interp_string_trim_ascii(vm, thisVal, 2u, out);
    case CH_NATIVE_FAST_STR_REPEAT:
        return ch_interp_string_repeat(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_LAST_INDEX_OF:
        return ch_interp_string_last_index_of(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_AT:
        return ch_interp_string_at(vm, thisVal, args, argc, out) ||
               ch_string_at_c(vm, thisVal, argc > 0u ? args[0] : CH_ETAG_UNDEFINED, out);
    case CH_NATIVE_FAST_ARRAY_AT:
        return ch_interp_array_at(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_REVERSE:
        return ch_interp_array_reverse(vm, thisVal, out);
    case CH_NATIVE_FAST_ARRAY_FILL:
        return ch_interp_array_fill(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_LAST_INDEX_OF:
        return ch_interp_array_last_index_of(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_TO_UPPER:
    case CH_NATIVE_FAST_STR_TO_LOWER:
        return ch_interp_string_case(vm, thisVal, kind == CH_NATIVE_FAST_STR_TO_UPPER, out);
    case CH_NATIVE_FAST_SUPER_GET: {
        /* An own data property of the home object's [[Prototype]]: the receiver only matters for
         * accessors, which the byValGet cache never holds. */
        if (argc < 3 || !ch_is_object(args[0]) || !ch_is_string(args[2])) return 0;
        const uint32_t home = ch_as_ptr(args[0]);
        if (home == 0) return 0;
        ChCellHeader hh;
        memcpy(&hh, cage + home, sizeof(hh));
        if (hh.kind != CH_CELL_OBJECT) return 0;
        uint32_t proto;
        memcpy(&proto, cage + home + offsetof(ChObjectCell, proto), 4);
        if (proto == 0) return 0;
        return ch_get_elem_fast(vm, cage, CH_PTAG_OBJECT | (uint64_t)proto, args[2], out);
    }
    case CH_NATIVE_FAST_GET_PROTOTYPE_OF: {
        /* Plain objects, arrays, and closures (JSVM.getPrototypeOfThrowing). */
        if (argc < 1 || !(ch_is_object(args[0]) || ch_is_closure(args[0]))) return 0;
        const uint32_t off = ch_as_ptr(args[0]);
        if (off == 0) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        uint32_t proto;
        if (ch_is_closure(args[0])) {
            /* The own-property object's proto, else the default (JSVM.closureDefaultProto) for a
             * plain function of the active realm. */
            uint32_t pad;
            memcpy(&pad, cage + off + offsetof(ChClosureCell, pad), sizeof(pad));
            if (pad != 0) {
                memcpy(&proto, cage + pad + offsetof(ChObjectCell, proto), 4);
            } else {
                const uint32_t denseId = ch_resolve_dense_fn_id(vm, hdr.extra);
                if (denseId == UINT32_MAX) return 0;
                const ChFuncMeta *m = &vm->funcs[denseId];
                if ((m->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0 || (m->pad1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast || vm->functionProto == 0) return 0;
                proto = vm->functionProto;
            }
        } else if (hdr.kind == CH_CELL_OBJECT) {
            memcpy(&proto, cage + off + offsetof(ChObjectCell, proto), 4);
        } else if (hdr.kind == CH_CELL_ARRAY) {
            memcpy(&proto, cage + off + offsetof(ChArrayCell, proto), 4);
        } else {
            return 0;
        }
        if (proto == 0) {
            *out = CH_ETAG_NULL;
            return 1;
        }
        ChCellHeader ph;
        memcpy(&ph, cage + proto, sizeof(ph));
        *out = (ph.kind == CH_CELL_CLOSURE ? CH_PTAG_CLOSURE : CH_PTAG_OBJECT) | (uint64_t)proto;
        return 1;
    }
    case CH_NATIVE_FAST_ARRAY_IS_ARRAY: {
        /* JSVM.isArrayThrowing: arrays, and the Array.prototype object of a realm. Proxies and
         * VMs with extra realms take the Swift path. */
        const uint64_t v = argc > 0 ? args[0] : CH_ETAG_UNDEFINED;
        if (!ch_is_object(v)) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        const uint32_t off = ch_as_ptr(v);
        if (off == 0) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY) {
            *out = CH_ETAG_TRUE;
            return 1;
        }
        if (hdr.kind == CH_CELL_PROXY || vm->allFunctionProtoCount != 0) return 0;
        *out = off == vm->arrayProto ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    case CH_NATIVE_FAST_FOR_IN_KEYS:
        return argc >= 1 && (ch_for_in_cache_lookup(vm, args[0], out) || ch_object_for_in_keys_cold(vm, args[0], out));
    case CH_NATIVE_FAST_FOR_IN_HAS:
        return argc >= 2 && ch_interp_for_in_has(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_ARRAY_ITER_NEXT:
        return ch_interp_array_iter_next(vm, thisVal, out);
    case CH_NATIVE_FAST_MAP_ITER_NEXT:
    case CH_NATIVE_FAST_SET_ITER_NEXT:
    case CH_NATIVE_FAST_STRING_ITER_NEXT:
        return ch_interp_raw_iter_next(vm, thisVal, kind, out);
    case CH_NATIVE_FAST_STRING_ITER:
        return ch_interp_make_string_iter(vm, thisVal, out);
    case CH_NATIVE_FAST_ITER_STEP: {
        /* __ch_iter_step(iterator, next): runs `next` in C for Array, Map, Set, or string iterators. */
        if (argc < 2 || !ch_is_object(args[1])) return 0;
        const uint32_t nOff = ch_as_ptr(args[1]);
        if (nOff == 0) return 0;
        ChCellHeader nh;
        memcpy(&nh, cage + nOff, sizeof(nh));
        if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0) return 0;
        if (nh.aux == CH_NATIVE_FAST_ARRAY_ITER_NEXT) return ch_interp_array_iter_next(vm, args[0], out);
        if (nh.aux == CH_NATIVE_FAST_MAP_ITER_NEXT || nh.aux == CH_NATIVE_FAST_SET_ITER_NEXT ||
            nh.aux == CH_NATIVE_FAST_STRING_ITER_NEXT) {
            return ch_interp_raw_iter_next(vm, args[0], nh.aux, out);
        }
        return 0;
    }
    case CH_NATIVE_FAST_GET_ITER:
        return argc >= 1 && ch_interp_get_array_iter(vm, args[0], out);
    case CH_NATIVE_FAST_PLAIN_ARRAY:
        *out = argc >= 1 && ch_interp_plain_array(vm, args[0]) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    case CH_NATIVE_FAST_ITER_CLOSE:
        if (argc < 1 || !ch_interp_array_iter_close(vm, args[0])) return 0;
        *out = CH_ETAG_UNDEFINED;
        return 1;
    case CH_NATIVE_FAST_SPREAD_INTO:
        if (argc < 2 || !ch_interp_spread_array(vm, args[0], args[1], argc > 2u ? ch_interp_spread_reserve(args[2]) : 0u)) return 0;
        *out = args[0];
        return 1;
    case CH_NATIVE_FAST_SPREAD_NEW:
        return argc >= 2u && ch_interp_spread_new(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_OBJ_REST:
        return argc >= 2u && ch_object_rest(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_TO_NUMERIC:
        if (argc >= 1u) {
            const uint64_t v = args[0];
            if (ch_is_number(v)) { *out = v; return 1; }
            if (v == CH_ETAG_FALSE || v == CH_ETAG_NULL) { *out = ch_f64_to_u64_nonan(0.0); return 1; }
            if (v == CH_ETAG_TRUE) { *out = ch_f64_to_u64_nonan(1.0); return 1; }
            if (v == CH_ETAG_UNDEFINED) { *out = ch_f64_to_u64(NAN); return 1; }
        }
        return 0;
    case CH_NATIVE_FAST_BIND_THIS_CELL: {
        /* __ch_bind_this_cell(thisCell, inst): bind an uninitialized derived-ctor `this` cell. */
        if (argc < 2u || !ch_is_cell(args[0])) return 0;
        const uint32_t off = ch_as_ptr(args[0]);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind != CH_CELL_UPVAL_CELL) return 0;
        uint32_t prevSv;
        memcpy(&prevSv, cage + off + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prevSv != CH_SV_EMPTY, 0)) return 0; /* Swift throws ReferenceError */
        uint32_t sv;
        if (!ch_try_pack_sv_fast(vm, args[1], &sv)) return 0;
        memcpy(vm->cageBase + off + offsetof(ChUpvalCell, slot), &sv, 4);
        ch_check_write_barrier(vm, off, sv);
        *out = args[1];
        return 1;
    }
    case CH_NATIVE_FAST_PEEK_THIS_CELL: {
        /* __ch_peek_this_cell(thisCell): read derived-ctor `this` cell without TDZ throw. */
        if (argc < 1u || !ch_is_cell(args[0])) return 0;
        const uint32_t off = ch_as_ptr(args[0]);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind != CH_CELL_UPVAL_CELL) return 0;
        uint32_t sv;
        memcpy(&sv, cage + off + offsetof(ChUpvalCell, slot), 4);
        *out = ch_unpack_sv(cage, sv);
        return 1;
    }
    case CH_NATIVE_FAST_OBJECT_KEYS:
        return argc >= 1 && ch_object_keys(vm, args[0], out);
    case CH_NATIVE_FAST_OBJECT_VALUES:
        return argc >= 1 && ch_object_values(vm, args[0], out);
    case CH_NATIVE_FAST_OBJECT_ENTRIES:
        return argc >= 1 && ch_object_entries(vm, args[0], out);
    case CH_NATIVE_FAST_OBJECT_CREATE: {
        if (vm->gcStress != 0 || argc < 1u || argc > 2u) return 0;
        if (argc == 2u && args[1] != CH_ETAG_UNDEFINED) return 0;
        uint32_t protoOff = 0u;
        if (args[0] == CH_ETAG_NULL) {
            protoOff = 0u;
        } else if (ch_is_object(args[0])) {
            protoOff = ch_as_ptr(args[0]);
            if (protoOff == 0u) return 0;
        } else {
            return 0;
        }
        const uint32_t sz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
        const uint32_t off = vm->nurseryPtr;
        const uint32_t next = off + sz;
        if (next > vm->nurseryEnd || next < off) return 0;
        vm->nurseryPtr = next;
        ChObjectCell oc = { { CH_CELL_OBJECT, 0u, 4u, 0u }, 0u, protoOff };
        memcpy(vm->cageBase + off, &oc, sizeof(oc));
        const uint32_t slots[4] = { CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
        memcpy(vm->cageBase + off + sizeof(ChObjectCell), slots, sizeof(slots));
        *out = CH_PTAG_OBJECT | (uint64_t)off;
        return 1;
    }
    case CH_NATIVE_FAST_PROMISE_RESOLVE:
    case CH_NATIVE_FAST_ASYNC_PROMISE_RESOLVE: {
        const uint64_t v = argc >= 1u ? args[0] : CH_ETAG_UNDEFINED;
        if (kind == CH_NATIVE_FAST_ASYNC_PROMISE_RESOLVE && (ch_is_object(v) || ch_is_closure(v))) {
            return ch_interp_async_promise_fast(vm, out) && ch_interp_settle_promise(vm, *out, 1u, v);
        }
        return ch_interp_promise_resolve_fast(vm, kind, thisVal, v, out);
    }
    case CH_NATIVE_FAST_ASYNC_PROMISE:
        return ch_interp_async_promise_fast(vm, out);
    case CH_NATIVE_FAST_ASYNC_ITER_STEP_CHECK:
        if (argc >= 1u && (ch_is_object(args[0]) || ch_is_closure(args[0]))) {
            *out = args[0];
            return 1;
        }
        return 0;
    case CH_NATIVE_FAST_ASYNC_RESOLVE: {
        if (argc < 1u) return 0;
        const uint64_t val = argc >= 2u ? args[1] : CH_ETAG_UNDEFINED;
        if (!ch_interp_async_resolve_fast(vm, args[0], val) && !ch_interp_settle_promise(vm, args[0], 1u, val)) return 0;
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_ASYNC_REJECT:
        if (argc < 1u || !ch_interp_settle_promise(vm, args[0], 2u, argc >= 2u ? args[1] : CH_ETAG_UNDEFINED)) return 0;
        *out = CH_ETAG_UNDEFINED;
        return 1;
    case CH_NATIVE_FAST_PROMISE_SETTLE:
        if (argc < 3u || !ch_interp_promise_settle_box(vm, args[0], args[1] == ch_f64_to_u64(2.0) ? 2u : 1u, args[2])) return 0;
        *out = CH_ETAG_UNDEFINED;
        return 1;
    case CH_NATIVE_FAST_PROMISE_THEN:
        return ch_interp_promise_then(vm, thisVal, argc >= 1u ? args[0] : CH_ETAG_UNDEFINED, argc >= 2u ? args[1] : CH_ETAG_UNDEFINED, 0, out);
    case CH_NATIVE_FAST_PROMISE_CATCH:
        return ch_interp_promise_then(vm, thisVal, CH_ETAG_UNDEFINED, argc >= 1u ? args[0] : CH_ETAG_UNDEFINED, 1, out);
    case CH_NATIVE_FAST_AWAIT_THEN: {
        if (vm->gcStress != 0 || argc < 2u || vm->promiseRecShapeId == 0u) return 0;
        const uint64_t awaited = args[0];
        if (argc == 2u) {
            if (!ch_interp_await_then_step_fast(vm, awaited, args[1]) && !ch_interp_await_next_reaction(vm, awaited, args[1])) return 0;
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        const uint64_t onF = args[1];
        const uint64_t onR = args[2];
        if (!ch_is_closure(onF) || !ch_is_closure(onR)) return 0;
        if (!ch_is_object(awaited) && !ch_is_closure(awaited)) {
            if (!ch_interp_queue_microtask_fast(vm, onF, awaited, 1u, 0u)) return 0;
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        uint32_t vOff = 0u;
        if (!ch_interp_is_pristine_promise(vm, cage, awaited, &vOff)) return 0;
        uint32_t pSlots[3];
        memcpy(pSlots, cage + vOff + sizeof(ChObjectCell), sizeof(pSlots));
        if (pSlots[0] == ((1u << 3) | CH_STAG_SMI)) {
            const uint64_t res = ch_unpack_sv(cage, pSlots[1]);
            if (!ch_interp_queue_microtask_fast(vm, onF, res, 1u, 0u)) return 0;
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        if (pSlots[0] == ((2u << 3) | CH_STAG_SMI) && pSlots[2] == CH_SV_UNDEFINED) {
            const uint64_t res = ch_unpack_sv(cage, pSlots[1]);
            if (!ch_interp_queue_microtask_fast(vm, onR, res, 1u, 0u)) return 0;
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        if (pSlots[0] == CH_STAG_SMI && pSlots[2] == CH_SV_UNDEFINED) {
            const uint32_t fOff = ch_as_ptr(onF);
            const uint32_t rOff = ch_as_ptr(onR);
            if (fOff == 0u || rOff == 0u) return 0;
            const uint32_t recSz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
            const uint32_t recOff = vm->nurseryPtr;
            if (recOff + recSz > vm->nurseryEnd || recOff + recSz < recOff) return 0;
            vm->nurseryPtr = recOff + recSz;
            ChObjectCell roc = { { CH_CELL_OBJECT, 0u, 4u, vm->promiseRecShapeId }, 0u, 0u };
            memcpy(vm->cageBase + recOff, &roc, sizeof(roc));
            const uint32_t rSlots[4] = { fOff | CH_STAG_CLOSURE, rOff | CH_STAG_CLOSURE, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
            memcpy(vm->cageBase + recOff + sizeof(ChObjectCell), rSlots, sizeof(rSlots));
            const uint32_t recSv = recOff | CH_STAG_OBJECT;
            memcpy(vm->cageBase + vOff + sizeof(ChObjectCell) + 8u, &recSv, 4);
            ch_check_write_barrier(vm, vOff, recSv);
            *out = CH_ETAG_UNDEFINED;
            return 1;
        }
        return 0;
    }
    case CH_NATIVE_FAST_REGEXP_LITERAL: {
        /* Fast path for __ch_regexp(pattern, flags): hit cached entries directly with slot-3 hint,
         * or allocate on trusted verified bytecode when flags are syntactically canonical. */
        if (argc < 2u) return 0;
        if (__builtin_expect(ch_aot_regexp_literal_fast(vm, args[0], args[1], out), 1)) {
            return 1;
        }
        if (vm->gcStress != 0 || vm->trustVerifiedBytecode == 0 ||
            vm->regExpShapeId == 0 || vm->regexpProto == 0 ||
            !ch_is_string(args[0]) || !ch_is_string(args[1])) {
            return 0;
        }
        const uint32_t patOff = ch_as_ptr(args[0]);
        const uint32_t flgOff = ch_as_ptr(args[1]);
        if (patOff == 0 || flgOff == 0) return 0;
        ChCellHeader fh;
        memcpy(&fh, cage + flgOff, sizeof(fh));
        const uint32_t flgLen = fh.extra;
        if (flgLen > 7u) return 0;
        if (flgLen > 0) {
            const uint8_t *fb = NULL;
            if (fh.kind == CH_CELL_STRING_INLINE) {
                fb = cage + flgOff + sizeof(ChStringInlineCell);
            } else if (fh.kind == CH_CELL_STRING_EXT) {
                ChStringExternalCell ext;
                memcpy(&ext, cage + flgOff, sizeof(ext));
                fb = ext.ptr;
            } else {
                return 0;
            }
            if (fb == NULL) return 0;
            uint8_t prev = 0;
            int hasU = 0;
            for (uint32_t i = 0; i < flgLen; i++) {
                const uint8_t c = fb[i];
                if (c <= prev) return 0;
                switch (c) {
                    case 'd': case 'g': case 'i': case 'm': case 's': case 'y':
                        break;
                    case 'u':
                        hasU = 1;
                        break;
                    case 'v':
                        if (hasU) return 0;
                        break;
                    default:
                        return 0;
                }
                prev = c;
            }
        }
        const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
        const uint32_t objOff = vm->nurseryPtr;
        if (__builtin_expect(objOff + objSize > vm->nurseryEnd || objOff + objSize < objOff, 0)) return 0;
        vm->nurseryPtr = objOff + objSize;
        uint8_t *wCage = vm->cageBase;
        ChObjectCell oc = { { CH_CELL_OBJECT, 0, 4u, vm->regExpShapeId }, 0, vm->regexpProto };
        memcpy(wCage + objOff, &oc, sizeof(oc));
        const uint32_t slots[4] = {
            patOff | CH_STAG_STRING,
            flgOff | CH_STAG_STRING,
            CH_STAG_SMI,
            CH_SV_UNDEFINED
        };
        memcpy(wCage + objOff + sizeof(ChObjectCell), slots, sizeof(slots));
        *out = CH_PTAG_OBJECT | (uint64_t)objOff;
        return 1;
    }
    case CH_NATIVE_FAST_REGEXP_TEST:
    case CH_NATIVE_FAST_REGEXP_EXEC:
        return ch_interp_regexp_test_exec(vm, kind == CH_NATIVE_FAST_REGEXP_EXEC, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_REPLACE: {
        if (argc < 2u) return 0;
        return ch_interp_str_replace_fast(vm, thisVal, args[0], args[1], out);
    }
    case CH_NATIVE_FAST_OBJ_SPREAD:
        if (argc < 2u || !ch_object_spread(vm, args[0], args[1])) return 0;
        *out = args[0];
        return 1;
    case CH_NATIVE_FAST_OBJECT_ASSIGN:
        if (argc < 1u || !ch_object_assign(vm, args[0], args + 1, argc - 1u)) return 0;
        *out = args[0];
        return 1;
    case CH_NATIVE_FAST_BIND_MAPPED_ARG: {
        /* Same result as the Swift __ch_bind_mapped_arg (JSVM.bindMappedArgument) for a binding
         * that Swift has cached in argsMapCache, when the slot is inline. No allocation. */
        if (argc < 3 || !ch_is_object(args[0]) || !ch_is_number(args[1]) || (args[2] & CH_PTAG_MASK) != CH_PTAG_CELL) return 0;
        const uint32_t off = ch_as_ptr(args[0]);
        const double kd = ch_u64_to_f64(args[1]);
        if (off == 0 || !(kd >= 0.0 && kd < 65536.0)) return 0;
        const uint32_t idx = (uint32_t)kd;
        if ((double)idx != kd) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind != CH_CELL_OBJECT || (hdr.flags & CH_FLAG_ARGUMENTS) == 0 ||
            (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0 || hdr.extra == 0) {
            return 0;
        }
        const ChArgsMapEntry *e = &vm->argsMapCache[CH_ARGS_MAP_CACHE_INDEX(hdr.extra, idx)];
        if (e->fromShape != hdr.extra || e->idx != idx || e->slot >= hdr.aux || e->lenSlot >= hdr.aux) return 0;
        uint8_t *slots = vm->cageBase + off + sizeof(ChObjectCell);
        uint32_t lenSv;
        memcpy(&lenSv, slots + (size_t)e->lenSlot * 4u, 4);
        /* Swift skips the binding unless index < length, and binds nothing else */
        if ((lenSv & CH_STAG_MASK) != CH_STAG_SMI || (lenSv & 0x80000000u) != 0 || idx >= (lenSv >> 3)) return 0;
        const uint32_t sv = (uint32_t)args[2] | CH_STAG_CELL;
        memcpy(slots + (size_t)e->slot * 4u, &sv, 4);
        const uint32_t toShape = e->toShape;
        memcpy(vm->cageBase + off + offsetof(ChCellHeader, extra), &toShape, 4);
        ch_check_write_barrier(vm, off, sv);
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    case CH_NATIVE_FAST_ARRAY_POP:
        return ch_interp_array_pop(vm, thisVal, out);
    case CH_NATIVE_FAST_ARRAY_SLICE:
        return ch_interp_array_slice(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_CONCAT: {
        /* `arr.concat(...items)` on a packed array whose species is %Array%, for items that are
         * packed arrays with the same pristine prototype chain (so no @@isConcatSpreadable can
         * apply) or non-object values. Double elements go into SmallValue storage only when they
         * are SMIs. */
        return ch_interp_array_concat(vm, thisVal, args, argc, out);
    }
    case CH_NATIVE_FAST_ARRAY_FROM: {
        /* `Array.from(arr)` without a map function, for a packed array that iterates with the
         * builtin array iterator. */
        if (argc < 1u || (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) || !ch_is_object(thisVal) || !ch_is_object(args[0])) return 0;
        if (vm->pristineArrayProtoCtorSlot == UINT32_MAX || vm->allFunctionProtoCount != 0) return 0;
        const uint32_t cOff = ch_as_ptr(thisVal);
        const uint32_t off = ch_as_ptr(args[0]);
        if (cOff == 0 || off == 0) return 0;
        ChCellHeader ch;
        memcpy(&ch, cage + cOff, sizeof(ch));
        if (ch.kind != CH_CELL_NATIVE_FN || ch.extra != vm->arrayCtorNativeId) return 0;
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        ChInterpDense src;
        if (!ch_interp_array_has_intrinsic_iter(vm, cage, &ac) || !ch_interp_array_iter_next_is_intrinsic(vm, cage) ||
            !ch_interp_dense(cage, &ac, &src)) {
            return 0;
        }
        if (!src.isDouble && !ch_interp_svs_packed(src.el, 0, src.len)) return 0;
        uint8_t *dst;
        if (!ch_interp_new_dense(vm, src.len, src.isDouble, out, &dst)) return 0;
        const size_t w = src.isDouble ? 8u : 4u;
        if (src.len > 0) memcpy(dst, src.el, (size_t)src.len * w);
        return 1;
    }
    case CH_NATIVE_FAST_ARRAY_JOIN:
        return ch_interp_array_join_ascii(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_PUSH:
        return ch_interp_array_push_multi(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_INCLUDES:
        if (argc < 1u) return 0;
        return ch_interp_array_includes_from(vm, thisVal, args[0], argc >= 2u ? &args[1] : NULL, out);
    case CH_NATIVE_FAST_ARRAY_INDEX_OF:
        if (argc < 1u) return 0;
        return ch_interp_array_index_of_from(vm, thisVal, args[0], argc >= 2u ? &args[1] : NULL, out);
    case CH_NATIVE_FAST_ARRAY_COPY_WITHIN:
        return ch_interp_array_copy_within(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_FLAT:
        return ch_interp_array_flat(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_OF:
        return ch_interp_array_of(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_TA_AT:
    case CH_NATIVE_FAST_TA_FILL:
    case CH_NATIVE_FAST_TA_COPY_WITHIN:
    case CH_NATIVE_FAST_TA_SET:
    case CH_NATIVE_FAST_TA_REVERSE:
    case CH_NATIVE_FAST_TA_INDEX_OF:
    case CH_NATIVE_FAST_TA_LAST_INDEX_OF:
    case CH_NATIVE_FAST_TA_INCLUDES:
    case CH_NATIVE_FAST_TA_SORT:
    case CH_NATIVE_FAST_TA_JOIN:
    case CH_NATIVE_FAST_AB_IS_VIEW:
        return ch_ta_call_fast(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_IS_WELL_FORMED:
        return ch_str_call_is_well_formed_fast(vm, thisVal, out);
    case CH_NATIVE_FAST_STR_TO_WELL_FORMED:
        return ch_str_call_to_well_formed_fast(vm, thisVal, out);
    case CH_NATIVE_FAST_STR_CODE_POINT_AT:
        return ch_str_call_code_point_at_fast(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_FROM_CODE_POINT:
        return ch_str_call_from_code_point_fast(vm, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_SHIFT:
        return ch_interp_array_shift(vm, thisVal, out);
    case CH_NATIVE_FAST_ARRAY_UNSHIFT:
        return ch_interp_array_unshift(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_SPLICE:
        return ch_interp_array_splice(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_DATE_NOW:
        *out = ch_f64_to_u64_nonan((double)ch_epoch_ms());
        return 1;
    case CH_NATIVE_FAST_NUMBER_IS_NAN:
        *out = (argc > 0u && ch_is_number(args[0]) && isnan(ch_u64_to_f64(args[0]))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    case CH_NATIVE_FAST_NUMBER_IS_FINITE:
        *out = (argc > 0u && ch_is_number(args[0]) && isfinite(ch_u64_to_f64(args[0]))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    case CH_NATIVE_FAST_NUMBER_IS_INTEGER: {
        if (argc == 0u || !ch_is_number(args[0])) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        const double d = ch_u64_to_f64(args[0]);
        *out = (isfinite(d) && trunc(d) == d) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    case CH_NATIVE_FAST_NUMBER_IS_SAFE_INTEGER: {
        if (argc == 0u || !ch_is_number(args[0])) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        const double d = ch_u64_to_f64(args[0]);
        *out = (isfinite(d) && trunc(d) == d && fabs(d) <= 9007199254740991.0) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    case CH_NATIVE_FAST_PARSE_INT:
        return ch_interp_parse_int(cage, args, argc, out);
    case CH_NATIVE_FAST_PARSE_FLOAT:
        return ch_interp_parse_float(cage, args, argc, out);
    case CH_NATIVE_FAST_NUMBER_CTOR:
        return ch_interp_number_ctor(cage, args, argc, out);
    case CH_NATIVE_FAST_OBJECT_FREEZE:
        return ch_interp_object_freeze(vm, args, argc, out);
    case CH_NATIVE_FAST_OBJECT_IS_FROZEN:
        return ch_interp_object_is_frozen(vm, args, argc, out);
    case CH_NATIVE_FAST_OBJECT_FROM_ENTRIES:
        return ch_interp_object_from_entries(vm, args, argc, out);
    case CH_NATIVE_FAST_STR_REPLACE_ALL:
        return ch_interp_str_replace_all(vm, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_PAD_START:
        return ch_interp_str_pad(vm, 1, thisVal, args, argc, out);
    case CH_NATIVE_FAST_STR_PAD_END:
        return ch_interp_str_pad(vm, 0, thisVal, args, argc, out);
    case CH_NATIVE_FAST_PRIV_IN:
        return argc >= 2u && ch_private_in(vm, args[0], args[1], out);
    case CH_NATIVE_FAST_PROMISE_ALL:
        return ch_interp_promise_combinator(vm, CH_COMB_KIND_ALL, thisVal, args, argc, out);
    case CH_NATIVE_FAST_PROMISE_ALL_SETTLED:
    case CH_NATIVE_FAST_PROMISE_ANY:
    case CH_NATIVE_FAST_PROMISE_RACE:
        return ch_interp_promise_combinator(vm, kind - CH_NATIVE_FAST_PROMISE_ALL_SETTLED + CH_COMB_KIND_ALL_SETTLED, thisVal, args, argc, out);
    case CH_NATIVE_FAST_ARRAY_WITH:
    case CH_NATIVE_FAST_ARRAY_TO_REVERSED:
    case CH_NATIVE_FAST_ARRAY_TO_SPLICED:
        return ch_interp_array_changed_copy(vm, kind, thisVal, args, argc, out);
    case CH_NATIVE_FAST_OBJECT_TO_STRING:
        return ch_interp_object_to_string(vm, thisVal, out);
    case CH_NATIVE_FAST_MATH_RANDOM: {
        ChRandomPool *pool = vm->randomPool;
        if (__builtin_expect(pool == NULL || pool->left == 0u, 0) && !ch_random_pool_fill(vm, &pool)) return 0;
        *out = ch_f64_to_u64((double)(pool->bits[--pool->left] >> 11) * 0x1.0p-53);
        return 1;
    }
    default:
        return 0;
    }
}

/* Non-closure call: tries the 1-arg Array.prototype.push fast path and the C builtins, then calls
 * the Swift native call path. */
/* Interpreter-only `==` for the cases that need no conversion (numbers are handled by the caller):
 * null and undefined against any value, and two values of the same type (strings, booleans,
 * objects and functions by identity). Returns 1 or 0, or -1 when ToPrimitive / ToNumber is needed
 * (the Swift abstractEq path). */
static inline __attribute__((always_inline)) int ch_interp_loose_eq(const uint8_t *cage, uint64_t a, uint64_t b) {
    return ch_loose_eq_fast(cage, a, b);
}

static inline __attribute__((always_inline)) int ch_interp_instanceof_fast(const ChVmState *vm, const uint8_t *cage, uint64_t lhs, uint64_t rhs) {
    if (__builtin_expect(vm->hasInstanceDefined != 0u || !ch_is_closure(rhs), 0)) return -1;
    const uint32_t rhsOff = ch_as_ptr(rhs);
    if (__builtin_expect(rhsOff == 0u, 0)) return -1;
    ChClosureCell cl;
    memcpy(&cl, cage + rhsOff, sizeof(cl));
    if (__builtin_expect((cl.header.flags & CH_FLAG_NON_CTOR) != 0u || cl.env == 0u || cl.pad != 0u, 0)) return -1;
    if (__builtin_expect(!ch_is_object(lhs), 0)) {
        return ch_is_closure(lhs) ? -1 : 0;
    }
    uint32_t cur = ch_as_ptr(lhs);
    if (__builtin_expect(cur == 0u, 0)) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + cur, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT, 0)) {
        if (oc.header.kind == CH_CELL_ARRAY) {
            uint32_t ap;
            memcpy(&ap, cage + cur + offsetof(ChArrayCell, proto), 4);
            cur = ap;
        } else {
            return -1;
        }
    } else {
        cur = oc.proto;
    }
    for (int depth = 0; depth < 8; depth++) {
        if (cur == cl.env) return 1;
        if (cur == 0u) return 0;
        ChObjectCell po;
        memcpy(&po, cage + cur, sizeof(po));
        if (__builtin_expect(po.header.kind != CH_CELL_OBJECT, 0)) return -1;
        cur = po.proto;
    }
    return -1;
}

/* Interpreter-only `a[i] = v` on a plain array that ch_set_elem_fast does not take: i == a.length
 * (see ch_try_array_append_fast), or a hole (CH_SV_EMPTY) below the length of a PACKED_SV array,
 * as in `Array(n)` followed by `a[i] = v` (React.createElement with two or more children). A hole
 * store adds an own element, so it needs the checks of an append: an extensible array whose
 * prototype chain is the pristine Array.prototype and Object.prototype (no setter or read-only
 * element there). Returns 1 when stored. */
static __attribute__((noinline)) int ch_interp_set_elem_append(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t val) {
    return ch_set_elem_append_fast(vm, obj, key, val);
}

static ChCallFrame *ch_interp_apply_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint32_t dst);
static ChCallFrame *ch_interp_bound_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t fnOff, const uint64_t *args, uint32_t argc, uint32_t dst);
static ChCallFrame *ch_interp_reflect_construct_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, const uint64_t *args, uint32_t argc, uint32_t dst, int direct);
static inline uint32_t ch_interp_prepare_closure_target(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t clOff, uint8_t rejectFlags, int allowAot);
static inline uint32_t ch_interp_plain_call_target(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t target);

static inline int ch_interp_eval_getter(const ChVmState *vm, uint64_t getter, uint64_t thisVal, uint64_t *out);
static inline int ch_interp_eval_callback(ChVmState *vm, uint32_t clOff, uint32_t fnId, uint32_t *misses, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
static int ch_interp_classify_pure(const ChFuncMeta *fm);
static int32_t chamois_aot_call_native_c(ChVmState *vm, ChCallFrame *fp, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
static int32_t ch_interp_array_sort(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out);

/* Returned only by ch_interp_call_native: it pushed a callee frame at fp + 1 (not yet active). */
#define CH_INTERP_FRAME_PUSHED 100

/* ChCallFrame.pad of the frame of a generator step (ch_interp_gen_frame). */
#define CH_GEN_FRAME_VALUE     1u /* the caller is a CH_XOP_ITER_STEP*: it needs no result object */
#define CH_GEN_FRAME_DISCARD   2u /* the caller needs no result (__ch_iter_close) */
#define CH_GEN_FRAME_HAS_VALUE 4u /* the register of RET has the value itself (CH_XOP_STEP_RESULT) */
#define CH_GEN_FRAME_DONE      8u /* and the generator is at its end */
static ChCallFrame *ch_interp_gen_call_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint64_t gen, uint32_t cmd, uint64_t arg, uint32_t dst, uint32_t mode);
static inline void ch_interp_gen_set_state(uint8_t *cage, uint64_t gen, uint32_t state);
static inline uint32_t ch_interp_gen_result_done(ChVmState *vm, uint8_t *cage, uint64_t res);

/* Calls the closure at clOff (function fnId) with `this` and args on a new frame above vm->fp, as
 * JSVM.callLocked does. The caller has synced vm->fp and checked the call depth, the realm, that
 * the closure is not a class constructor, and that the frame and its registers fit. Arguments
 * beyond the callee's registers go below them (argPtr), where JSVM.visitRoots finds them. */
static inline int ch_interp_native_stack_low(void) {
    uintptr_t low = 0;
    size_t sz = 0;
    if (!ch_thread_stack_bounds(&low, &sz)) return 0;
    volatile uint8_t marker = 0;
    uintptr_t cur = (uintptr_t)&marker;
    size_t margin = sz / 4u;
    if (margin > (256u << 10)) margin = (256u << 10);
    return cur < low + margin;
}

/* True when the native stack has no room for one more call from C into script code. The first levels
 * need no check. The limit is the same as in JSVM.callLocked: without optimization, one level of the
 * fallback interpreter uses about 25 KiB, and a thread can have a stack of only 256 KiB. */
static inline int ch_interp_nested_call_overflows(const ChVmState *vm) {
    return vm->hostCallDepth >= 4u && ch_interp_native_stack_low();
}

/* The value of vm->aotDepth while the interpreter continues a compiled function (chamois_dispatch_resume).
 * If each level of a recursion comes here, one level uses about 5 KiB of the native stack, and a thread can
 * have a stack of 512 KiB. When the stack is low, the interpreter must not call compiled functions: then its
 * calls use only the frame stack, which has its own limit. */
static inline uint32_t ch_interp_resume_depth(const ChVmState *vm) {
    return vm->aotDepth >= 8u && vm->aotDepth < CH_AOT_MAX_DEPTH && ch_interp_native_stack_low() ? CH_AOT_MAX_DEPTH : vm->aotDepth;
}

static int32_t ch_interp_call_closure_nested(ChVmState *vm, uint32_t clOff, uint32_t fnId, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    const ChFuncMeta *fm = &vm->funcs[fnId];
    const uint32_t numRegs = fm->numRegs;
    ChCallFrame *prevFp = vm->fp;
    ChCallFrame *frame = prevFp + 1;
    uint64_t *base = prevFp->regs + vm->funcs[prevFp->fnId].numRegs;
    const uint32_t extra = argc > numRegs ? argc : 0u;
    uint64_t *regs = base + extra;
    for (uint32_t i = 0; i < extra; i++) base[i] = args[i];
    const uint32_t copy = argc < numRegs ? argc : numRegs;
    for (uint32_t i = 0; i < copy; i++) regs[i] = args[i];
    ch_fill_undefined_regs(regs + copy, numRegs - copy);
    /* An entry frame never resumes through savedIp, so it holds the caller's ip for stack traces
     * (JSVM.framePc checks it against the caller's code). curIp comes back after the call. */
    const uint32_t *callerIp = vm->curIp;
    frame->savedIp = callerIp;
    frame->savedIcs = NULL;
    frame->regs = regs;
    frame->argPtr = extra != 0 ? base : regs;
    frame->fnId = fnId;
    frame->closure = clOff;
    frame->thisVal = thisVal;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = (uint16_t)argc;
    frame->dstReg = 0;
    frame->tryDepth = 0;
    frame->pad = 0u;
    vm->fp = frame;
    if (fm->aotFn == NULL && __builtin_expect(vm->jitEnabled != 0u, 0)) {
        chamois_jit_record_event(vm, fnId, CH_DEBUG_EVENT_CALL);
        fm = &vm->funcs[fnId];
    }
    const ChAotFn aotFn = fm->aotFn;
    vm->hostCallDepth++;
    uint64_t ret = CH_ETAG_UNDEFINED;
    int32_t st;
    if (aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
        vm->aotDepth++;
        st = aotFn(vm, frame, &ret);
        vm->aotDepth--;
    } else {
        st = chamois_dispatch_run(vm, frame, &ret);
    }
    vm->hostCallDepth--;
    vm->fp = prevFp;
    vm->curIp = callerIp;
    *outRet = ret;
    return st;
}

/* Element k of the CH_CELL_ARRAY at `off` when it is an own data element in dense storage: 1 with
 * *v set, else 0, and the caller asks ops.iterElement (HasProperty, then Get). */
static inline int ch_interp_iter_own_element(const uint8_t *cage, uint32_t off, uint32_t k, uint64_t *v) {
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (k >= ac.header.extra || ac.storage == 0) return 0;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + ac.storage + offsetof(ChDoubleArrayCell, len), 4);
        if (k >= dlen) return 0;
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)k * 8u, 8);
        *v = ch_f64_to_u64(d);
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (k >= slen) return 0;
    uint32_t sv;
    memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)k * 4u, 4);
    if (sv == CH_SV_EMPTY) return 0;
    *v = ch_unpack_sv(cage, sv);
    return 1;
}

/* Stores `v` at index k of the SmallValue storage of map's result array and sets its length to
 * `len`. The array's storage holds at least k + 1 slots. `arrRoot` is the rooted slot of the
 * array: a GC in boxDouble can move the array, so the function reads the slot after that call. */
static inline int32_t ch_interp_iter_store(ChVmState *vm, const uint64_t *arrRoot, uint32_t k, uint64_t v, uint32_t len) {
    uint32_t sv;
    if (!ch_try_pack_sv_fast(vm, v, &sv)) {
        /* Only a number that needs a heap double fails here, so a GC in boxDouble moves nothing
         * that `v` refers to. */
        const int32_t st = vm->ops.boxDouble(vm, ch_u64_to_f64(v), &sv);
        if (st != CH_DISPATCH_OK) return st;
    }
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(*arrRoot);
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    memcpy(cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)k * 4u, &sv, 4);
    memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &len, 4);
    ac.header.extra = len;
    memcpy(cage + off, &ac.header, sizeof(ac.header));
    ch_check_write_barrier(vm, ac.storage, sv);
    return CH_DISPATCH_OK;
}

/* A new array with SmallValue storage for `cap` elements and length 0 (filter), or length `cap`
 * with every element a hole (map). Allocates in the nursery when it can, else through Swift. */
static int32_t ch_interp_iter_new_result(ChVmState *vm, uint32_t cap, int holes, uint64_t *out) {
    if (!ch_new_array_fast(vm, cap, CH_ELEM_PACKED_SV, out)) {
        const int32_t st = vm->ops.newArray(vm, cap, CH_ELEM_PACKED_SV, out);
        if (st != CH_DISPATCH_OK) return st;
    }
    if (holes && cap > 0) {
        uint8_t *cage = vm->cageBase;
        const uint32_t off = ch_as_ptr(*out);
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
        const uint32_t empty = CH_SV_EMPTY;
        for (uint32_t i = 0; i < cap; i++) memcpy(el + (size_t)i * 4u, &empty, 4);
        memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &cap, 4);
        ac.header.extra = cap;
        memcpy(cage + off, &ac.header, sizeof(ac.header));
    }
    return CH_DISPATCH_OK;
}

/* Array.prototype.forEach, map, filter, some, every, find, findIndex, and reduce (`kind`) on an
 * array whose storage covers its length, with a plain closure callback of the active realm. map and
 * filter also need the array's species to be %Array% (ch_interp_array_species_plain), which the spec
 * reads once, before the loop. reduce without an initial value needs an own element at index 0 (its
 * first accumulator); an empty array or a hole there takes the Swift path, which throws or searches
 * with HasProperty. Returns CH_DISPATCH_FALLBACK, with nothing done, when Swift must run the
 * builtin; otherwise the dispatch status, with *out set on CH_DISPATCH_OK.
 *
 * The callback runs on a nested dispatch per element. Each iteration reads the array again, since
 * the callback can change it: an own data element in dense storage is read directly, and any
 * other case (a hole, a shorter array, own accessors) goes through ops.iterElement, which does
 * the spec's HasProperty and Get. The array, callback, thisArg, current element, and result stay
 * in a ChRootBlock across the calls. */
static __attribute__((noinline)) int32_t ch_interp_array_iter(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (argc < 1u || vm->hasFuelLimit != 0 || vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm) || !ch_is_object(thisVal)) {
        return CH_DISPATCH_FALLBACK;
    }
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0) return CH_DISPATCH_FALLBACK;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY || !ch_interp_dense(cage, &ac, &src) || src.len > (1u << 20)) return CH_DISPATCH_FALLBACK;
    const int makesArray = kind == CH_NATIVE_FAST_ARRAY_MAP || kind == CH_NATIVE_FAST_ARRAY_FILTER || kind == CH_NATIVE_FAST_ARRAY_FLAT_MAP;
    if (makesArray && !ch_interp_array_species_plain(vm, cage, &ac)) return CH_DISPATCH_FALLBACK;
    const uint64_t cb = args[0];
    if (!ch_is_closure(cb) || ch_as_ptr(cb) == 0) return CH_DISPATCH_FALLBACK;
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, fp, ip, ch_as_ptr(cb), CH_FLAG_CLASS_CTOR, 1);
    if (fnId == UINT32_MAX) return CH_DISPATCH_FALLBACK;
    if ((vm->funcs[fnId].pad0 & CH_FUNC_FLAG_COLD) != 0u && src.len >= 4u) {
        ch_sync_before_slow(vm, fp, ip);
        if (vm->ops.prepareFunc(vm, fnId, 1u) != CH_DISPATCH_OK) return CH_DISPATCH_FALLBACK;
    }
    const uint32_t numRegs = vm->funcs[fnId].numRegs;
    /* Every call uses the same frame (fp + 1) and registers, so one check covers them all. */
    if (fp + 1 >= vm->frameEnd || fp->regs + vm->funcs[fp->fnId].numRegs + 4u + numRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;
    const int isReverse = (kind == CH_NATIVE_FAST_ARRAY_FIND_LAST ||
                           kind == CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX ||
                           kind == CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT);
    const int isReduce = (kind == CH_NATIVE_FAST_ARRAY_REDUCE || kind == CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT);
    uint64_t acc = CH_ETAG_UNDEFINED;
    uint32_t k0 = 0;
    if (isReduce) {
        if (argc >= 2u) {
            acc = args[1];
        } else {
            const uint32_t firstIdx = isReverse ? (src.len - 1u) : 0u;
            if (src.len == 0u || !ch_interp_iter_own_element(cage, off, firstIdx, &acc)) return CH_DISPATCH_FALLBACK;
            k0 = 1u;
        }
    }

    ch_sync_before_slow(vm, fp, ip);
    enum { R_O, R_CB, R_THIS, R_RES, R_KV, R_RET, R_COUNT };
    uint64_t roots[R_COUNT] = { thisVal, cb, !isReduce && argc > 1u ? args[1] : CH_ETAG_UNDEFINED, acc, CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, R_COUNT, 0 };
    vm->cRootChain = &block;
    const uint32_t len = src.len;
    int32_t st = CH_DISPATCH_OK;
    uint64_t result = CH_ETAG_UNDEFINED;
    switch (kind) {
    case CH_NATIVE_FAST_ARRAY_SOME: result = CH_ETAG_FALSE; break;
    case CH_NATIVE_FAST_ARRAY_EVERY: result = CH_ETAG_TRUE; break;
    case CH_NATIVE_FAST_ARRAY_FIND_INDEX:
    case CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX: result = ch_f64_to_u64(-1.0); break;
    default: break;
    }
    if (makesArray) {
        /* map's result has the source's length; filter and flatMap grow by push from a small start. */
        const int isMap = kind == CH_NATIVE_FAST_ARRAY_MAP;
        st = ch_interp_iter_new_result(vm, isMap || len < 16u ? len : 16u, isMap, &roots[R_RES]);
    }
    const uint32_t checkHas = (kind != CH_NATIVE_FAST_ARRAY_FIND &&
                               kind != CH_NATIVE_FAST_ARRAY_FIND_INDEX &&
                               kind != CH_NATIVE_FAST_ARRAY_FIND_LAST &&
                               kind != CH_NATIVE_FAST_ARRAY_FIND_LAST_INDEX);
    uint32_t misses = 0u;
    const uint32_t totalSteps = (len > k0) ? (len - k0) : 0u;
    for (uint32_t step = 0u; step < totalSteps && st == CH_DISPATCH_OK; step++) {
        const uint32_t k = isReverse ? (len - 1u - k0 - step) : (k0 + step);
        uint64_t kv = CH_ETAG_UNDEFINED;
        if (!ch_interp_iter_own_element(vm->cageBase, ch_as_ptr(roots[R_O]), k, &kv)) {
            int32_t present = 0;
            st = vm->ops.iterElement(vm, roots[R_O], k, checkHas, &present, &kv);
            if (st != CH_DISPATCH_OK) break;
            if (!present) continue;
        }
        roots[R_KV] = kv;
        if (isReduce) {
            const uint64_t rargs[4] = { roots[R_RES], kv, ch_f64_to_u64((double)k), roots[R_O] };
            uint64_t next = CH_ETAG_UNDEFINED;
            if (!ch_interp_eval_callback(vm, ch_as_ptr(roots[R_CB]), fnId, &misses, CH_ETAG_UNDEFINED, rargs, 4u, &next)) {
                st = ch_interp_call_closure_nested(vm, ch_as_ptr(roots[R_CB]), fnId, CH_ETAG_UNDEFINED, rargs, 4u, &next);
            }
            if (st == CH_DISPATCH_OK) roots[R_RES] = next;
            continue;
        }
        const uint64_t cargs[3] = { kv, ch_f64_to_u64((double)k), roots[R_O] };
        uint64_t ret = CH_ETAG_UNDEFINED;
        if (!ch_interp_eval_callback(vm, ch_as_ptr(roots[R_CB]), fnId, &misses, roots[R_THIS], cargs, 3u, &ret)) {
            st = ch_interp_call_closure_nested(vm, ch_as_ptr(roots[R_CB]), fnId, roots[R_THIS], cargs, 3u, &ret);
            if (st != CH_DISPATCH_OK) break;
        }
        if (kind == CH_NATIVE_FAST_ARRAY_FOR_EACH) continue;
        if (kind == CH_NATIVE_FAST_ARRAY_MAP) {
            st = ch_interp_iter_store(vm, &roots[R_RES], k, ret, len);
            continue;
        }
        if (kind == CH_NATIVE_FAST_ARRAY_FLAT_MAP) {
            roots[R_RET] = ret;
            if (ch_is_object(ret) && ch_as_ptr(ret) != 0u) {
                const uint8_t *curCage = vm->cageBase;
                const uint32_t rOff = ch_as_ptr(ret);
                ChCellHeader rh;
                memcpy(&rh, curCage + rOff, sizeof(rh));
                if (rh.kind == CH_CELL_ARRAY) {
                    ChArrayCell rac;
                    memcpy(&rac, curCage + rOff, sizeof(rac));
                    ChInterpDense sub;
                    if ((rh.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 &&
                        ch_interp_dense(curCage, &rac, &sub) &&
                        (sub.isDouble || ch_interp_svs_packed(sub.el, 0u, sub.len))) {
                        for (uint32_t j = 0u; j < sub.len && st == CH_DISPATCH_OK; j++) {
                            uint64_t elVal;
                            if (sub.isDouble) {
                                double d;
                                memcpy(&d, sub.el + (size_t)j * 8u, 8);
                                elVal = ch_f64_to_u64(d);
                            } else {
                                uint32_t esv;
                                memcpy(&esv, sub.el + (size_t)j * 4u, 4);
                                elVal = ch_unpack_sv(vm->cageBase, esv);
                            }
                            if (!ch_array_push_fast(vm, roots[R_RES], elVal)) {
                                st = vm->ops.arrayPush(vm, roots[R_RES], elVal);
                                if (st == CH_DISPATCH_OK && j + 1u < sub.len) {
                                    const uint8_t *newCage = vm->cageBase;
                                    memcpy(&rac, newCage + ch_as_ptr(roots[R_RET]), sizeof(rac));
                                    sub.el = newCage + rac.storage + (sub.isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell));
                                }
                            }
                        }
                    } else {
                        st = vm->ops.flatMapAppend(vm, roots[R_RES], roots[R_RET]);
                    }
                    continue;
                }
                if (rh.kind == CH_CELL_PROXY) {
                    st = vm->ops.flatMapAppend(vm, roots[R_RES], roots[R_RET]);
                    continue;
                }
            }
            if (!ch_array_push_fast(vm, roots[R_RES], roots[R_RET])) {
                st = vm->ops.arrayPush(vm, roots[R_RES], roots[R_RET]);
            }
            continue;
        }
        const int truthy = ch_inline_truthy(vm, ret);
        if (kind == CH_NATIVE_FAST_ARRAY_FILTER) {
            if (truthy && !ch_array_push_fast(vm, roots[R_RES], roots[R_KV])) {
                st = vm->ops.arrayPush(vm, roots[R_RES], roots[R_KV]);
            }
        } else if (kind == CH_NATIVE_FAST_ARRAY_EVERY) {
            if (!truthy) { result = CH_ETAG_FALSE; break; }
        } else if (truthy) {
            result = kind == CH_NATIVE_FAST_ARRAY_SOME ? CH_ETAG_TRUE
                   : (kind == CH_NATIVE_FAST_ARRAY_FIND || kind == CH_NATIVE_FAST_ARRAY_FIND_LAST) ? roots[R_KV]
                   : ch_f64_to_u64((double)k);
            break;
        }
    }
    vm->cRootChain = block.prev;
    vm->fp = fp;
    if (st == CH_DISPATCH_OK) *out = makesArray || isReduce ? roots[R_RES] : result;
    return st;
}

/* `next`, `return`, or `throw` (`cmd` 0, 1, or 2) of a generator for callers in C, for compiled code, and
 * for a step that ch_interp_gen_frame cannot do. It runs the step function of a pre-shaped generator object
 * (vm->genShapeId: slot 0 = step closure, slot 1 = state SMI) in a nested interpreter loop, or its compiled
 * code. With CH_GEN_FRAME_VALUE in *mode the step can return only the value: *mode then has
 * CH_GEN_FRAME_HAS_VALUE, and CH_GEN_FRAME_DONE at the end.
 * Returns CH_DISPATCH_OK / CH_DISPATCH_THROW / CH_DISPATCH_OOM, or CH_DISPATCH_FALLBACK with no
 * side effects whenever Swift generatorResume must handle the call. */
static __attribute__((noinline)) int32_t ch_interp_gen_resume(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint64_t thisVal,
    uint32_t cmd,
    uint64_t argVal,
    uint32_t *mode,
    uint64_t *out
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp == NULL || vm->genShapeId == 0 || vm->iterResultShape == 0 ||
        vm->hasFuelLimit != 0 || vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm) ||
        !ch_is_object(thisVal)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t genOff = ch_as_ptr(thisVal);
    if (genOff == 0) return CH_DISPATCH_FALLBACK;
    uint8_t *cage = vm->cageBase;
    ChCellHeader gh;
    memcpy(&gh, cage + genOff, sizeof(gh));
    if (gh.kind != CH_CELL_OBJECT || gh.extra != vm->genShapeId ||
        gh.aux < 2u || (gh.flags & CH_FLAG_FROZEN) != 0) {
        return CH_DISPATCH_FALLBACK;
    }
    uint32_t stepSv, stateSv;
    memcpy(&stepSv, cage + genOff + sizeof(ChObjectCell), 4);
    memcpy(&stateSv, cage + genOff + sizeof(ChObjectCell) + 4u, 4);
    if ((stepSv & CH_STAG_MASK) != CH_STAG_CLOSURE || (stateSv & CH_STAG_MASK) != CH_STAG_SMI) {
        return CH_DISPATCH_FALLBACK;
    }
    const int32_t state = (int32_t)stateSv >> 3;
    if (state == 3 || (state == 0 && cmd == 1u)) {
        /* The body does not run: the result is { value: undefined or the argument of `return`, done: true }. */
        if (cmd == 2u) return CH_DISPATCH_FALLBACK;
        const uint64_t v = cmd == 0u ? CH_ETAG_UNDEFINED : argVal;
        if ((*mode & CH_GEN_FRAME_VALUE) != 0u) {
            *mode |= CH_GEN_FRAME_HAS_VALUE | CH_GEN_FRAME_DONE;
            *out = v;
        } else {
            uint32_t sv;
            if (vm->gcStress != 0 || vm->objectProto == 0 || !ch_try_pack_sv_fast(vm, v, &sv)) return CH_DISPATCH_FALLBACK;
            const uint32_t resSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
            const uint32_t resOff = vm->nurseryPtr;
            if (resOff + resSize > vm->nurseryEnd || resOff + resSize < resOff) return CH_DISPATCH_FALLBACK;
            vm->nurseryPtr = resOff + resSize;
            ChObjectCell rc = { { CH_CELL_OBJECT, 0, 4u, vm->iterResultShape }, 0, vm->objectProto };
            memcpy(cage + resOff, &rc, sizeof(rc));
            const uint32_t resSlots[4] = { sv, CH_SV_TRUE, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
            memcpy(cage + resOff + sizeof(ChObjectCell), resSlots, sizeof(resSlots));
            *out = CH_PTAG_OBJECT | (uint64_t)resOff;
        }
        ch_interp_gen_set_state(cage, thisVal, 3u);
        return CH_DISPATCH_OK;
    }
    if (state != 2 && (state != 0 || cmd != 0u)) return CH_DISPATCH_FALLBACK;
    const uint32_t stepOff = stepSv & ~7u;
    if (stepOff == 0) return CH_DISPATCH_FALLBACK;
    ChCellHeader sh;
    memcpy(&sh, cage + stepOff, sizeof(sh));
    if (sh.kind != CH_CELL_CLOSURE || (sh.flags & CH_FLAG_CLASS_CTOR) != 0) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t stepFnId = sh.extra;
    if ((stepFnId & CH_UNMAT_FN_BIT) != 0u || stepFnId >= vm->numFuncs) {
        return CH_DISPATCH_FALLBACK;
    }
    const ChFuncMeta *cfm = &vm->funcs[stepFnId];
    if (cfm->pad1 != (uint16_t)vm->padFast) return CH_DISPATCH_FALLBACK;
    if (cfm->aotFn != NULL && vm->aotDepth >= CH_AOT_MAX_DEPTH) return CH_DISPATCH_FALLBACK;
    const uint32_t stepRegs = cfm->numRegs;
    uint64_t *const newRegs = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (stepRegs < 2u || fp + 1 >= vm->frameEnd || newRegs + stepRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;

    ch_interp_gen_set_state(cage, thisVal, 1u);

    vm->fp = fp;
    if (ip != NULL) vm->curIp = ip;
    uint64_t roots[2] = { thisVal, CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, 2u, 0 };
    vm->cRootChain = &block;

    newRegs[0] = ch_f64_to_u64_nonan((double)cmd);
    newRegs[1] = argVal;
    ch_fill_undefined_regs(newRegs + 2, stepRegs - 2u);
    ChCallFrame *frame = fp + 1;
    const uint32_t *callerIp = vm->curIp;
    frame->savedIp = callerIp; /* for stack traces, see ch_interp_call_closure_nested */
    frame->savedIcs = NULL;
    frame->regs = newRegs;
    frame->argPtr = newRegs;
    frame->fnId = stepFnId;
    frame->closure = stepOff;
    frame->thisVal = CH_ETAG_UNDEFINED;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = 2u;
    frame->dstReg = 0;
    frame->tryDepth = 0;
    frame->pad = *mode & CH_GEN_FRAME_VALUE;

    vm->fp = frame;
    vm->hostCallDepth++;
    uint64_t res = CH_ETAG_UNDEFINED;
    int32_t st;
    const ChAotFn aotFn = cfm->aotFn;
    if (aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
        vm->aotDepth++;
        st = aotFn(vm, frame, &res);
        vm->aotDepth--;
    } else {
        st = chamois_dispatch_run(vm, frame, &res);
    }
    vm->hostCallDepth--;
    vm->fp = fp;
    vm->curIp = callerIp;
    cage = vm->cageBase;
    vm->cRootChain = block.prev;
    if (__builtin_expect(st != CH_DISPATCH_OK, 0)) {
        ch_interp_gen_set_state(cage, roots[0], 3u);
        return st;
    }
    uint32_t isDone;
    if ((frame->pad & (CH_FRAME_LIVE_MASK_FLAG | CH_GEN_FRAME_HAS_VALUE)) == CH_GEN_FRAME_HAS_VALUE && aotFn == NULL) {
        isDone = frame->pad & CH_GEN_FRAME_DONE;
        *mode |= CH_GEN_FRAME_HAS_VALUE | isDone;
    } else {
        isDone = ch_interp_gen_result_done(vm, cage, res);
    }
    ch_interp_gen_set_state(cage, roots[0], isDone != 0u ? 3u : 2u);
    *out = res;
    return CH_DISPATCH_OK;
}

/* The commands of a step function: 0 for `next`, 1 for `return`, 2 for `throw`. UINT32_MAX for other kinds. */
static inline uint32_t ch_interp_gen_cmd(uint32_t kind) {
    return kind == CH_NATIVE_FAST_GEN_NEXT ? 0u : kind == CH_NATIVE_FAST_GEN_RETURN ? 1u : kind == CH_NATIVE_FAST_GEN_THROW ? 2u : UINT32_MAX;
}

/* A call of a generator method that gives its result object. */
static int32_t ch_interp_gen_method(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    uint32_t mode = 0u;
    return ch_interp_gen_resume(vm, fp, ip, thisVal, ch_interp_gen_cmd(kind), argc > 0u ? args[0] : CH_ETAG_UNDEFINED, &mode, out);
}

/* Map.prototype.forEach and Set.prototype.forEach on a plain Map/Set receiver with a plain closure
 * callback of the active realm. Runs each live entry through ch_interp_call_closure_nested. The
 * callback can change the collection, so the loop keeps the order number of the next entry. */
static __attribute__((noinline)) int32_t ch_interp_coll_for_each(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint32_t kind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (argc < 1u || vm->hasFuelLimit != 0 || vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t isSet = (kind == CH_NATIVE_FAST_SET_FOR_EACH) ? 1u : 0u;
    ChCollTable *t = ch_interp_coll_table(vm, thisVal, isSet);
    if (t == NULL) return CH_DISPATCH_FALLBACK;
    const uint64_t cb = args[0];
    if (!ch_is_closure(cb) || ch_as_ptr(cb) == 0u) return CH_DISPATCH_FALLBACK;
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, fp, ip, ch_as_ptr(cb), CH_FLAG_CLASS_CTOR, 1);
    if (fnId == UINT32_MAX) return CH_DISPATCH_FALLBACK;
    if ((vm->funcs[fnId].pad0 & CH_FUNC_FLAG_COLD) != 0u && t->liveCount >= 4u) {
        ch_sync_before_slow(vm, fp, ip);
        if (vm->ops.prepareFunc(vm, fnId, 1u) != CH_DISPATCH_OK) return CH_DISPATCH_FALLBACK;
    }
    const uint32_t numRegs = vm->funcs[fnId].numRegs;
    if (fp + 1 >= vm->frameEnd || fp->regs + vm->funcs[fp->fnId].numRegs + 3u + numRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;
    if (t->count == 0u) {
        *out = CH_ETAG_UNDEFINED;
        return CH_DISPATCH_OK;
    }
    ch_sync_before_slow(vm, fp, ip);
    enum { R_O, R_CB, R_THIS, R_COUNT };
    uint64_t roots[R_COUNT] = { thisVal, cb, argc > 1u ? args[1] : CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, R_COUNT, 0 };
    vm->cRootChain = &block;
    int32_t st = CH_DISPATCH_OK;
    ch_coll_open_walk(t);
    uint64_t order = 0u;
    while (st == CH_DISPATCH_OK) {
        const uint32_t pos = ch_coll_seek(t, order);
        if (pos >= t->count) break;
        const ChCollEntry e = t->entries[pos];
        order = ch_coll_order(t, pos + 1u);
        const uint64_t cbArgs[3] = { isSet ? e.key : e.value, e.key, roots[R_O] };
        uint64_t ignored = CH_ETAG_UNDEFINED;
        st = ch_interp_call_closure_nested(vm, ch_as_ptr(roots[R_CB]), fnId, roots[R_THIS], cbArgs, 3u, &ignored);
    }
    ch_coll_close_walk(t);
    vm->cRootChain = block.prev;
    if (st == CH_DISPATCH_OK) *out = CH_ETAG_UNDEFINED;
    return st;
}

/* C fast path for AsyncGenerator step execution (shared by AsyncGenerator.prototype.next and
 * agResumeNative). Runs the step function directly in the C interpreter and handles await suspension and
 * yield/return settlement without bouncing to Swift; falls back to agFinishNative for edge cases
 * (thenables, thrown errors, cold absentCache, or queued concurrent requests). */
static __attribute__((noinline)) int32_t ch_interp_async_gen_step_common(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint64_t genVal,
    uint64_t pVal,
    uint32_t stepOff,
    uint32_t stepFnId,
    int32_t stepCmd,
    uint64_t argVal,
    int outIsNext,
    uint64_t *out
) {
    const ChFuncMeta *cfm = &vm->funcs[stepFnId];
    const uint32_t stepRegs = cfm->numRegs;
    const uint32_t extra = 2u > stepRegs ? 2u : 0u;
    uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    uint64_t *newRegs = base + extra;
    const uint64_t cmdVal = ch_f64_to_u64_nonan((double)stepCmd);
    if (extra != 0u) {
        base[0] = cmdVal;
        base[1] = argVal;
    }
    if (stepRegs > 0u) newRegs[0] = cmdVal;
    if (stepRegs > 1u) newRegs[1] = argVal;
    const uint32_t copy = 2u < stepRegs ? 2u : stepRegs;
    ch_fill_undefined_regs(newRegs + copy, stepRegs - copy);

    vm->fp = fp;
    if (ip != NULL) vm->curIp = ip;
    uint64_t roots[3] = { genVal, pVal, CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, 3u, 0u };
    vm->cRootChain = &block;

    ChCallFrame *frame = fp + 1;
    const uint32_t *callerIp = vm->curIp;
    frame->savedIp = callerIp;
    frame->savedIcs = NULL;
    frame->regs = newRegs;
    frame->argPtr = extra != 0u ? base : newRegs;
    frame->fnId = stepFnId;
    frame->closure = stepOff;
    frame->thisVal = CH_ETAG_UNDEFINED;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = 2u;
    frame->dstReg = 0;
    frame->tryDepth = 0;
    frame->pad = 0u;

    vm->fp = frame;
    vm->hostCallDepth++;
    uint64_t res = CH_ETAG_UNDEFINED;
    int32_t st;
    const ChAotFn aotFn = cfm->aotFn;
    if (aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
        vm->aotDepth++;
        st = aotFn(vm, frame, &res);
        vm->aotDepth--;
    } else {
        st = chamois_dispatch_run(vm, frame, &res);
    }
    vm->hostCallDepth--;
    vm->fp = fp;
    vm->curIp = callerIp;

    if (__builtin_expect(st != CH_DISPATCH_OK, 0)) {
        if (st == CH_DISPATCH_THROW) {
            roots[2] = vm->exception;
            vm->exception = CH_ETAG_UNDEFINED;
            const uint64_t fArgs[3] = { roots[1], roots[2], ch_f64_to_u64_nonan(2.0) };
            uint64_t fOut = CH_ETAG_UNDEFINED;
            ch_sync_before_slow(vm, fp, ip);
            const int32_t fst = vm->ops.callNativeId(vm, vm->agFinishNativeId, roots[0], fArgs, 3u, &fOut);
            vm->cRootChain = block.prev;
            vm->fp = fp;
            if (fst != CH_DISPATCH_OK) return fst;
            *out = outIsNext ? roots[1] : CH_ETAG_UNDEFINED;
            return CH_DISPATCH_OK;
        }
        vm->cRootChain = block.prev;
        vm->fp = fp;
        return st;
    }

    roots[2] = res;
    uint8_t *cage = vm->cageBase;
    if (__builtin_expect(ch_is_object(res) && ch_is_object(roots[0]), 1)) {
        const uint32_t resOff = ch_as_ptr(res);
        const uint32_t genOff = ch_as_ptr(roots[0]);
        if (__builtin_expect(resOff != 0u && genOff != 0u, 1)) {
            ChCellHeader rh, gh;
            memcpy(&rh, cage + resOff, sizeof(rh));
            memcpy(&gh, cage + genOff, sizeof(gh));
            if (rh.kind == CH_CELL_OBJECT && gh.kind == CH_CELL_OBJECT &&
                gh.extra == vm->asyncGenShapeId && gh.aux >= 6u && (gh.flags & CH_FLAG_FROZEN) == 0) {
                uint32_t gSlots[6];
                memcpy(gSlots, cage + genOff + sizeof(ChObjectCell), sizeof(gSlots));
                if (vm->asyncAwaitMarkerShapeId != 0u && rh.extra == vm->asyncAwaitMarkerShapeId && rh.aux >= 2u) {
                    uint32_t aSlots[2];
                    memcpy(aSlots, cage + resOff + sizeof(ChObjectCell), sizeof(aSlots));
                    if (aSlots[1] == CH_SV_TRUE) {
                        const uint64_t awaited = ch_unpack_sv(cage, aSlots[0]);
                        const uint64_t resumeCl = ch_unpack_sv(cage, gSlots[5]);
                        if (ch_interp_await_then_step_fast(vm, awaited, resumeCl)) {
                            vm->cRootChain = block.prev;
                            *out = outIsNext ? roots[1] : CH_ETAG_UNDEFINED;
                            return CH_DISPATCH_OK;
                        }
                        roots[2] = awaited;
                        const uint64_t fArgs[3] = { roots[1], roots[2], ch_f64_to_u64_nonan(0.0) };
                        uint64_t fOut = CH_ETAG_UNDEFINED;
                        ch_sync_before_slow(vm, fp, ip);
                        const int32_t fst = vm->ops.callNativeId(vm, vm->agFinishNativeId, roots[0], fArgs, 3u, &fOut);
                        vm->cRootChain = block.prev;
                        vm->fp = fp;
                        if (fst != CH_DISPATCH_OK) return fst;
                        *out = outIsNext ? roots[1] : CH_ETAG_UNDEFINED;
                        return CH_DISPATCH_OK;
                    }
                } else if (vm->iterResultShape != 0u && rh.extra == vm->iterResultShape && rh.aux >= 2u &&
                           gSlots[2] == CH_SV_UNDEFINED) {
                    uint32_t doneSv;
                    memcpy(&doneSv, cage + resOff + sizeof(ChObjectCell) + 4u, 4);
                    const int isDone = (doneSv == CH_SV_TRUE) ? 1
                        : (doneSv == CH_SV_FALSE) ? 0
                        : ch_inline_truthy_cage(cage, ch_unpack_sv(cage, doneSv));
                    if (ch_interp_async_resolve_fast(vm, roots[1], res)) {
                        const uint32_t newState = isDone ? ((3u << 3) | CH_STAG_SMI) : ((2u << 3) | CH_STAG_SMI);
                        const uint32_t undefSv = CH_SV_UNDEFINED;
                        memcpy(cage + genOff + sizeof(ChObjectCell) + 4u, &newState, 4);
                        memcpy(cage + genOff + sizeof(ChObjectCell) + 16u, &undefSv, 4);
                        vm->cRootChain = block.prev;
                        *out = outIsNext ? roots[1] : CH_ETAG_UNDEFINED;
                        return CH_DISPATCH_OK;
                    }
                }
            }
        }
    }

    const uint64_t fArgs[3] = { roots[1], roots[2], ch_f64_to_u64_nonan(1.0) };
    uint64_t fOut = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    const int32_t fst = vm->ops.callNativeId(vm, vm->agFinishNativeId, roots[0], fArgs, 3u, &fOut);
    vm->cRootChain = block.prev;
    vm->fp = fp;
    if (fst != CH_DISPATCH_OK) return fst;
    *out = outIsNext ? roots[1] : CH_ETAG_UNDEFINED;
    return CH_DISPATCH_OK;
}

static __attribute__((noinline)) int32_t ch_interp_async_gen_next(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp == NULL || vm->gcStress != 0 || vm->hasFuelLimit != 0 ||
        vm->asyncGenShapeId == 0u || vm->iterResultShape == 0u ||
        vm->promiseShapeId == 0u || vm->promiseProto == 0u || vm->objectProto == 0u ||
        vm->agFinishNativeId == UINT32_MAX ||
        vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm) ||
        !ch_is_object(thisVal)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t genOff = ch_as_ptr(thisVal);
    if (genOff == 0u) return CH_DISPATCH_FALLBACK;
    uint8_t *cage = vm->cageBase;
    ChCellHeader gh;
    memcpy(&gh, cage + genOff, sizeof(gh));
    if (gh.kind != CH_CELL_OBJECT || gh.extra != vm->asyncGenShapeId ||
        gh.aux < 6u || (gh.flags & CH_FLAG_FROZEN) != 0) {
        return CH_DISPATCH_FALLBACK;
    }
    uint32_t gSlots[6];
    memcpy(gSlots, cage + genOff + sizeof(ChObjectCell), sizeof(gSlots));
    if ((gSlots[0] & CH_STAG_MASK) != CH_STAG_CLOSURE || (gSlots[1] & CH_STAG_MASK) != CH_STAG_SMI ||
        gSlots[2] != CH_SV_UNDEFINED || gSlots[4] != CH_SV_UNDEFINED) {
        return CH_DISPATCH_FALLBACK;
    }
    const int32_t state = (int32_t)gSlots[1] >> 3;
    const uint32_t cellSz = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    if (state == 3) {
        const uint32_t base = vm->nurseryPtr;
        const uint32_t total = cellSz * 2u;
        if (base + total > vm->nurseryEnd || base + total < base) return CH_DISPATCH_FALLBACK;
        vm->nurseryPtr = base + total;
        const uint32_t irOff = base;
        const uint32_t pOff = base + cellSz;
        ChObjectCell irCell = { { CH_CELL_OBJECT, 0u, 4u, vm->iterResultShape }, 0u, vm->objectProto };
        memcpy(cage + irOff, &irCell, sizeof(irCell));
        const uint32_t irSlots[4] = { CH_SV_UNDEFINED, CH_SV_TRUE, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
        memcpy(cage + irOff + sizeof(ChObjectCell), irSlots, sizeof(irSlots));
        ChObjectCell pCell = { { CH_CELL_OBJECT, 0u, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
        memcpy(cage + pOff, &pCell, sizeof(pCell));
        const uint32_t pSlots[4] = { (1u << 3) | CH_STAG_SMI, irOff | CH_STAG_OBJECT, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
        memcpy(cage + pOff + sizeof(ChObjectCell), pSlots, sizeof(pSlots));
        *out = CH_PTAG_OBJECT | (uint64_t)pOff;
        return CH_DISPATCH_OK;
    }
    if (state != 0 && state != 2) return CH_DISPATCH_FALLBACK;
    if ((gSlots[5] & CH_STAG_MASK) != CH_STAG_CLOSURE) return CH_DISPATCH_FALLBACK;
    const uint32_t stepOff = gSlots[0] & ~7u;
    if (stepOff == 0u) return CH_DISPATCH_FALLBACK;
    ChCellHeader sh;
    memcpy(&sh, cage + stepOff, sizeof(sh));
    if (sh.kind != CH_CELL_CLOSURE || (sh.flags & CH_FLAG_CLASS_CTOR) != 0) return CH_DISPATCH_FALLBACK;
    const uint32_t stepFnId = sh.extra;
    if ((stepFnId & CH_UNMAT_FN_BIT) != 0u || stepFnId >= vm->numFuncs) return CH_DISPATCH_FALLBACK;
    const ChFuncMeta *cfm = &vm->funcs[stepFnId];
    if (cfm->pad1 != (uint16_t)vm->padFast) return CH_DISPATCH_FALLBACK;
    if (cfm->aotFn != NULL && vm->aotDepth >= CH_AOT_MAX_DEPTH) return CH_DISPATCH_FALLBACK;
    const uint32_t stepRegs = cfm->numRegs;
    const uint32_t extra = 2u > stepRegs ? 2u : 0u;
    uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (fp + 1 >= vm->frameEnd || base + extra + stepRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;
    const uint32_t pOff = vm->nurseryPtr;
    if (pOff + cellSz > vm->nurseryEnd || pOff + cellSz < pOff) return CH_DISPATCH_FALLBACK;
    vm->nurseryPtr = pOff + cellSz;
    ChObjectCell pCell = { { CH_CELL_OBJECT, 0u, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
    memcpy(cage + pOff, &pCell, sizeof(pCell));
    const uint32_t pSlots[4] = { CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(cage + pOff + sizeof(ChObjectCell), pSlots, sizeof(pSlots));
    const uint32_t stateRunning = (1u << 3) | CH_STAG_SMI;
    const uint32_t pSv = pOff | CH_STAG_OBJECT;
    memcpy(cage + genOff + sizeof(ChObjectCell) + 4u, &stateRunning, 4);
    memcpy(cage + genOff + sizeof(ChObjectCell) + 16u, &pSv, 4);
    ch_check_write_barrier(vm, genOff, pSv);
    const uint64_t argVal = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
    return ch_interp_async_gen_step_common(
        vm, fp, ip, thisVal, CH_PTAG_OBJECT | (uint64_t)pOff, stepOff, stepFnId, 0, argVal, 1, out
    );
}

static __attribute__((noinline)) int32_t ch_interp_async_gen_resume(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (fp == NULL || argc < 2u || vm->gcStress != 0 || vm->hasFuelLimit != 0 ||
        vm->asyncGenShapeId == 0u || vm->iterResultShape == 0u ||
        vm->agFinishNativeId == UINT32_MAX ||
        vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm) ||
        !ch_is_object(args[0])) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint64_t genVal = args[0];
    const uint32_t genOff = ch_as_ptr(genVal);
    if (genOff == 0u) return CH_DISPATCH_FALLBACK;
    const uint8_t *cage = vm->cageBase;
    ChCellHeader gh;
    memcpy(&gh, cage + genOff, sizeof(gh));
    if (gh.kind != CH_CELL_OBJECT || gh.extra != vm->asyncGenShapeId ||
        gh.aux < 6u || (gh.flags & CH_FLAG_FROZEN) != 0) {
        return CH_DISPATCH_FALLBACK;
    }
    uint32_t gSlots[6];
    memcpy(gSlots, cage + genOff + sizeof(ChObjectCell), sizeof(gSlots));
    if ((gSlots[0] & CH_STAG_MASK) != CH_STAG_CLOSURE ||
        gSlots[1] != ((1u << 3) | CH_STAG_SMI) ||
        (gSlots[4] & CH_STAG_MASK) != CH_STAG_OBJECT ||
        (gSlots[4] & ~7u) == 0u) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t stepOff = gSlots[0] & ~7u;
    if (stepOff == 0u) return CH_DISPATCH_FALLBACK;
    ChCellHeader sh;
    memcpy(&sh, cage + stepOff, sizeof(sh));
    if (sh.kind != CH_CELL_CLOSURE || (sh.flags & CH_FLAG_CLASS_CTOR) != 0) return CH_DISPATCH_FALLBACK;
    const uint32_t stepFnId = sh.extra;
    if ((stepFnId & CH_UNMAT_FN_BIT) != 0u || stepFnId >= vm->numFuncs) return CH_DISPATCH_FALLBACK;
    const ChFuncMeta *cfm = &vm->funcs[stepFnId];
    if (cfm->pad1 != (uint16_t)vm->padFast) return CH_DISPATCH_FALLBACK;
    if (cfm->aotFn != NULL && vm->aotDepth >= CH_AOT_MAX_DEPTH) return CH_DISPATCH_FALLBACK;
    const uint32_t stepRegs = cfm->numRegs;
    const uint32_t extra = 2u > stepRegs ? 2u : 0u;
    uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (fp + 1 >= vm->frameEnd || base + extra + stepRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;
    const uint64_t pVal = CH_PTAG_OBJECT | (uint64_t)(gSlots[4] & ~7u);
    const int32_t stepCmd = (argc >= 3u && args[2] == CH_ETAG_TRUE) ? 4 : 0;
    return ch_interp_async_gen_step_common(
        vm, fp, ip, genVal, pVal, stepOff, stepFnId, stepCmd, args[1], 0, out
    );
}

static inline uint32_t ch_aot_ready_closure_fn(const ChVmState *vm, uint64_t target, uint8_t forbidFlag);

/* Calls `fn` (a closure of the active realm, a generator method, or a builtin with a C version) from
 * a C builtin that runs above the frame `fp`. Returns CH_DISPATCH_FALLBACK, with nothing done, when
 * Swift must make the call. The caller keeps its heap values in a ChRootBlock. */
static int32_t ch_interp_call_fn(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint64_t fn,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (fp == NULL || vm->hasFuelLimit != 0) return CH_DISPATCH_FALLBACK;
    if (ch_is_object(fn)) {
        const uint32_t fOff = ch_as_ptr(fn);
        if (fOff == 0u) return CH_DISPATCH_FALLBACK;
        ChCellHeader fh;
        memcpy(&fh, vm->cageBase + fOff, sizeof(fh));
        if (fh.kind != CH_CELL_NATIVE_FN || (fh.flags & CH_FLAG_JSI_HOST_FN) != 0) return CH_DISPATCH_FALLBACK;
        if (ch_interp_gen_cmd(fh.aux) != UINT32_MAX) return ch_interp_gen_method(vm, fp, ip, fh.aux, thisVal, args, argc, out);
        if (fh.aux == CH_NATIVE_FAST_ASYNC_GEN_NEXT) return ch_interp_async_gen_next(vm, fp, ip, thisVal, args, argc, out);
        if (fh.aux != CH_NATIVE_FAST_NONE && ch_is_direct_interp_builtin_kind(fh.aux) &&
            ch_interp_call_builtin(vm, fh.aux, thisVal, args, argc, out)) {
            return CH_DISPATCH_OK;
        }
        return CH_DISPATCH_FALLBACK;
    }
    if (!ch_is_closure(fn) || ch_as_ptr(fn) == 0u || argc > UINT16_MAX || vm->hostCallDepth >= vm->hostCallDepthMax ||
        ch_interp_nested_call_overflows(vm)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t clOff = ch_as_ptr(fn);
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, fp, ip, clOff, CH_FLAG_CLASS_CTOR, 1);
    if (fnId == UINT32_MAX) return CH_DISPATCH_FALLBACK;
    const uint32_t numRegs = vm->funcs[fnId].numRegs;
    const uint32_t extra = argc > numRegs ? argc : 0u;
    const uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (fp + 1 >= vm->frameEnd || base + extra + numRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;
    vm->fp = fp;
    if (ip != NULL) vm->curIp = ip;
    const int32_t st = ch_interp_call_closure_nested(vm, clOff, fnId, thisVal, args, argc, out);
    vm->fp = fp;
    return st;
}

static __attribute__((noinline)) int32_t ch_interp_async_call_method(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (argc < 2u) return CH_DISPATCH_FALLBACK;
    return ch_interp_call_fn(vm, fp, ip, args[1], args[0], args + 2, argc - 2u, out);
}

// @ref LLP 0007#promise-jobs -- the cells are those of makeResolveRejectPair in Swift
int32_t ch_promise_construct(ChVmState *vm, ChCallFrame *fp, uint32_t ctorOff, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    if (argc < 1u || !ch_is_closure(args[0]) || vm->gcStress != 0u || fp == NULL || vm->promiseCtor == 0u ||
        ch_as_ptr(vm->promiseCtor) != ctorOff || vm->promiseProto == 0u || vm->promiseShapeId == 0u ||
        vm->promiseBoxShapeId == 0u || vm->promiseSettleFn == 0u || vm->promiseResolveFnId == 0u) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t pSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t boxSize = (uint32_t)((sizeof(ChObjectCell) + 2u * 4u + 7u) & ~(size_t)7u);
    const uint32_t fnSize = (uint32_t)((sizeof(ChClosureCell) + 2u * 4u + 7u) & ~(size_t)7u);
    const uint32_t pOff = vm->nurseryPtr;
    const uint32_t boxOff = pOff + pSize;
    const uint32_t resOff = boxOff + boxSize;
    const uint32_t rejOff = resOff + fnSize;
    const uint32_t end = rejOff + fnSize;
    if (end > vm->nurseryEnd || end < pOff) return CH_DISPATCH_FALLBACK;
    vm->nurseryPtr = end;
    uint8_t *cage = vm->cageBase;
    const ChObjectCell pCell = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->promiseShapeId }, 0u, vm->promiseProto };
    const uint32_t pSlots[4] = { CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(cage + pOff, &pCell, sizeof(pCell));
    memcpy(cage + pOff + sizeof(pCell), pSlots, sizeof(pSlots));
    const ChObjectCell box = { { CH_CELL_OBJECT, vm->allocFlags, 2u, vm->promiseBoxShapeId }, 0u, 0u };
    const uint32_t boxSlots[2] = { pOff | CH_STAG_OBJECT, CH_SV_FALSE };
    memcpy(cage + boxOff, &box, sizeof(box));
    memcpy(cage + boxOff + sizeof(box), boxSlots, sizeof(boxSlots));
    const uint8_t fnFlags = (uint8_t)(vm->promiseResolveFlags | vm->allocFlags);
    const uint32_t upvalues[2] = { boxOff | CH_STAG_OBJECT, ch_as_ptr(vm->promiseSettleFn) | CH_STAG_OBJECT };
    const ChClosureCell res = { { CH_CELL_CLOSURE, fnFlags, 2u, vm->promiseResolveFnId - 1u }, 0u, 0u };
    memcpy(cage + resOff, &res, sizeof(res));
    memcpy(cage + resOff + sizeof(res), upvalues, sizeof(upvalues));
    const ChClosureCell rej = { { CH_CELL_CLOSURE, fnFlags, 2u, vm->promiseRejectFnId - 1u }, 0u, 0u };
    memcpy(cage + rejOff, &rej, sizeof(rej));
    memcpy(cage + rejOff + sizeof(rej), upvalues, sizeof(upvalues));

    uint64_t roots[3] = { CH_PTAG_OBJECT | (uint64_t)pOff, CH_PTAG_OBJECT | (uint64_t)boxOff, CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, 3u, 0u };
    vm->cRootChain = &block;
    const uint64_t cargs[2] = { CH_PTAG_CLOSURE | (uint64_t)resOff, CH_PTAG_CLOSURE | (uint64_t)rejOff };
    uint64_t ignored = CH_ETAG_UNDEFINED;
    int32_t st = ch_interp_call_fn(vm, fp, NULL, args[0], CH_ETAG_UNDEFINED, cargs, 2u, &ignored);
    if (st == CH_DISPATCH_THROW) {
        roots[2] = vm->exception;
        vm->exception = CH_ETAG_UNDEFINED;
        st = CH_DISPATCH_OK;
        if (!ch_interp_promise_settle_box(vm, roots[1], 2u, roots[2])) {
            const uint64_t sargs[3] = { roots[1], ch_f64_to_u64(2.0), roots[2] };
            st = vm->ops.callNative(vm, vm->promiseSettleFn, CH_ETAG_UNDEFINED, sargs, 3u, &ignored);
        }
    }
    vm->cRootChain = block.prev;
    if (st == CH_DISPATCH_OK) *outRet = roots[0];
    return st;
}

/* ---- The iteration protocol in C ---------------------------------------------------------------
 *
 * The helpers of the compiler (__ch_get_iter, __ch_iter_step, __ch_spread_new, __ch_spread_into) and Array.from for
 * all iterables. ch_interp_call_builtin does the cases that run no script code. The functions here
 * can call `[Symbol.iterator]()`, `next()`, and map functions. They find methods through the shared
 * property cache (megaGetCache), so a change to a prototype needs no guard. The rare parts
 * are in Swift (ChVmState.iterOp).
 * @ref LLP 0003#iteration-in-c -- which steps make no { value, done } object */

/* ops.* and iterOp calls need the current frame. */
static inline int32_t ch_interp_iter_op(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t op, uint64_t a, uint64_t b, uint64_t *out) {
    vm->fp = fp;
    if (ip != NULL) vm->curIp = ip;
    return vm->iterOp(vm, op, a, b, out);
}

static inline int ch_is_object_or_closure(uint64_t v) {
    return ch_is_object(v) || ch_is_closure(v);
}

/* The kind of the native function `fn`, or CH_NATIVE_FAST_NONE. */
static inline uint32_t ch_interp_native_kind(const ChVmState *vm, uint64_t fn) {
    if (!ch_is_object(fn) || ch_as_ptr(fn) == 0u) return CH_NATIVE_FAST_NONE;
    ChCellHeader h;
    memcpy(&h, vm->cageBase + ch_as_ptr(fn), sizeof(h));
    return h.kind == CH_CELL_NATIVE_FN && (h.flags & CH_FLAG_JSI_HOST_FN) == 0 ? h.aux : CH_NATIVE_FAST_NONE;
}

/* GetIterator(target) after ch_interp_get_array_iter returned 0. CH_DISPATCH_FALLBACK = nothing is done, and
 * Swift must do it. */
static int32_t ch_interp_get_iterator_general(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t target, uint64_t *out) {
    uint64_t method, holder = target;
    if (vm->hasFuelLimit != 0) return CH_DISPATCH_FALLBACK;
    const uint8_t *const cage = vm->cageBase;
    if (ch_is_object(target) && ch_as_ptr(target) != 0u && cage[ch_as_ptr(target)] == CH_CELL_TYPED_ARRAY) {
        /* A typed array without properties of its own: the caches know only its prototype. */
        ChCellHeader th;
        memcpy(&th, cage + ch_as_ptr(target), sizeof(th));
        if ((th.flags & CH_FLAG_TA_HAS_PROPS) != 0 || th.aux >= 12u || vm->typedArraySubProtos[th.aux] == 0u) return CH_DISPATCH_FALLBACK;
        holder = CH_PTAG_OBJECT | (uint64_t)vm->typedArraySubProtos[th.aux];
    }
    if (ch_mega_get_fast(vm, cage, holder, vm->iteratorAtom, &method, NULL) != 1 &&
        (holder == target || ch_shape_get_prop_cold(vm, cage, holder, vm->iteratorAtom, &method) != 1)) {
        return CH_DISPATCH_FALLBACK;
    }
    if (ch_interp_native_kind(vm, method) == CH_NATIVE_FAST_ITER_SELF) {
        *out = target;
        return CH_DISPATCH_OK;
    }
    const int32_t st = ch_interp_call_fn(vm, fp, ip, method, target, NULL, 0u, out);
    if (st == CH_DISPATCH_OK && !ch_is_object_or_closure(*out)) {
        return ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_BAD_RESULT, *out, 0u, out);
    }
    return st;
}

/* GetIterator(target). CH_DISPATCH_FALLBACK = nothing is done, and Swift must do it. */
static int32_t ch_interp_get_iterator(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t target, uint64_t *out) {
    if (ch_interp_get_array_iter(vm, target, out)) return CH_DISPATCH_OK;
    return ch_interp_get_iterator_general(vm, fp, ip, target, out);
}

/* __ch_iter_close(iter) after ch_interp_array_iter_close returned 0. The caller does not use a result
 * object. */
static int32_t ch_interp_iter_close(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t iter, uint64_t *out) {
    uint64_t method, res = CH_ETAG_UNDEFINED;
    if (vm->hasFuelLimit != 0 || ch_mega_get_fast(vm, vm->cageBase, iter, vm->returnAtom, &method, NULL) != 1) return CH_DISPATCH_FALLBACK;
    *out = CH_ETAG_UNDEFINED;
    if (method == CH_ETAG_UNDEFINED || method == CH_ETAG_NULL) return CH_DISPATCH_OK;
    if (ch_interp_native_kind(vm, method) == CH_NATIVE_FAST_GEN_RETURN) {
        uint32_t mode = CH_GEN_FRAME_VALUE;
        return ch_interp_gen_resume(vm, fp, ip, iter, 1u, CH_ETAG_UNDEFINED, &mode, &res);
    }
    const int32_t st = ch_interp_call_fn(vm, fp, ip, method, iter, NULL, 0u, &res);
    if (st == CH_DISPATCH_OK && !ch_is_object_or_closure(res)) return ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_BAD_RESULT, res, 0u, &res);
    return st;
}

/* ch_interp_iter_value for an iterator that ch_interp_iter_step_shared does not know. */
static int32_t ch_interp_iter_value_general(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, const uint64_t *roots, int *done, uint64_t *outVal) {
    uint64_t res = CH_ETAG_UNDEFINED;
    int32_t st;
    if (ch_interp_native_kind(vm, roots[1]) == CH_NATIVE_FAST_GEN_NEXT) {
        uint32_t mode = CH_GEN_FRAME_VALUE;
        st = ch_interp_gen_resume(vm, fp, ip, roots[0], 0u, CH_ETAG_UNDEFINED, &mode, &res);
        if (st == CH_DISPATCH_OK && (mode & CH_GEN_FRAME_HAS_VALUE) != 0u) {
            *done = (mode & CH_GEN_FRAME_DONE) != 0u;
            *outVal = res;
            return st;
        }
    } else {
        st = ch_interp_call_fn(vm, fp, ip, roots[1], roots[0], NULL, 0u, &res);
    }
    if (st == CH_DISPATCH_FALLBACK) st = ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_CALL, roots[1], roots[0], &res);
    if (st != CH_DISPATCH_OK) return st;
    if (!ch_is_object_or_closure(res)) return ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_BAD_RESULT, res, 0u, outVal);
    if (ch_is_object(res)) {
        const uint8_t *cage = vm->cageBase;
        const uint32_t off = ch_as_ptr(res);
        ChCellHeader rh;
        memcpy(&rh, cage + off, sizeof(rh));
        if (rh.kind == CH_CELL_OBJECT && rh.extra == vm->iterResultShape && rh.aux >= 2u) {
            uint32_t sv[2];
            memcpy(sv, cage + off + sizeof(ChObjectCell), sizeof(sv));
            *done = sv[1] == CH_SV_TRUE || (sv[1] != CH_SV_FALSE && ch_inline_truthy_cage(cage, ch_unpack_sv(cage, sv[1])));
            *outVal = ch_unpack_sv(cage, sv[0]);
            return CH_DISPATCH_OK;
        }
    }
    ChRootBlock block = { vm->cRootChain, &res, 1u, 0 };
    vm->cRootChain = &block;
    uint64_t doneVal = CH_ETAG_UNDEFINED;
    if (ch_mega_get_fast(vm, vm->cageBase, res, vm->doneAtom, &doneVal, NULL) != 1) {
        st = ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_GET, res, vm->doneAtom, &doneVal);
    }
    if (st == CH_DISPATCH_OK) {
        *done = ch_inline_truthy(vm, doneVal);
        if (!*done && ch_mega_get_fast(vm, vm->cageBase, res, vm->valueAtom, outVal, NULL) != 1) {
            st = ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_GET, res, vm->valueAtom, outVal);
        }
    }
    vm->cRootChain = block.prev;
    return st;
}

/* IteratorStepValue for C loops: the next value of the iterator roots[0] with the `next` method
 * roots[1] (the caller keeps both in a ChRootBlock). *done is 1 at the end. The value is not
 * rooted. */
static int32_t ch_interp_iter_value(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, const uint64_t *roots, int *done, uint64_t *outVal) {
    const int r = ch_interp_iter_step_shared(vm, roots[0], roots[1], outVal);
    if (r >= 0) {
        *done = r;
        return CH_DISPATCH_OK;
    }
    return ch_interp_iter_value_general(vm, fp, ip, roots, done, outVal);
}

/* Gives the plain array `arr` room for `more` elements when the nursery has space. */
static void ch_interp_array_reserve(ChVmState *vm, uint64_t arr, uint32_t more) {
    uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(arr);
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (vm->gcStress != 0 || ac.header.aux != CH_ELEM_PACKED_SV || ac.storage == 0u ||
        (ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || more > CH_ARRAY_DENSE_LIMIT || ac.header.extra > CH_ARRAY_DENSE_LIMIT) {
        return;
    }
    ChSmallValueArrayCell sa;
    memcpy(&sa, cage + ac.storage, sizeof(sa));
    const uint32_t total = ac.header.extra + more;
    if (sa.len != ac.header.extra || total <= sa.header.extra || total > CH_ARRAY_DENSE_LIMIT) return;
    const uint32_t size = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)total * 4u + 7u) & ~(size_t)7u);
    const uint32_t dst = vm->nurseryPtr;
    if (dst + size > vm->nurseryEnd || dst + size < dst) return;
    vm->nurseryPtr = dst + size;
    const ChSmallValueArrayCell cell = { { CH_CELL_SV_ARRAY, 0u, 0u, total }, sa.len, 0u };
    memcpy(cage + dst, &cell, sizeof(cell));
    memcpy(cage + dst + sizeof(cell), cage + ac.storage + sizeof(cell), (size_t)sa.len * 4u);
    memcpy(cage + off + offsetof(ChArrayCell, storage), &dst, 4);
    ch_check_write_barrier(vm, off, dst | CH_STAG_OBJECT);
}

/* The largest number of values that the native iterator `iter` can still give, or 0 when it is not
 * known. */
static uint32_t ch_interp_iter_remaining(const ChVmState *vm, uint64_t iter) {
    if (!ch_is_object(iter) || ch_as_ptr(iter) == 0u) return 0u;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(iter);
    ChCellHeader ih;
    memcpy(&ih, cage + off, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.aux < 4u || ih.extra == 0u) return 0u;
    uint32_t it[4];
    memcpy(it, cage + off + sizeof(ChObjectCell), sizeof(it));
    const uint32_t tOff = it[0] & ~CH_STAG_MASK;
    if ((it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0u || tOff == 0u) return 0u;
    const uint32_t pos = it[1] >> 3;
    uint32_t len = 0u;
    if (ih.extra == vm->arrayIterShape || ih.extra == vm->stringIterShape) {
        if ((it[0] & CH_STAG_MASK) != (ih.extra == vm->arrayIterShape ? CH_STAG_OBJECT : CH_STAG_STRING)) return 0u;
        ChCellHeader th;
        memcpy(&th, cage + tOff, sizeof(th));
        if (ih.extra == vm->arrayIterShape && th.kind != CH_CELL_ARRAY) return 0u;
        len = th.extra;
    } else if (ih.extra == vm->mapIterShape || ih.extra == vm->setIterShape) {
        if ((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT) return 0u;
        ChCollTable *t = ch_interp_coll_table(vm, CH_PTAG_OBJECT | (uint64_t)tOff, ih.extra == vm->setIterShape ? 1u : 0u);
        if (t == NULL || !ch_interp_coll_iter_is_valid(it)) return 0u;
        const uint32_t left = t->count - ch_coll_seek(t, ch_interp_coll_iter_order(it));
        return left < t->liveCount ? left : t->liveCount;
    }
    return len > pos ? len - pos : 0u;
}

/* Appends keys, values, or entries (`what` is 0, 1, or 2) of a Map or Set to the array at `arrOff`, from
 * the table entry `idx` on, as many as fit in the storage of the array and in the nursery. Returns the
 * index of the next table entry. */
static uint32_t ch_interp_append_table(ChVmState *vm, uint32_t arrOff, const ChCollTable *t, uint32_t idx, uint32_t isSet, uint32_t what) {
    uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (ac.header.aux != CH_ELEM_PACKED_SV || ac.storage == 0u) return idx;
    ChSmallValueArrayCell sa;
    memcpy(&sa, cage + ac.storage, sizeof(sa));
    if (sa.len != ac.header.extra) return idx;
    uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    uint32_t len = sa.len;
    for (; idx < t->count && len < sa.header.extra; idx++) {
        const ChCollEntry *e = &t->entries[idx];
        if (!e->alive) continue;
        const uint64_t key = e->key, value = isSet ? key : e->value;
        uint64_t v = what == 0u ? key : value;
        uint32_t sv;
        if (what == 2u && !ch_interp_new_pair(vm, key, value, &v)) break;
        if (!ch_try_pack_sv_fast(vm, v, &sv)) break;
        memcpy(el + (size_t)len * 4u, &sv, 4);
        ch_check_write_barrier(vm, ac.storage, sv);
        len++;
    }
    memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &len, 4);
    memcpy(cage + arrOff + offsetof(ChArrayCell, header.extra), &len, 4);
    return idx;
}

/* The values of a Map or Set iterator, as many as ch_interp_append_table appends to the array `arr`. The
 * iterator then points at the next entry. */
static void ch_interp_append_coll(ChVmState *vm, uint64_t arr, uint64_t iter, uint32_t isSet) {
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iter);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (ih.kind != CH_CELL_OBJECT || ih.extra != (isSet ? vm->setIterShape : vm->mapIterShape) || ih.extra == 0u || ih.aux < 4u) return;
    uint32_t it[4];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    if ((it[0] & CH_STAG_MASK) != CH_STAG_OBJECT || !ch_interp_coll_iter_is_valid(it) || (it[2] & CH_STAG_MASK) != CH_STAG_SMI || (it[2] >> 3) > 2u) {
        return;
    }
    ChCollTable *t = ch_interp_coll_table(vm, CH_PTAG_OBJECT | (uint64_t)(it[0] & ~CH_STAG_MASK), isSet);
    if (t == NULL) return;
    const uint32_t idx = ch_interp_append_table(vm, ch_as_ptr(arr), t, ch_coll_seek(t, ch_interp_coll_iter_order(it)), isSet, it[2] >> 3);
    ch_interp_coll_iter_set_order(cage, itOff, ch_coll_order(t, idx));
}

/* ch_interp_spread_new for a Map or Set with the builtin iterator. */
static CH_NOINLINE int ch_interp_spread_new_coll(ChVmState *vm, uint64_t src, uint32_t reserve, uint64_t *out) {
    const uint8_t *const cage = vm->cageBase;
    const uint32_t isSet = (uint32_t)ch_interp_coll_has_intrinsic_iter(vm, cage, src, 1u);
    if (isSet == 0u && !ch_interp_coll_has_intrinsic_iter(vm, cage, src, 0u)) return 0;
    const ChCollTable *const t = ch_interp_coll_table(vm, src, isSet);
    if (t == NULL || t->liveCount > CH_ARRAY_DENSE_LIMIT || !ch_interp_coll_iter_next_is_intrinsic(vm, cage, isSet)) return 0;
    const uint32_t savedNursery = vm->nurseryPtr, cap = t->liveCount + reserve;
    uint64_t arr;
    if ((uint64_t)savedNursery + (uint64_t)cap * 4u > vm->nurseryEnd || !ch_new_array_fast(vm, cap, CH_ELEM_PACKED_SV, &arr)) return 0;
    ch_interp_append_table(vm, ch_as_ptr(arr), t, 0u, isSet, isSet ? 1u : 2u);
    uint32_t len;
    memcpy(&len, cage + ch_as_ptr(arr) + offsetof(ChArrayCell, header.extra), 4);
    if (len != t->liveCount) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    *out = arr;
    return 1;
}

/* The first characters of a string iterator, as long as they are ASCII and fit in the storage of the
 * array `arr`. */
static void ch_interp_append_ascii_chars(ChVmState *vm, uint64_t arr, uint64_t iter) {
    uint8_t *cage = vm->cageBase;
    const uint32_t itOff = ch_as_ptr(iter), off = ch_as_ptr(arr);
    ChCellHeader ih;
    memcpy(&ih, cage + itOff, sizeof(ih));
    if (vm->asciiCharStrings == NULL || ih.kind != CH_CELL_OBJECT || ih.extra != vm->stringIterShape || ih.extra == 0u || ih.aux < 2u) return;
    uint32_t it[2];
    memcpy(it, cage + itOff + sizeof(ChObjectCell), sizeof(it));
    const uint32_t strOff = it[0] & ~CH_STAG_MASK;
    if ((it[0] & CH_STAG_MASK) != CH_STAG_STRING || strOff == 0u || (it[1] & CH_STAG_MASK) != CH_STAG_SMI || (it[1] & 0x80000000u) != 0u) return;
    ChCellHeader sh;
    memcpy(&sh, cage + strOff, sizeof(sh));
    const uint8_t *s;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (!ch_string_cell_bytes(cage, strOff, &sh, &s) || ac.header.aux != CH_ELEM_PACKED_SV || ac.storage == 0u) return;
    ChSmallValueArrayCell sa;
    memcpy(&sa, cage + ac.storage, sizeof(sa));
    const uint32_t pos = it[1] >> 3;
    if (sa.len != ac.header.extra || pos >= sh.extra || sh.extra >= 268435440u) return;
    const uint32_t room = sa.header.extra - sa.len, left = sh.extra - pos;
    const uint32_t max = room < left ? room : left;
    uint32_t n = 0;
    while (n < max && s[pos + n] < 0x80u) n++;
    ch_interp_put_ascii_chars(vm, cage + ac.storage + sizeof(sa) + (size_t)sa.len * 4u, s + pos, n);
    const uint32_t len = sa.len + n;
    memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &len, 4);
    memcpy(cage + off + offsetof(ChArrayCell, header.extra), &len, 4);
    it[1] = ((pos + n) << 3) | CH_STAG_SMI;
    memcpy(cage + itOff + sizeof(ChObjectCell) + 4u, &it[1], 4);
}

enum { CH_ITER_R_ITER, CH_ITER_R_NEXT, CH_ITER_R_ARR, CH_ITER_R_MAP, CH_ITER_R_THIS, CH_ITER_R_COUNT };

/* Appends the values of the iterator roots[CH_ITER_R_ITER] to the plain array roots[CH_ITER_R_ARR],
 * through the map function roots[CH_ITER_R_MAP] when it is not undefined. The roots are in a
 * ChRootBlock. The caller adds `reserve` more elements after it. */
static int32_t ch_interp_append_iterator(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t *roots, uint32_t reserve) {
    if (ch_mega_get_fast(vm, vm->cageBase, roots[CH_ITER_R_ITER], vm->nextAtom, &roots[CH_ITER_R_NEXT], NULL) != 1) {
        uint64_t next = CH_ETAG_UNDEFINED;
        const int32_t st = ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_GET, roots[CH_ITER_R_ITER], vm->nextAtom, &next);
        if (st != CH_DISPATCH_OK) return st;
        roots[CH_ITER_R_NEXT] = next;
    }
    const int hasMap = roots[CH_ITER_R_MAP] != CH_ETAG_UNDEFINED;
    const uint32_t kind = ch_interp_native_kind(vm, roots[CH_ITER_R_NEXT]);
    if (kind == CH_NATIVE_FAST_ARRAY_ITER_NEXT || kind == CH_NATIVE_FAST_MAP_ITER_NEXT ||
        kind == CH_NATIVE_FAST_SET_ITER_NEXT || kind == CH_NATIVE_FAST_STRING_ITER_NEXT) {
        ch_interp_array_reserve(vm, roots[CH_ITER_R_ARR], ch_interp_iter_remaining(vm, roots[CH_ITER_R_ITER]) + reserve);
        if (!hasMap && (kind == CH_NATIVE_FAST_MAP_ITER_NEXT || kind == CH_NATIVE_FAST_SET_ITER_NEXT)) {
            ch_interp_append_coll(vm, roots[CH_ITER_R_ARR], roots[CH_ITER_R_ITER], kind == CH_NATIVE_FAST_SET_ITER_NEXT ? 1u : 0u);
        }
        if (!hasMap && kind == CH_NATIVE_FAST_STRING_ITER_NEXT) {
            ch_interp_append_ascii_chars(vm, roots[CH_ITER_R_ARR], roots[CH_ITER_R_ITER]);
        }
    }
    for (uint32_t k = 0;; k++) {
        int done = 0;
        uint64_t v = CH_ETAG_UNDEFINED;
        int32_t st = kind == CH_NATIVE_FAST_GEN_NEXT ? ch_interp_iter_value_general(vm, fp, ip, roots, &done, &v)
                                                     : ch_interp_iter_value(vm, fp, ip, roots, &done, &v);
        if (st != CH_DISPATCH_OK || done) return st;
        if (hasMap) {
            const uint64_t args[2] = { v, ch_f64_to_u64_nonan((double)k) };
            st = ch_interp_call_fn(vm, fp, ip, roots[CH_ITER_R_MAP], roots[CH_ITER_R_THIS], args, 2u, &v);
            if (st == CH_DISPATCH_FALLBACK) {
                vm->fp = fp;
                if (ip != NULL) vm->curIp = ip;
                st = vm->ops.callNative(vm, roots[CH_ITER_R_MAP], roots[CH_ITER_R_THIS], args, 2u, &v);
            }
        }
        if (st == CH_DISPATCH_OK && !ch_array_push_fast(vm, roots[CH_ITER_R_ARR], v)) {
            vm->fp = fp;
            if (ip != NULL) vm->curIp = ip;
            st = vm->ops.arrayPush(vm, roots[CH_ITER_R_ARR], v);
        }
        if (st != CH_DISPATCH_OK) {
            uint64_t ignored;
            if (st == CH_DISPATCH_THROW) ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_CLOSE, roots[CH_ITER_R_ITER], 0u, &ignored);
            return st;
        }
    }
}

/* Appends the values of the iterable `src` to the new array `target` (__ch_spread_into), or to an array
 * that it makes when `target` is undefined (__ch_spread_new). */
static __attribute__((noinline)) int32_t ch_interp_spread_iterable(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t target, uint64_t src, uint32_t reserve, uint64_t *out) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp == NULL) return CH_DISPATCH_FALLBACK;
    if (target != CH_ETAG_UNDEFINED) {
        if (!ch_is_object(target) || ch_as_ptr(target) == 0u) return CH_DISPATCH_FALLBACK;
        ChCellHeader th;
        memcpy(&th, vm->cageBase + ch_as_ptr(target), sizeof(th));
        if (th.kind != CH_CELL_ARRAY) return CH_DISPATCH_FALLBACK;
    }
    uint64_t roots[CH_ITER_R_COUNT] = { CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, target, CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, CH_ITER_R_COUNT, 0 };
    vm->cRootChain = &block;
    uint64_t iter = CH_ETAG_UNDEFINED;
    int32_t st = ch_interp_get_iterator(vm, fp, ip, src, &iter);
    if (st == CH_DISPATCH_OK) {
        roots[CH_ITER_R_ITER] = iter;
        if (target == CH_ETAG_UNDEFINED) {
            uint64_t arr = CH_ETAG_UNDEFINED;
            vm->fp = fp;
            if (ip != NULL) vm->curIp = ip;
            st = ch_interp_iter_new_result(vm, 4u, 0, &arr);
            roots[CH_ITER_R_ARR] = arr;
        }
    }
    if (st == CH_DISPATCH_OK) st = ch_interp_append_iterator(vm, fp, ip, roots, reserve);
    vm->cRootChain = block.prev;
    if (st == CH_DISPATCH_OK) *out = roots[CH_ITER_R_ARR];
    return st;
}

/* Array.from(items, mapFn, thisArg) for an iterable, when `this` is %Array%. */
static __attribute__((noinline)) int32_t ch_interp_array_from(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp == NULL || argc < 1u || !ch_is_object(thisVal) || ch_as_ptr(thisVal) == 0u) return CH_DISPATCH_FALLBACK;
    ChCellHeader ch;
    memcpy(&ch, vm->cageBase + ch_as_ptr(thisVal), sizeof(ch));
    if (ch.kind != CH_CELL_NATIVE_FN || ch.extra != vm->arrayCtorNativeId) return CH_DISPATCH_FALLBACK;
    const uint64_t mapFn = argc > 1u ? args[1] : CH_ETAG_UNDEFINED;
    if (mapFn != CH_ETAG_UNDEFINED && !ch_is_closure(mapFn)) {
        if (!ch_is_object(mapFn) || ch_as_ptr(mapFn) == 0u) return CH_DISPATCH_FALLBACK;
        ChCellHeader mh;
        memcpy(&mh, vm->cageBase + ch_as_ptr(mapFn), sizeof(mh));
        if (mh.kind != CH_CELL_NATIVE_FN) return CH_DISPATCH_FALLBACK;
    }
    uint64_t roots[CH_ITER_R_COUNT] = { CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, mapFn, argc > 2u ? args[2] : CH_ETAG_UNDEFINED };
    ChRootBlock block = { vm->cRootChain, roots, CH_ITER_R_COUNT, 0 };
    vm->cRootChain = &block;
    uint64_t iter = CH_ETAG_UNDEFINED, arr = CH_ETAG_UNDEFINED;
    int32_t st = ch_interp_get_iterator(vm, fp, ip, args[0], &iter);
    if (st == CH_DISPATCH_OK) {
        roots[CH_ITER_R_ITER] = iter;
        vm->fp = fp;
        if (ip != NULL) vm->curIp = ip;
        st = ch_interp_iter_new_result(vm, 4u, 0, &arr);
    }
    if (st == CH_DISPATCH_OK) {
        roots[CH_ITER_R_ARR] = arr;
        st = ch_interp_append_iterator(vm, fp, ip, roots, 0u);
    }
    vm->cRootChain = block.prev;
    if (st == CH_DISPATCH_OK) *out = roots[CH_ITER_R_ARR];
    return st;
}

/* __ch_make_generator(step): the generator object of the generator function that runs in `fp`. */
static int32_t ch_interp_make_generator(ChVmState *vm, const ChCallFrame *fp, const uint64_t *args, uint32_t argc, uint64_t *out) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp == NULL || fp->closure == 0u || argc < 1u || vm->gcStress != 0 || vm->genShapeId == 0u ||
        !ch_is_closure(args[0]) || ch_as_ptr(args[0]) == 0u) {
        return CH_DISPATCH_FALLBACK;
    }
    uint8_t *cage = vm->cageBase;
    /* `prototype` of the generator function, after its first read. */
    uint32_t proto;
    memcpy(&proto, cage + fp->closure + offsetof(ChClosureCell, env), 4);
    if (proto == 0u) return CH_DISPATCH_FALLBACK;
    ChCellHeader ph;
    memcpy(&ph, cage + proto, sizeof(ph));
    if (ph.kind != CH_CELL_OBJECT) return CH_DISPATCH_FALLBACK;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + size > vm->nurseryEnd || off + size < off) return CH_DISPATCH_FALLBACK;
    vm->nurseryPtr = off + size;
    const ChObjectCell oc = { { CH_CELL_OBJECT, 0u, 4u, vm->genShapeId }, 0u, proto };
    memcpy(cage + off, &oc, sizeof(oc));
    const uint32_t slots[4] = { ch_as_ptr(args[0]) | CH_STAG_CLOSURE, CH_STAG_SMI, CH_SV_UNDEFINED, CH_SV_UNDEFINED };
    memcpy(cage + off + sizeof(oc), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)off;
    return CH_DISPATCH_OK;
}

/* 1 for the builtins of ch_interp_iteration_builtin. */
static inline int ch_is_iteration_builtin_kind(uint16_t aux) {
    switch (aux) {
    case CH_NATIVE_FAST_ITER_STEP:
    case CH_NATIVE_FAST_ITER_STEP_ARG:
    case CH_NATIVE_FAST_ITER_CLOSE:
    case CH_NATIVE_FAST_GET_ITER:
    case CH_NATIVE_FAST_SPREAD_INTO:
    case CH_NATIVE_FAST_SPREAD_NEW:
    case CH_NATIVE_FAST_ARRAY_FROM:
    case CH_NATIVE_FAST_MAKE_GENERATOR:
        return 1;
    default:
        return 0;
    }
}

/* The iteration builtins, after ch_interp_call_builtin returned 0. CH_DISPATCH_FALLBACK = nothing is
 * done, and Swift must run. */
static __attribute__((noinline)) int32_t ch_interp_iteration_builtin(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint32_t kind,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (vm->hasFuelLimit != 0) return CH_DISPATCH_FALLBACK;
    switch (kind) {
    case CH_NATIVE_FAST_ITER_STEP:
    case CH_NATIVE_FAST_ITER_STEP_ARG: {
        if (argc < 2u) return CH_DISPATCH_FALLBACK;
        const int32_t st = ch_interp_call_fn(vm, fp, ip, args[1], args[0], args + 2, kind == CH_NATIVE_FAST_ITER_STEP ? 0u : argc - 2u, out);
        if (st == CH_DISPATCH_OK && !ch_is_object_or_closure(*out)) {
            return ch_interp_iter_op(vm, fp, ip, CH_ITER_OP_BAD_RESULT, *out, 0u, out);
        }
        return st;
    }
    case CH_NATIVE_FAST_ITER_CLOSE:
        return argc >= 1u ? ch_interp_iter_close(vm, fp, ip, args[0], out) : CH_DISPATCH_FALLBACK;
    case CH_NATIVE_FAST_GET_ITER:
        return argc >= 1u ? ch_interp_get_iterator(vm, fp, ip, args[0], out) : CH_DISPATCH_FALLBACK;
    case CH_NATIVE_FAST_SPREAD_INTO:
        return argc >= 2u ? ch_interp_spread_iterable(vm, fp, ip, args[0], args[1], argc > 2u ? ch_interp_spread_reserve(args[2]) : 0u, out) : CH_DISPATCH_FALLBACK;
    case CH_NATIVE_FAST_SPREAD_NEW:
        return argc >= 2u ? ch_interp_spread_iterable(vm, fp, ip, CH_ETAG_UNDEFINED, args[0], ch_interp_spread_reserve(args[1]), out) : CH_DISPATCH_FALLBACK;
    case CH_NATIVE_FAST_ARRAY_FROM:
        return ch_interp_array_from(vm, fp, ip, thisVal, args, argc, out);
    case CH_NATIVE_FAST_MAKE_GENERATOR:
        return ch_interp_make_generator(vm, fp, args, argc, out);
    default:
        return CH_DISPATCH_FALLBACK;
    }
}

int32_t ch_iterator_step_value(ChVmState *vm, const uint64_t *iterAndNext, int32_t *done, uint64_t *outVal) {
    uint64_t roots[2] = { iterAndNext[0], iterAndNext[1] };
    ChRootBlock block = { vm->cRootChain, roots, 2u, 0 };
    vm->cRootChain = &block;
    int d = 0;
    const int32_t st = ch_interp_iter_value(vm, vm->fp, vm->curIp, roots, &d, outVal);
    vm->cRootChain = block.prev;
    *done = d;
    return st;
}

int32_t ch_append_iterable(ChVmState *vm, uint64_t arr, uint64_t items, uint64_t *out) {
    if (vm->fp == NULL || vm->hasFuelLimit != 0) return CH_DISPATCH_FALLBACK;
    if (ch_interp_spread_array(vm, arr, items, 0u)) {
        *out = arr;
        return CH_DISPATCH_OK;
    }
    return ch_interp_spread_iterable(vm, vm->fp, vm->curIp, arr, items, 0u, out);
}

/* JSON.parse(text) and JSON.stringify(value) for a site in the interpreter. Returns 0 when the caller
 * must call the Swift function: other arguments, or an error, which the Swift function throws. A
 * second run finds the error of JSON.parse again. JSON.stringify can run script code (`toJSON`,
 * getters), so the host keeps the error of such a call, and there is no second run.
 * @ref LLP 0003#json-in-c -- a safepoint: reload the cage after it */
static CH_NOINLINE int ch_interp_json_builtin(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t kind, const uint64_t *args, uint32_t argc, uint64_t *out) {
    const ChJsonHostOps *host = vm->jsonHost;
    if (host == NULL || argc == 0u || vm->hasFuelLimit != 0) return 0;
    /* The reviver and the replacer: only functions and objects have an effect. */
    if (argc >= 2u && (ch_is_object(args[1]) || ch_is_closure(args[1]))) return 0;
    ch_sync_before_slow(vm, fp, ip);
    if (kind == CH_NATIVE_FAST_JSON_PARSE) {
        return ch_is_string(args[0]) && ch_json_parse(vm, args[0], host, out, NULL, 0u) == CH_JSON_OK;
    }
    if (vm->jsonHasSpace != 0u || (argc >= 3u && args[2] != CH_ETAG_UNDEFINED && args[2] != CH_ETAG_NULL)) return 0;
    char message[256];
    message[0] = '\0';
    uint32_t hostCalls = 0u;
    const int32_t status = ch_json_stringify(vm, args[0], NULL, 0u, host, out, message, sizeof(message), &hostCalls);
    if (__builtin_expect(status != CH_JSON_OK, 0)) {
        if (hostCalls != 0u) host->keepError(vm, status, message);
        return 0;
    }
    return 1;
}

/* The calls that resume a generator, in a frame above `fp` (ch_interp_gen_frame): its methods, `yield*` over
 * a generator, and the end of a loop over a generator. Returns NULL when `kind` is a different function, and
 * when the general path must run. */
static CH_NOINLINE const ChCallFrame *ch_interp_gen_builtin_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint32_t dst) {
    switch (kind) {
    case CH_NATIVE_FAST_GEN_NEXT:
    case CH_NATIVE_FAST_GEN_RETURN:
    case CH_NATIVE_FAST_GEN_THROW:
        return ch_interp_gen_call_frame(vm, fp, ip, ics, thisVal, ch_interp_gen_cmd(kind), argc > 0u ? args[0] : CH_ETAG_UNDEFINED, dst, 0u);
    case CH_NATIVE_FAST_ITER_STEP:
    case CH_NATIVE_FAST_ITER_STEP_ARG:
        if (argc < 2u || ch_interp_native_kind(vm, args[1]) != CH_NATIVE_FAST_GEN_NEXT) return NULL;
        return ch_interp_gen_call_frame(vm, fp, ip, ics, args[0], 0u, kind == CH_NATIVE_FAST_ITER_STEP_ARG && argc > 2u ? args[2] : CH_ETAG_UNDEFINED, dst, 0u);
    case CH_NATIVE_FAST_ITER_CLOSE: {
        uint64_t method;
        if (argc < 1u || ch_mega_get_fast(vm, vm->cageBase, args[0], vm->returnAtom, &method, NULL) != 1 ||
            ch_interp_native_kind(vm, method) != CH_NATIVE_FAST_GEN_RETURN) {
            return NULL;
        }
        return ch_interp_gen_call_frame(vm, fp, ip, ics, args[0], 1u, CH_ETAG_UNDEFINED, dst, CH_GEN_FRAME_DISCARD);
    }
    default:
        return NULL;
    }
}

static __attribute__((noinline)) int32_t ch_interp_call_native(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint32_t dst, uint64_t *out) {
    if (ch_is_object(callee)) {
        const uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0) {
                if (ch_interp_gen_cmd(hdr.aux) != UINT32_MAX) {
                    if (ch_interp_gen_builtin_frame(vm, fp, ip, ics, hdr.aux, thisVal, args, argc, dst) != NULL) return CH_INTERP_FRAME_PUSHED;
                    const int32_t st = ch_interp_gen_method(vm, fp, ip, hdr.aux, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_ASYNC_GEN_NEXT) {
                    const int32_t st = ch_interp_async_gen_next(vm, fp, ip, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_ASYNC_GEN_RESUME) {
                    const int32_t st = ch_interp_async_gen_resume(vm, fp, ip, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_ASYNC_CALL_METHOD) {
                    const int32_t st = ch_interp_async_call_method(vm, fp, ip, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_BOUND) {
                    if (ch_interp_bound_frame(vm, fp, ip, ics, off, args, argc, dst) != NULL) return CH_INTERP_FRAME_PUSHED;
                } else if ((hdr.aux >= CH_NATIVE_FAST_ARRAY_FOR_EACH && hdr.aux <= CH_NATIVE_FAST_ARRAY_FIND_INDEX) ||
                           hdr.aux == CH_NATIVE_FAST_ARRAY_REDUCE || hdr.aux == CH_NATIVE_FAST_ARRAY_FLAT_MAP ||
                           (hdr.aux >= CH_NATIVE_FAST_ARRAY_FIND_LAST && hdr.aux <= CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT)) {
                    const int32_t st = ch_interp_array_iter(vm, fp, ip, hdr.aux, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_MAP_FOR_EACH || hdr.aux == CH_NATIVE_FAST_SET_FOR_EACH) {
                    const int32_t st = ch_interp_coll_for_each(vm, fp, ip, hdr.aux, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_ARRAY_SORT || hdr.aux == CH_NATIVE_FAST_ARRAY_TO_SORTED) {
                    const int32_t st = ch_interp_array_sort(vm, fp, ip, hdr.aux, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                } else if (hdr.aux == CH_NATIVE_FAST_JSON_PARSE || hdr.aux == CH_NATIVE_FAST_JSON_STRINGIFY) {
                    if (ch_interp_json_builtin(vm, fp, ip, hdr.aux, args, argc, out)) return CH_DISPATCH_OK;
                } else if (hdr.aux != CH_NATIVE_FAST_NONE && ch_interp_call_builtin(vm, hdr.aux, thisVal, args, argc, out)) {
                    return CH_DISPATCH_OK;
                } else if (ch_is_iteration_builtin_kind(hdr.aux)) {
                    if (ch_interp_gen_builtin_frame(vm, fp, ip, ics, hdr.aux, thisVal, args, argc, dst) != NULL) return CH_INTERP_FRAME_PUSHED;
                    const int32_t st = ch_interp_iteration_builtin(vm, fp, ip, hdr.aux, thisVal, args, argc, out);
                    if (st != CH_DISPATCH_FALLBACK) return st;
                }
                if ((hdr.aux == CH_NATIVE_FAST_FN_APPLY || hdr.aux == CH_NATIVE_FAST_FN_CALL || hdr.aux == CH_NATIVE_FAST_REFLECT_APPLY) &&
                    ch_interp_apply_frame(vm, fp, ip, ics, hdr.aux, thisVal, args, argc, dst) != NULL) {
                    return CH_INTERP_FRAME_PUSHED;
                }
                /* `native.call(thisArg, ...args)`: calls the target itself. */
                if (hdr.aux == CH_NATIVE_FAST_FN_CALL && argc >= 1u && ch_is_object(thisVal) && ch_as_ptr(thisVal) != 0u) {
                    ChCellHeader th;
                    memcpy(&th, vm->cageBase + ch_as_ptr(thisVal), sizeof(th));
                    if (th.kind == CH_CELL_NATIVE_FN && th.aux != CH_NATIVE_FAST_FN_CALL) {
                        return ch_interp_call_native(vm, fp, ip, ics, thisVal, args[0], args + 1, argc - 1u, dst, out);
                    }
                }
                if ((hdr.aux == CH_NATIVE_FAST_REFLECT_CONSTRUCT || hdr.aux == CH_NATIVE_FAST_CONSTRUCT_ARGS || hdr.aux == CH_NATIVE_FAST_CONSTRUCT_FORWARD) &&
                    ch_interp_reflect_construct_frame(vm, fp, ip, ics, args, argc, dst, hdr.aux == CH_NATIVE_FAST_CONSTRUCT_FORWARD ? 2 : (hdr.aux == CH_NATIVE_FAST_CONSTRUCT_ARGS ? 1 : 0)) != NULL) {
                    return CH_INTERP_FRAME_PUSHED;
                }
                if (argc == 1u && hdr.extra == vm->arrayPushNativeId &&
                    ch_try_array_push_1_fast(vm, vm->cageBase, callee, thisVal, args[0], out)) {
                    return CH_DISPATCH_OK;
                }
            }
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    return vm->ops.callNative(vm, callee, thisVal, args, argc, out);
}

/* CALL_METHOD callee read for receivers that are not plain objects (functions, arrays, strings):
 * ch_interp_get_prim_method out of line, before the generic PIC read, which these receivers miss.
 * Plain objects return 0 at once. */
static __attribute__((noinline)) int ch_interp_call_method_prim(const ChVmState *vm, uint64_t recv, const ChPic4 *ic, uint64_t *outCallee) {
    return ch_interp_get_prim_method(vm, vm->cageBase, vm->picEpoch, recv, ic, outCallee);
}

/* CALL_METHOD lookup after a ch_pic_get_prop_fast miss (`hit` 0), native accessor hit (`hit` 2),
 * or JS accessor hit (`hit` 3): tries prim-method / mega cache, runs plain JS getters directly in C,
 * then falls back to the Swift slow path. */
static __attribute__((noinline)) int32_t ch_interp_call_method_lookup_slow(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t recv, uint32_t atomId, ChPic4 *ic, int hit, uint32_t accFnId, uint64_t *outCallee) {
    if (hit == 0) {
        if (ic != NULL && ch_interp_get_prim_method(vm, vm->cageBase, vm->picEpoch, recv, ic, outCallee)) {
            return CH_DISPATCH_OK;
        }
        const ChFuncMeta *fm = &vm->funcs[fp->fnId];
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        const int mhit = ch_mega_get_fast(vm, vm->cageBase, recv, globalAtom, outCallee, ic);
        if (mhit == 1) {
            return CH_DISPATCH_OK;
        }
        if (mhit == 3) {
            hit = 3;
        } else {
            int found = ch_plain_get_prop_cached(vm, vm->cageBase, recv, globalAtom, ic, ic != NULL, outCallee);
            if (found == 0) {
                found = ch_get_prop_uncached(vm, vm->cageBase, recv, globalAtom, ic != NULL, outCallee);
            }
            if (found == 1) {
                return CH_DISPATCH_OK;
            }
            if (found == 3) {
                hit = 3;
            }
        }
    }
    if (hit == 3 && ch_interp_eval_getter(vm, *outCallee, recv, outCallee)) return CH_DISPATCH_OK;
    if (hit == 3 && vm->hasFuelLimit == 0 && vm->hostCallDepth < vm->hostCallDepthMax) {
        const uint64_t getter = *outCallee;
        const uint32_t gFnId = ch_interp_plain_call_target(vm, fp, ip, getter);
        if (gFnId != UINT32_MAX) {
            const uint32_t gRegs = vm->funcs[gFnId].numRegs;
            uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
            if (fp + 1 < vm->frameEnd && base + gRegs <= vm->regEnd) {
                ch_sync_before_slow(vm, fp, ip);
                return ch_interp_call_closure_nested(vm, ch_as_ptr(getter), gFnId, recv, NULL, 0, outCallee);
            }
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    if (hit == 3) {
        return vm->ops.callNative(vm, *outCallee, recv, NULL, 0, outCallee);
    }
    if (hit == 2) {
        if (ch_interp_coll_size(vm, accFnId, recv, outCallee)) return CH_DISPATCH_OK;
        return vm->ops.callNativeId(vm, accFnId, recv, NULL, 0, outCallee);
    }
    return vm->ops.getProp(vm, recv, atomId, ic, outCallee);
}

/* Inline own-inline PIC read over all 4 entries, with no calls and no side effects.
 * Shape IDs are immutable (delete/accessor/attribute changes always transition shapes), so
 * CH_PIC_OWN_INLINE entries do not depend on vm->picEpoch.
 * Returns: 1 = hit (*outVal set), 0 = not an own-inline hit (no outputs written). */
static inline __attribute__((always_inline)) int ch_pic_get_prop_own4(const uint8_t *cage, uint64_t objVal, const ChPic4 *ic, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT, 0)) return 0;
    const uint32_t shape = hdr.extra;
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(e0->shapeId == shape && (e0->kindEpoch & 0xffu) == CH_PIC_OWN_INLINE, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e0->slot * 4u, 4);
        *outVal = ch_unpack_sv_hot(cage, sv);
        return 1;
    }
    for (int i = 1; i < 4; i++) {
        const ChPicEntry *e = &ic->entries[i];
        const uint32_t kind = e->kindEpoch & 0xffu;
        if (e->shapeId == shape) {
            if (__builtin_expect(kind != CH_PIC_OWN_INLINE, 0)) return 0;
            uint32_t sv;
            memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
            *outVal = ch_unpack_sv_hot(cage, sv);
            return 1;
        }
        if (kind == CH_PIC_EMPTY) return 0;
    }
    return 0;
}

/* The value of the getter `get x() { return this.y; }` when `y` is an own property that the cache of the getter
 * has, without a frame. Returns 0, with nothing done, for all other getters and receivers.
 * @ref LLP 0003#getters -- which getters run without a frame, and where */
static inline int ch_interp_eval_getter(const ChVmState *vm, uint64_t getter, uint64_t thisVal, uint64_t *out) {
    if (__builtin_expect(vm->hasFuelLimit != 0u || (vm->debugFlags & 3u) != 0u || !ch_is_closure(getter), 0)) return 0;
    const uint8_t *const cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + ch_as_ptr(getter), sizeof(hdr));
    if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0u || hdr.extra >= vm->numFuncs, 0)) return 0;
    const ChFuncMeta *const gfm = &vm->funcs[hdr.extra];
    /* The code is LOAD_THIS, GET_PROP, ext, RET. A `this` that is not an object has no result here. */
    return gfm->leafKind == CH_LEAF_THIS_GET_PROP && gfm->pad1 == (uint16_t)vm->padFast &&
           ch_pic_get_prop_own4(cage, thisVal, &gfm->ics[gfm->code[2] >> 16], out);
}

/* Interpreter-only CH_OP_LOAD_ARGUMENTS without rest parameters: builds the `arguments` object
 * with the active realm's cached shape (see JSVM.argumentsShape) in one nursery bump. Slots 0 ..<
 * argc hold the arguments, then `length`, `callee` (the closure, or the shared %ThrowTypeError%
 * accessor when unmapped), and @@iterator. Mapped parameters are bound later by the compiler's
 * __ch_bind_mapped_arg calls, as on the Swift path. Returns 0, with nothing allocated, when Swift
 * must build it: no cached shape yet, too many arguments, an argument that needs a heap double, a
 * full nursery, or gcStress. */
/* Single-bump nursery allocation for rest parameter arrays (`function f(a, ...rest)`). */
static __attribute__((noinline)) int ch_interp_new_rest_array(
    ChVmState *vm, const ChCallFrame *fp, uint32_t restStart, uint64_t *outVal
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (vm->gcStress != 0 || vm->arrayProto == 0u || restStart == 0xFFFFu) return 0;
    const uint32_t argc = fp->argc;
    const uint32_t count = argc > restStart ? (argc - restStart) : 0u;
    const uint32_t cap = count < 4u ? 4u : count;
    const uint64_t *src = fp->argPtr;
    if (count > 0u && src == NULL) return 0;
    uint32_t boxes = 0u;
    for (uint32_t i = 0u; i < count; i++) {
        uint32_t sv;
        if (!ch_try_pack_sv_noalloc(src[restStart + i], &sv)) boxes++;
    }
    const uint32_t arrBytes = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t stBytes = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t totalBytes = arrBytes + stBytes + boxes * 16u;
    const uint32_t base = vm->nurseryPtr;
    if (base + totalBytes > vm->nurseryEnd || base + totalBytes < base) return 0;
    vm->nurseryPtr = base + totalBytes;
    uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = base;
    const uint32_t stOff = base + arrBytes;
    uint32_t boxCursor = stOff + stBytes;
    ChArrayCell ac;
    ac.header.kind = CH_CELL_ARRAY;
    ac.header.flags = 0u;
    ac.header.aux = CH_ELEM_PACKED_SV;
    ac.header.extra = count;
    ac.storage = stOff;
    ac.proto = vm->arrayProto;
    memcpy(cage + arrOff, &ac, sizeof(ac));
    ChSmallValueArrayCell sa;
    sa.header.kind = CH_CELL_SV_ARRAY;
    sa.header.flags = 0u;
    sa.header.aux = 0u;
    sa.header.extra = cap;
    sa.len = count;
    sa.pad = 0u;
    memcpy(cage + stOff, &sa, sizeof(sa));
    uint32_t *slots = (uint32_t *)(cage + stOff + sizeof(ChSmallValueArrayCell));
    for (uint32_t i = 0u; i < count; i++) {
        const uint64_t v = src[restStart + i];
        uint32_t sv;
        if (!ch_try_pack_sv_noalloc(v, &sv)) {
            ChBoxedDoubleCell bd;
            bd.header.kind = CH_CELL_BOXED_DOUBLE;
            bd.header.flags = 0u;
            bd.header.aux = 0u;
            bd.header.extra = 0u;
            bd.value = ch_u64_to_f64(v);
            memcpy(cage + boxCursor, &bd, sizeof(bd));
            sv = boxCursor | CH_STAG_BOXED_DOUBLE;
            boxCursor += 16u;
        }
        slots[i] = sv;
    }
    for (uint32_t i = count; i < cap; i++) slots[i] = CH_SV_EMPTY;
    *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

static __attribute__((noinline)) int ch_interp_new_arguments(ChVmState *vm, const ChCallFrame *fp, uint64_t *outVal) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    const uint32_t argc = fp->argc;
    if (argc > CH_ARGS_FAST_MAX || vm->gcStress != 0 || fp->fnId >= vm->numFuncs) return 0;
    const ChFuncMeta *fm = &vm->funcs[fp->fnId];
    const uint32_t unmapped = (fm->pad0 & CH_FUNC_FLAG_UNMAPPED_ARGS) != 0 ? 1u : 0u;
    const uint32_t shape = vm->argsShapes[unmapped * (CH_ARGS_FAST_MAX + 1u) + argc];
    const uint64_t valuesFn = vm->argsValuesFn;
    if (shape == 0 || !(ch_is_object(valuesFn) || ch_is_closure(valuesFn))) return 0;
    uint32_t calleeSv;
    if (unmapped) {
        if (vm->argsCalleeAccessor == 0) return 0;
        calleeSv = vm->argsCalleeAccessor | CH_STAG_OBJECT;
    } else {
        if (fp->closure == 0) return 0;
        calleeSv = fp->closure | CH_STAG_CLOSURE;
    }
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t svs[CH_ARGS_FAST_MAX + 3u];
    for (uint32_t i = 0; i < argc; i++) {
        if (!ch_try_pack_sv_fast(vm, fp->argPtr[i], &svs[i])) {
            vm->nurseryPtr = savedNursery;
            return 0;
        }
    }
    svs[argc] = (argc << 3) | CH_STAG_SMI;
    svs[argc + 1u] = calleeSv;
    svs[argc + 2u] = (uint32_t)valuesFn | (ch_is_closure(valuesFn) ? CH_STAG_CLOSURE : CH_STAG_OBJECT);
    /* A mapped function also gets room for its parameter mappings (see JSVM.makeArgumentsObject) */
    const uint32_t mapRoom = unmapped ? 0u : (fm->numParams < argc ? fm->numParams : argc);
    const uint32_t cap = argc + 3u + mapRoom < 4u ? 4u : argc + 3u + mapRoom;
    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + cap * 4u + 7u) & ~7u);
    const uint32_t objOff = vm->nurseryPtr;
    if (objOff + objSize > vm->nurseryEnd) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    vm->nurseryPtr = objOff + objSize;
    uint8_t *cage = vm->cageBase;
    ChObjectCell oc = { { CH_CELL_OBJECT, CH_FLAG_ARGUMENTS, (uint16_t)cap, shape }, 0, vm->objectProto };
    memcpy(cage + objOff, &oc, sizeof(oc));
    uint8_t *slots = cage + objOff + sizeof(ChObjectCell);
    memcpy(slots, svs, (size_t)(argc + 3u) * 4u);
    const uint32_t undef = CH_SV_UNDEFINED;
    for (uint32_t i = argc + 3u; i < cap; i++) {
        memcpy(slots + (size_t)i * 4u, &undef, 4);
    }
    *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
    return 1;
}

/* Argument count of an `arguments` object that still has a cached shape of the active realm (no
 * mapped parameters, and no property added, deleted, or redefined since CH_OP_LOAD_ARGUMENTS), or
 * -1. Such an object holds argument i in inline slot i and `length` in inline slot n. Its cap is
 * n + 3, except that the allocators round a cap of 3 up to 4. */
static inline __attribute__((always_inline)) int32_t ch_interp_args_template_count(const ChVmState *vm, ChCellHeader hdr) {
    if (hdr.kind != CH_CELL_OBJECT || (hdr.flags & CH_FLAG_ARGUMENTS) == 0 || hdr.aux < 4u || hdr.extra == 0) return -1;
    const uint32_t perKind = CH_ARGS_FAST_MAX + 1u;
    const uint32_t n = (uint32_t)hdr.aux - 3u;
    if (n < perKind && (hdr.extra == vm->argsShapes[n] || hdr.extra == vm->argsShapes[perKind + n])) return (int32_t)n;
    if (hdr.aux == 4u && (hdr.extra == vm->argsShapes[0] || hdr.extra == vm->argsShapes[perKind])) return 0;
    return -1;
}

/* Interpreter-only `arguments.length` (key == 0) and `arguments[i]` reads on an object that
 * ch_interp_args_template_count accepts. The index slots and `length` are writable data
 * properties with default or builtin attributes, so the shape check also rules out accessors. */
static __attribute__((noinline)) int ch_interp_args_read(const ChVmState *vm, uint64_t obj, int isLength, uint64_t key, uint64_t *out) {
    if (!ch_is_object(obj)) return 0;
    const uint32_t off = ch_as_ptr(obj);
    if (off == 0) return 0;
    const uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    const int32_t n = ch_interp_args_template_count(vm, hdr);
    if (n < 0) return 0;
    uint32_t slot;
    if (isLength) {
        slot = (uint32_t)n;
    } else {
        if (!ch_is_number(key)) return 0;
        const double kd = ch_u64_to_f64(key);
        if (!(kd >= 0.0 && kd < (double)n)) return 0;
        slot = (uint32_t)kd;
        if ((double)slot != kd) return 0;
    }
    uint32_t sv;
    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    *out = ch_unpack_sv(cage, sv);
    return 1;
}

/* CreateListFromArrayLike(list) for the cases that run no user code: undefined or null (no
 * arguments, as Function.prototype.apply allows), a packed array with no holes and no named
 * properties, or an arguments object that ch_interp_args_template_count accepts and whose
 * `length` is unchanged. Writes at most `cap` values to `dst` and their count to `*outN`.
 * Returns 0 (with `dst` possibly partly written) when the Swift path must run. No allocation. */
static int ch_interp_list_elems(const ChVmState *vm, uint64_t list, uint64_t *dst, uint32_t cap, uint32_t *outN) {
    if (list == CH_ETAG_UNDEFINED || list == CH_ETAG_NULL) {
        *outN = 0;
        return 1;
    }
    if (!ch_is_object(list)) return 0;
    const uint8_t *cage = vm->cageBase;
    const uint32_t off = ch_as_ptr(list);
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_ARRAY) {
        ChArrayCell ac;
        memcpy(&ac, cage + off, sizeof(ac));
        const uint32_t n = ac.header.extra;
        if ((ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || n > cap) return 0;
        if (n != 0) {
            if (ac.storage == 0) return 0;
            uint32_t stLen;
            memcpy(&stLen, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
            if (stLen < n) return 0;
            if (ac.header.aux == CH_ELEM_PACKED_SV) {
                for (uint32_t i = 0; i < n; i++) {
                    uint32_t sv;
                    memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, 4);
                    if (sv == CH_SV_EMPTY) return 0;
                    dst[i] = ch_unpack_sv(cage, sv);
                }
            } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
                for (uint32_t i = 0; i < n; i++) {
                    double d;
                    memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell) + (size_t)i * 8u, 8);
                    dst[i] = ch_f64_to_u64(d);
                }
            } else {
                return 0;
            }
        }
        *outN = n;
        return 1;
    }
    const int32_t tn = ch_interp_args_template_count(vm, hdr);
    if (tn < 0 || (uint32_t)tn > cap) return 0;
    const uint32_t n = (uint32_t)tn;
    uint32_t lenSv;
    memcpy(&lenSv, cage + off + sizeof(ChObjectCell) + (size_t)n * 4u, 4);
    if (lenSv != ((n << 3) | CH_STAG_SMI)) return 0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)i * 4u, 4);
        if (sv == CH_SV_EMPTY) return 0;
        dst[i] = ch_unpack_sv(cage, sv);
    }
    *outN = n;
    return 1;
}

/* Interpreter-only: the first of PIC entries 1 to 3 with `shape`, for the set fast paths below when
 * entry 0 has another shape. The scan stops at an empty entry, as ch_pic_set_prop_poly does. The
 * caller applies the same kind, epoch, and prototype checks as for entry 0, so a found entry of
 * another kind or an old epoch goes to the general path. Sites that see more than one shape need
 * this: for example, the first object that a constructor makes keeps some properties in its overflow
 * array (see ch_note_ctor_overflow), so it has other shapes than the objects made after it,
 * and it can fill entry 0. Returns NULL when no entry has the shape. */
static inline __attribute__((always_inline)) const ChPicEntry *ch_interp_set_scan(const ChPic4 *ic, uint32_t shape) {
    for (int i = 1; i < 4; i++) {
        const ChPicEntry *e = &ic->entries[i];
        if (e->shapeId == shape) return e;
        if ((e->kindEpoch & 0xffu) == CH_PIC_EMPTY) return NULL;
    }
    return NULL;
}

/* Interpreter-only PIC write for the two common kinds: an own inline slot and an add-inline-slot
 * transition (object literals and constructors), on entry 0 or, when entry 0 has another shape, on
 * the entry that ch_interp_set_scan finds. It makes no calls and returns 0, with nothing written,
 * whenever the general path is needed: other PIC kinds, frozen or non-extensible objects, values
 * that need a heap double, and stores that need a write barrier.
 * Returns: 1 = stored, 0 = not handled (the caller falls back to ch_pic_set_prop_fast). */
static inline __attribute__((always_inline)) int ch_interp_set_prop_fast(ChVmState *vm, uint8_t *cage, uint64_t objVal, uint64_t val, const ChPic4 *ic) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0, 0)) return 0;
    const ChPicEntry *e0 = &ic->entries[0];
    if (__builtin_expect(e0->shapeId != hdr.extra, 0)) {
        e0 = ch_interp_set_scan(ic, hdr.extra);
        if (e0 == NULL) return 0;
    }
    const uint32_t ke = e0->kindEpoch;
    uint32_t slot = e0->slot;
    uint32_t newShape = hdr.extra;
    if (__builtin_expect((ke & 0xffu) != CH_PIC_OWN_INLINE, 0)) {
        const uint32_t epoch = vm->picEpoch;
        newShape = e0->aux;
        if (ke == ((epoch << 8) | CH_PIC_ADD_INLINE_PROTO)) {
            uint32_t objProto;
            memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
            if (objProto != newShape) return 0;
            newShape = CH_PIC_ADD_PROTO_SHAPE(slot);
            slot = CH_PIC_ADD_PROTO_SLOT(slot);
        } else if (ke != ((epoch << 8) | CH_PIC_ADD_INLINE)) {
            return 0;
        }
        if (slot >= hdr.aux || (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) != 0 ||
            off == vm->globalObj || off == vm->arrayProto) return 0;
    }
    const uint32_t slotByteOff = off + (uint32_t)sizeof(ChObjectCell) + slot * 4u;
    const int ptrNeedsBarrier = (hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN;
    uint32_t sv;
    if (__builtin_expect(!ch_interp_pack_sv_noalloc(val, &sv), 0)) {
        if (val >= CH_FIRST_TAG_BITS) return 0;
        if (newShape == hdr.extra) {
            uint32_t oldSv;
            memcpy(&oldSv, cage + slotByteOff, 4);
            if ((oldSv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) {
                const uint32_t boxOff = oldSv & ~7u;
                ChCellHeader bh;
                memcpy(&bh, cage + boxOff, sizeof(bh));
                if (__builtin_expect((bh.flags & CH_FLAG_BOXED_OWNED) != 0, 1)) {
                    memcpy(cage + boxOff + 8u, &val, 8u);
                    return 1;
                }
            }
        }
        const uint32_t dOff = vm->nurseryPtr;
        if ((ptrNeedsBarrier && dOff < vm->barrierLimit) || vm->gcStress != 0) return 0;
        if (__builtin_expect(dOff + 16u > vm->nurseryEnd, 0)) return 0;
        vm->nurseryPtr = dOff + 16u;
        ChCellHeader dh = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | vm->allocFlags), 0, 0 };
        memcpy(cage + dOff, &dh, sizeof(dh));
        memcpy(cage + dOff + 8u, &val, 8u);
        sv = dOff | CH_STAG_BOXED_DOUBLE;
    } else if (__builtin_expect(ptrNeedsBarrier && ch_sv_is_barrier_ptr(vm->barrierLimit, sv), 0)) {
        return 0;
    }
    memcpy(cage + slotByteOff, &sv, 4);
    if (newShape != hdr.extra) {
        memcpy(cage + off + offsetof(ChCellHeader, extra), &newShape, sizeof(newShape));
    }
    return 1;
}

/* Interpreter-only TypedArray element read for the common case: a fixed-length, attached buffer and
 * an in-bounds index into a Uint8, Uint8Clamped, Int32, or Float64 array. The values match the
 * CH_CELL_TYPED_ARRAY branch of ch_get_elem_fast. Every other case returns 0, so the caller falls back
 * to ch_get_elem_fast (out-of-bounds reads, detached or resizable buffers, other element kinds).
 * `hdr` is the TypedArray cell header, already loaded by the caller. */
static inline __attribute__((always_inline)) int ch_interp_get_typed_elem(const uint8_t *cage, uint32_t off, ChCellHeader hdr, uint32_t idx, uint64_t *outVal) {
    if (__builtin_expect(idx >= hdr.extra, 0)) return 0;
    uint32_t bufOff, byteOffset;
    memcpy(&bufOff, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
    memcpy(&byteOffset, cage + off + offsetof(ChTypedArrayCell, byteOffset), 4);
    if (__builtin_expect(bufOff == 0, 0)) return 0;
    ChCellHeader abHdr;
    memcpy(&abHdr, cage + bufOff, sizeof(abHdr));
    if (__builtin_expect((abHdr.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0, 0)) return 0;
    const uint8_t *data;
    memcpy(&data, cage + bufOff + offsetof(ChArrayBufferCell, data), sizeof(data));
    if (__builtin_expect(data == NULL, 0)) return 0;
    const uint8_t *base = data + byteOffset;
    if (__builtin_expect(hdr.aux == CH_TA_UINT8 || hdr.aux == CH_TA_UINT8_CLAMPED, 1)) {
        *outVal = ch_f64_to_u64_nonan((double)base[idx]);
        return 1;
    }
    if (hdr.aux == CH_TA_FLOAT64) {
        double d;
        memcpy(&d, base + (size_t)idx * 8u, 8);
        *outVal = ch_f64_to_u64(d);
        return 1;
    }
    if (hdr.aux == CH_TA_INT32) {
        int32_t v;
        memcpy(&v, base + (size_t)idx * 4u, 4);
        *outVal = ch_f64_to_u64_nonan((double)v);
        return 1;
    }
    if (hdr.aux == CH_TA_FLOAT32) {
        float f;
        memcpy(&f, base + (size_t)idx * 4u, 4);
        *outVal = ch_f64_to_u64((double)f);
        return 1;
    }
    return 0;
}

/* Interpreter-only TypedArray element write for fixed-length, attached, mutable buffers on common
 * element kinds (Uint8, Uint8Clamped, Int32, Float32, Float64). Mirrors ch_interp_get_typed_elem. */
static inline __attribute__((always_inline)) int ch_interp_set_typed_elem(uint8_t *cage, uint32_t off, ChCellHeader hdr, uint32_t idx, uint64_t val) {
    if (__builtin_expect(!ch_is_number(val) || idx >= hdr.extra, 0)) return 0;
    uint32_t bufOff, byteOffset;
    memcpy(&bufOff, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
    memcpy(&byteOffset, cage + off + offsetof(ChTypedArrayCell, byteOffset), 4);
    if (__builtin_expect(bufOff == 0, 0)) return 0;
    ChCellHeader abHdr;
    memcpy(&abHdr, cage + bufOff, sizeof(abHdr));
    if (__builtin_expect((abHdr.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0 || (abHdr.aux & CH_AB_AUX_IMMUTABLE) != 0, 0)) return 0;
    uint8_t *data;
    memcpy(&data, cage + bufOff + offsetof(ChArrayBufferCell, data), sizeof(data));
    if (__builtin_expect(data == NULL, 0)) return 0;
    uint8_t *base = data + byteOffset;
    const double d = ch_u64_to_f64(val);
    if (hdr.aux == CH_TA_FLOAT64) {
        memcpy(base + (size_t)idx * 8u, &d, 8);
        return 1;
    }
    if (hdr.aux == CH_TA_INT32) {
        int32_t v = ch_f64_to_i32(d);
        memcpy(base + (size_t)idx * 4u, &v, 4);
        return 1;
    }
    if (hdr.aux == CH_TA_UINT8) {
        base[idx] = (uint8_t)ch_f64_to_i32(d);
        return 1;
    }
    if (hdr.aux == CH_TA_FLOAT32) {
        float f = (float)d;
        memcpy(base + (size_t)idx * 4u, &f, 4);
        return 1;
    }
    if (hdr.aux == CH_TA_UINT8_CLAMPED) {
        base[idx] = ch_f64_to_u8_clamped(d);
        return 1;
    }
    return 0;
}

/* Interpreter-only TypedArray `length` for a fixed-length, attached buffer (the value that
 * ch_typed_array_live_len returns in that case). Other cases call ch_typed_array_live_len. */
static inline __attribute__((always_inline)) uint32_t ch_interp_typed_array_len(const uint8_t *cage, uint32_t off, ChCellHeader hdr) {
    uint32_t bufOff;
    memcpy(&bufOff, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
    if (__builtin_expect(bufOff != 0, 1)) {
        uint8_t abFlags;
        memcpy(&abFlags, cage + bufOff + offsetof(ChCellHeader, flags), 1);
        if (__builtin_expect((abFlags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) == 0, 1)) return hdr.extra;
    }
    return ch_typed_array_live_len(cage, off);
}

/* Interpreter-only `length` of an Array or TypedArray, the two cases that the GET_LENGTH handler
 * reads inline. Returns 0 for every other value (the caller runs the canonical GET_LENGTH). */
static inline __attribute__((always_inline)) int ch_interp_fast_length(const uint8_t *cage, uint64_t obj, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_object(obj), 0)) return 0;
    const uint32_t off = ch_as_ptr(obj);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind == CH_CELL_ARRAY, 1)) {
        *outVal = ch_f64_to_u64_nonan((double)hdr.extra);
        return 1;
    }
    if (hdr.kind == CH_CELL_TYPED_ARRAY && (hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0) {
        uint32_t bufOff;
        memcpy(&bufOff, cage + off + offsetof(ChTypedArrayCell, buffer), 4);
        if (__builtin_expect(bufOff != 0, 1)) {
            uint8_t abFlags;
            memcpy(&abFlags, cage + bufOff + offsetof(ChCellHeader, flags), 1);
            if (__builtin_expect((abFlags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) == 0, 1)) {
                *outVal = ch_f64_to_u64_nonan((double)hdr.extra);
                return 1;
            }
        }
        return 0;
    }
    return 0;
}

/* Interpreter-only indexed read for plain Arrays (both PACKED_SV and PACKED_DOUBLE) and
 * TypedArrays when the index is already validated as a uint32_t in [0, 2147483647).
 * Returns 1 = hit (*outVal set), 0 = not handled here (the caller falls back to ch_get_elem_fast). */
static inline __attribute__((always_inline)) int ch_interp_get_elem_array_idx(const uint8_t *cage, uint64_t objVal, uint32_t idx, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_ARRAY, 0)) {
        if (hdr.kind == CH_CELL_TYPED_ARRAY) return ch_interp_get_typed_elem(cage, off, hdr, idx, outVal);
        return 0;
    }
    if (__builtin_expect(idx >= hdr.extra, 0)) return 0;
    uint32_t stOff;
    memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
    if (__builtin_expect(stOff == 0, 0)) return 0;
    if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
        uint32_t dlen;
        memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
        if (__builtin_expect(idx >= dlen, 0)) return 0;
        double d;
        memcpy(&d, cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, 8);
        *outVal = ch_f64_to_u64(d);
        return 1;
    }
    uint32_t slen;
    memcpy(&slen, cage + stOff + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(idx >= slen, 0)) return 0;
    uint32_t sv;
    memcpy(&sv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
    if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {
        *outVal = ch_f64_to_u64_nonan((double)((int32_t)sv >> 3));
        return 1;
    }
    if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return 0;
    *outVal = ch_unpack_sv_hot(cage, sv);
    return 1;
}

static inline __attribute__((always_inline)) int ch_get_elem_sv_array_fast(const uint8_t *cage, uint64_t objVal, uint64_t keyVal, uint64_t *outVal) {
    if (__builtin_expect(!ch_is_number(keyVal), 0)) return 0;
    uint32_t idx;
    if (__builtin_expect(!ch_interp_array_index(ch_u64_to_f64(keyVal), &idx), 0)) return 0;
    return ch_interp_get_elem_array_idx(cage, objVal, idx, outVal);
}

/* Interpreter-only indexed write for plain Arrays (PACKED_DOUBLE and no-alloc PACKED_SV without
 * write barriers or double-promotion). Uses ARM64 vcvtd_u64_f64 for index validation and falls
 * back to ch_set_elem_fast for TypedArrays, non-SMI double boxing/promotion, holes, or ByVal keys. */
static inline __attribute__((always_inline)) int ch_interp_set_elem_array_fast(uint8_t *cage, uint32_t barrierLimit, uint64_t objVal, uint64_t keyVal, uint64_t val) {
    if (__builtin_expect(!ch_is_number(keyVal), 0)) return 0;
    uint32_t idx;
    if (__builtin_expect(!ch_interp_array_index(ch_u64_to_f64(keyVal), &idx), 0)) return 0;
    if (__builtin_expect(!ch_is_object(objVal), 0)) return 0;
    uint32_t off = ch_as_ptr(objVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind != CH_CELL_ARRAY, 0)) {
        if (hdr.kind == CH_CELL_TYPED_ARRAY) return ch_interp_set_typed_elem(cage, off, hdr, idx, val);
        return 0;
    }
    if (__builtin_expect((hdr.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) != 0 || idx >= hdr.extra, 0)) return 0;
    uint32_t stOff;
    memcpy(&stOff, cage + off + offsetof(ChArrayCell, storage), 4);
    if (__builtin_expect(stOff == 0, 0)) return 0;
    if (hdr.aux == CH_ELEM_PACKED_DOUBLE) {
        if (__builtin_expect(!ch_is_number(val), 0)) return 0;
        uint32_t dlen;
        memcpy(&dlen, cage + stOff + offsetof(ChDoubleArrayCell, len), 4);
        if (__builtin_expect(idx >= dlen, 0)) return 0;
        double d = ch_u64_to_f64(val);
        memcpy(cage + stOff + sizeof(ChDoubleArrayCell) + (size_t)idx * 8u, &d, 8);
        return 1;
    }
    ChSmallValueArrayCell sc;
    memcpy(&sc, cage + stOff, sizeof(sc));
    if (__builtin_expect(idx >= sc.len, 0)) return 0;
    uint32_t curSv;
    memcpy(&curSv, cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4);
    if (__builtin_expect(curSv == CH_SV_EMPTY, 0)) return 0;
    uint32_t sv;
    if (__builtin_expect(!ch_interp_pack_sv_noalloc(val, &sv), 0)) return 0;
    if (__builtin_expect((sc.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(barrierLimit, sv), 0)) return 0;
    memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, &sv, 4);
    return 1;
}

/* The number of UTF-16 code units of `byteLen` WTF-8 bytes that start and end at a character. */
static uint32_t ch_wtf8_utf16_len(const uint8_t *bytes, uint32_t byteLen) {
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
    return byteLen - cont + four;
}

uint32_t ch_string_utf16_len(uint8_t *cage, uint32_t strOff) {
    ChCellHeader hdr;
    memcpy(&hdr, cage + strOff, sizeof(hdr));
    uint32_t byteLen = hdr.extra;
    if (byteLen == 0 || (hdr.flags & CH_FLAG_ASCII)) {
        return byteLen;
    }
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        uint32_t cached = 0;
        memcpy(&cached, cage + strOff + offsetof(ChStringInlineCell, pad), sizeof(cached));
        if (cached != 0) return cached;
        uint32_t utf16Len = ch_wtf8_utf16_len(cage + strOff + sizeof(ChStringInlineCell), byteLen);
        memcpy(cage + strOff + offsetof(ChStringInlineCell, pad), &utf16Len, sizeof(utf16Len));
        return utf16Len;
    }
    if (hdr.kind != CH_CELL_STRING_EXT) return 0;
    ChStringExternalCell ext;
    memcpy(&ext, cage + strOff, sizeof(ext));
    if (!ext.ptr) return 0;
    if ((hdr.flags & CH_FLAG_HOST_ARENA) != 0 && ext.arenaId == CH_STRING_ARENA_APPEND) {
        /* A view of an append buffer: the header of the buffer keeps the length of one prefix.
         * The bytes below `used` never change and a view ends at a character, so the length of
         * a longer view is the length of that prefix plus the length of the bytes after it. */
        // @ref LLP 0002#string-append-buffers -- the UTF-16 length of a view is in the buffer header, not in the cell
        uint8_t *hdrPtr = (uint8_t *)(uintptr_t)ext.ptr - sizeof(ChAppendBufHeader);
        ChAppendBufHeader bh;
        memcpy(&bh, hdrPtr, sizeof(bh));
        if (bh.utf16Bytes != byteLen) {
            if (bh.utf16Bytes < byteLen) {
                bh.utf16Len += ch_wtf8_utf16_len(ext.ptr + bh.utf16Bytes, byteLen - bh.utf16Bytes);
            } else {
                bh.utf16Len = ch_wtf8_utf16_len(ext.ptr, byteLen);
            }
            bh.utf16Bytes = byteLen;
            memcpy(hdrPtr + offsetof(ChAppendBufHeader, utf16Bytes), &bh.utf16Bytes, sizeof(uint32_t) * 2u);
        }
        return bh.utf16Len;
    }
    return ch_wtf8_utf16_len(ext.ptr, byteLen);
}

#define OP_OF(w)   ((uint8_t)((w) & 0xffu))
#define A_OF(w)    ((uint8_t)(((w) >> 8) & 0xffu))
#define B_OF(w)    ((uint8_t)(((w) >> 16) & 0xffu))
#define C_OF(w)    ((uint8_t)(((w) >> 24) & 0xffu))
/* The word `w` of a slow path is an update that keeps the old value. The B and C fields of a fused
 * word can hold a jump offset, and the compiler sets CH_UPDATE_KEEP_OLD only in words that the fusion
 * pass leaves alone. */
#define CH_KEEPS_OLD(w) \
    ((OP_OF(w) == CH_OP_INC_REG || OP_OF(w) == CH_OP_DEC_REG) && C_OF(w) == CH_UPDATE_KEEP_OLD)
#define BX_OF(w)   ((uint16_t)((w) >> 16))
#define SBX_OF(w)  ((int16_t)((uint16_t)((w) >> 16)))

/* Interpreter-only fused opcodes (superinstructions). chamois_interp_fuse writes them into the
 * interpreter's private code copy at load time. Each one replaces only the opcode byte of the first
 * instruction of an adjacent pair: the operand fields and the second instruction stay canonical, so
 * jumps into the second instruction still work, and a fused handler can fall back to the canonical
 * handler of its first instruction at any time. Canonical bytecode and AOT input never contain them.
 * Exceptions: an INC_REG fused with the JMP after it also stores the JMP's offset in its B and C
 * fields, so the handler finds the jump target without loading the JMP. An INC_REG or DEC_REG that uses
 * these fields itself (CH_UPDATE_KEEP_OLD) stays canonical. A LEAVE_TRY has no operands, so
 * CH_XOP_FOR_OF_NEXT has its own, and it can change the JMP after it to go directly to its last target. */
enum {
    /* Compare (LT ... STRICT_NEQ, in canonical order) + JMP_FALSE on the compare's result register. */
    CH_XOP_LT_JF = CH_OP_COUNT,
    CH_XOP_LE_JF,
    CH_XOP_GT_JF,
    CH_XOP_GE_JF,
    CH_XOP_EQ_JF,
    CH_XOP_NEQ_JF,
    CH_XOP_STRICT_EQ_JF,
    CH_XOP_STRICT_NEQ_JF,
    /* The same compares + JMP_TRUE. */
    CH_XOP_LT_JT,
    CH_XOP_LE_JT,
    CH_XOP_GT_JT,
    CH_XOP_GE_JT,
    CH_XOP_EQ_JT,
    CH_XOP_NEQ_JT,
    CH_XOP_STRICT_EQ_JT,
    CH_XOP_STRICT_NEQ_JT,
    /* INC_REG + JMP (the `i++` update and back edge of a counted loop). The compiler does not emit
     * DEC_REG directly before JMP (`i--` goes through MOVEs), so there is no DEC_REG + JMP opcode.
     * SBX_OF of the INC_REG word is the JMP's offset (see above). */
    CH_XOP_INC_JMP,
    /* GET_PROP + GET_PROP. */
    CH_XOP_GET_PROP2,
    /* ADD / SUB / MUL + MOVE of the result to another register. */
    CH_XOP_ADD_MOVE,
    CH_XOP_SUB_MOVE,
    CH_XOP_MUL_MOVE,
    /* LOAD_INT k + binary op whose right operand is k (`n - 1`, `i & 255`, `x << 3`). */
    CH_XOP_KI_ADD,
    CH_XOP_KI_SUB,
    CH_XOP_KI_MUL,
    CH_XOP_KI_BIT_AND,
    CH_XOP_KI_BIT_OR,
    CH_XOP_KI_BIT_XOR,
    CH_XOP_KI_SHL,
    CH_XOP_KI_SHR,
    CH_XOP_KI_USHR,
    /* LOAD_CONST k + the same arithmetic and bitwise ops (no shifts). */
    CH_XOP_KC_ADD,
    CH_XOP_KC_SUB,
    CH_XOP_KC_MUL,
    CH_XOP_KC_BIT_AND,
    CH_XOP_KC_BIT_OR,
    CH_XOP_KC_BIT_XOR,
    /* LOAD_INT k + compare against k + JMP_FALSE on the compare's result (three instructions). */
    CH_XOP_KI_LT_JF,
    CH_XOP_KI_LE_JF,
    CH_XOP_KI_GT_JF,
    CH_XOP_KI_GE_JF,
    CH_XOP_KI_EQ_JF,
    CH_XOP_KI_NEQ_JF,
    CH_XOP_KI_STRICT_EQ_JF,
    CH_XOP_KI_STRICT_NEQ_JF,
    /* LOAD_CONST k + compare against k + JMP_FALSE (loop bounds above the int16 range). */
    CH_XOP_KC_LT_JF,
    CH_XOP_KC_LE_JF,
    CH_XOP_KC_GT_JF,
    CH_XOP_KC_GE_JF,
    CH_XOP_KC_EQ_JF,
    CH_XOP_KC_NEQ_JF,
    CH_XOP_KC_STRICT_EQ_JF,
    CH_XOP_KC_STRICT_NEQ_JF,
    /* INC_REG + JMP back to a loop header, with the header's bound check done in the same handler
     * (one dispatch per iteration instead of two or three). The header is a fused compare + JMP_FALSE
     * that chamois_interp_fuse already wrote at the jump target:
     *   KI:  LOAD_INT t, k; LT/LE c, i, t; JMP_FALSE c          (`i < 100`)
     *   KC:  LOAD_CONST t, k; LT/LE c, i, t; JMP_FALSE c        (`i < 100000`)
     *   R:   LT/LE c, i, n; JMP_FALSE c                         (`i < n`)
     *   LEN: GET_LENGTH t, a; LT/LE c, i, t; JMP_FALSE c        (`i < a.length`) */
    CH_XOP_INC_LOOP_KI_LT,
    CH_XOP_INC_LOOP_KI_LE,
    CH_XOP_INC_LOOP_KC_LT,
    CH_XOP_INC_LOOP_KC_LE,
    CH_XOP_INC_LOOP_R_LT,
    CH_XOP_INC_LOOP_R_LE,
    CH_XOP_INC_LOOP_LEN_LT,
    CH_XOP_INC_LOOP_LEN_LE,
    CH_XOP_INC_LOOP_UPVAL_LT,
    CH_XOP_INC_LOOP_UPVAL_LE,
    /* Store items: LOAD_INT k / MOVE / LOAD_IMM / LOAD_STR into a register t + SET_PROP that stores
     * t into another register's object (`o.count = 0`, `o.x = y`, object literal properties). Each
     * handler also runs the store items that directly follow it on the same object (see
     * L_x_ki_set_prop). The four opcodes are contiguous, in this order. */
    CH_XOP_KI_SET_PROP,
    CH_XOP_MV_SET_PROP,
    CH_XOP_IMM_SET_PROP,
    CH_XOP_STR_SET_PROP,
    /* Type tests (`typeof v === "function"`): TYPEOF t, v; LOAD_STR k, s; STRICT_EQ or STRICT_NEQ
     * c, t, k (operands in either order), and for the _JMP form a JMP_FALSE or JMP_TRUE on c. */
    CH_XOP_TYPEOF_IS,
    CH_XOP_TYPEOF_IS_JMP,
    /* NEW_CLOSURE a + the SET_CL_UPVAL a, ... instructions that directly follow it. */
    CH_XOP_NEW_CLOSURE_UPVALS,
    /* An iterator step as the compiler emits it (see L_x_iter_step), at its CALL:
     *   CALL s, c, 2; GET_PROP d, s, "done"; then
     *   JMP_TRUE d; GET_PROP e, s, "value"                       (ITER_STEP: for-of)
     *   JMP_TRUE d; LOAD_IMM y, k; GET_PROP e, s, "value"        (ITER_STEP_IMM: assignment destructuring)
     *   NOT x, d; JMP_FALSE x; LOAD_IMM y, k; GET_PROP e, s, "value"  (ITER_STEP_NOT: declarations) */
    CH_XOP_ITER_STEP,
    CH_XOP_ITER_STEP_IMM,
    CH_XOP_ITER_STEP_NOT,
    /* The MOVEs into the argument registers right before such a fused CALL, at the first MOVE:
     *   MOVE c, h; MOVE c+1, it; MOVE c+2, nx    (ITER_MOVE3)
     *   MOVE c+1, it; MOVE c+2, nx               (ITER_MOVE2) */
    CH_XOP_ITER_MOVE3,
    CH_XOP_ITER_MOVE2,
    /* LEAVE_TRY + JMP (the end of the body of a for-of loop, and of a `try` block). The JMP keeps its
     * canonical opcode. */
    CH_XOP_LEAVE_TRY_JMP,
    /* The same two instructions when the JMP goes to the step of a for-of loop (at L):
     *   L: MOVE c, h; MOVE c+1, it; MOVE c+2, nx; CALL s, c, 2; GET_PROP d, s, "done"; JMP_TRUE d, exit;
     *      GET_PROP s+1, s, "value"; ENTER_TRY; [MOVE x, s+1]
     * The handler does the step when `s` has a CH_FOR_OF_* value, and goes to the first instruction of the
     * body. The handler of the `try` stays. The word has it in A, s+1 in B, and x (or s+1) in C. */
    CH_XOP_FOR_OF_NEXT,
    /* The start of such a loop, up to its first step:
     *   CALL it, b, 1; GET_PROP nx, it, "next"; GET_GLOBAL h; [LOAD_IMM y, undefined]; L: ...
     * When regs[b] is __ch_get_iter and regs[b+1] is a plain array, the handler does all of it, and the first
     * step (ch_interp_for_of_start). Otherwise the canonical CALL runs. */
    CH_XOP_FOR_OF_START,
    /* LOAD_INT k; STRICT_EQ c, x, k; JMP_TRUE c (a `switch` case on an integer). */
    CH_XOP_KI_STRICT_EQ_JT,
    /* GET_UPVAL a, i + LOAD_CELL b, a (a read of a captured variable that some code assigns), and
     * GET_UPVAL a, i + STORE_CELL a, v (a write to one). */
    CH_XOP_UPVAL_LOAD_CELL,
    CH_XOP_UPVAL_STORE_CELL,
    /* GET_UPVAL [a, i] (+ LOAD_CELL [b, a]) + STRICT_EQ/STRICT_NEQ + JMP_TRUE/JMP_FALSE (switch
     * cases and equality checks against module-level constants / symbols / sentinels). */
    CH_XOP_UPVAL_STRICT_JMP,
    CH_XOP_UPVAL_CELL_STRICT_JMP,
    /* GET_UPVAL k, i + GET_ELEM d, o, k and GET_UPVAL k, i + SET_ELEM o, k, v (reads and writes of private fields).
     * A key that is not a symbol takes the canonical handlers. */
    CH_XOP_UPVAL_GET_ELEM,
    CH_XOP_UPVAL_SET_ELEM,
    /* The run of LOAD_IMM undefined that starts a function (its hoisted `var`s), when the run has
     * at least 2 instructions and no jump goes to pc 0. B = the run length, C = the lowest register
     * in the run (see L_x_undef_prologue). */
    CH_XOP_UNDEF_PROLOGUE,
    /* LOAD_IMM t, k; STRICT_EQ or STRICT_NEQ c, x, t (or c, t, x); JMP_FALSE or JMP_TRUE c
     * (`x !== null`, `null === x`). */
    CH_XOP_IMM_STRICT_JMP,
    /* LOAD_IMM t, 0/1 (undefined/null); EQ or NEQ c, x, t (or c, t, x); JMP_FALSE or JMP_TRUE c
     * (`x == null`, `x != null`, `x == undefined`, `x != undefined`). */
    CH_XOP_IMM_NULLISH_JMP,
    /* LOAD_IMM or MOVE + RET (`return null`, `return x`). */
    CH_XOP_IMM_RET,
    CH_XOP_MOVE_RET,
    /* MOVE + MOVE, MOVE + CALL, and MOVE + CALL_METHOD: the argument MOVEs before a call. The
     * second instruction keeps its canonical opcode (see chamois_interp_fuse). */
    CH_XOP_MOVE2,
    CH_XOP_MOVE_CALL,
    CH_XOP_MOVE_CALL_METHOD,
    /* Array items: LOAD_INT / LOAD_CONST / MOVE / LOAD_IMM / LOAD_STR into a register t +
     * ARRAY_PUSH that appends t to the array in another register (array literal elements). The
     * ARRAY_PUSH keeps its canonical opcode. See L_array_push. The five opcodes are contiguous, in
     * this order. */
    CH_XOP_KI_ARRAY_PUSH,
    CH_XOP_KC_ARRAY_PUSH,
    CH_XOP_MV_ARRAY_PUSH,
    CH_XOP_IMM_ARRAY_PUSH,
    CH_XOP_STR_ARRAY_PUSH,
    /* Array element superinstructions:
     *   KI_GET_ELEM:      LOAD_INT k, imm (>= 0); GET_ELEM dst, arr, k
     *   INC_GET_ELEM:     INC_REG i; GET_ELEM dst, arr, i                 (`arr[++i]`)
     *   POSTINC_GET_ELEM: MOVE tmp, i; INC_REG i; GET_ELEM dst, arr, tmp  (`arr[i++]`) */
    CH_XOP_KI_GET_ELEM,
    CH_XOP_INC_GET_ELEM,
    CH_XOP_POSTINC_GET_ELEM,
    /* Decrement-and-compare loop header (`while (--n >= 0)` / `while (--n > 0)`):
     *   DEC_REG r; LOAD_INT k, imm; GE/GT c, r, k; JMP_FALSE c, exitOff */
    CH_XOP_DEC_KI_GE_JF,
    CH_XOP_DEC_KI_GT_JF,
    /* Backward JMP targeting a CH_XOP_DEC_KI_GE_JF / _GT_JF loop header. */
    CH_XOP_JMP_DEC_LOOP_GE,
    CH_XOP_JMP_DEC_LOOP_GT,
    /* LOAD_THIS (sloppy/strict) fused with immediate property/method access on the same register. */
    CH_XOP_THIS_GET_PROP,
    CH_XOP_THIS_SET_PROP,
    CH_XOP_THIS_CALL_METHOD,
    /* Adaptive runtime-quickened megamorphic property and method sites (written only in warm code):
     *   GET_PROP_MEGA:    saturated (>4 shapes) GET_PROP probing vm->megaGetCache directly.
     *   CALL_METHOD_MEGA: saturated (>4 shapes) CALL_METHOD probing vm->megaGetCache directly. */
    CH_XOP_GET_PROP_MEGA,
    CH_XOP_CALL_METHOD_MEGA,
    /* Adaptive runtime-quickened JSI HostFunction method site (written only in warm code):
     * probes the 4-entry PIC once and invokes vm->jsiHostCallFast without bouncing through
     * ch_tc_call_method -> ch_tc_call_method_slow. */
    CH_XOP_CALL_METHOD_JSI,
    /* Adaptive runtime-quickened native builtin method site (written only in warm code):
     * probes the 4-entry PIC once (array/object/string/native-fn receivers) and dispatches
     * directly to C builtin fast paths without bouncing through ch_tc_call_method_slow.
     * _DEAD caches static dead-destination proof for RegExp.exec / String.replace so hot calls
     * never re-scan following bytecode with ch_interp_reg_dead_soon. */
    CH_XOP_CALL_METHOD_BUILTIN,
    CH_XOP_CALL_METHOD_BUILTIN_DEAD,
    /* Adaptive runtime-quickened Promise.resolve(v) site: spill-free inline fast path. */
    CH_XOP_CALL_METHOD_PROMISE_RESOLVE,
    /* Adaptive runtime-quickened Map.prototype.get / Map.prototype.set and
     * WeakMap.prototype.get / has / set sites (warm code only):
     * spill-free inline table probe / update / in-capacity append with zero C ABI calls. */
    CH_XOP_CALL_METHOD_MAP_GET,
    CH_XOP_CALL_METHOD_MAP_SET,
    CH_XOP_CALL_METHOD_WEAKMAP_GET,
    CH_XOP_CALL_METHOD_WEAKMAP_HAS,
    CH_XOP_CALL_METHOD_WEAKMAP_SET,
    /* Adaptive runtime-quickened static closure method site (written only in warm code):
     * probes CH_PIC_FN_OWN_INLINE on a closure/native-fn receiver and pushes the closure frame
     * directly without bouncing through ch_tc_call_method_slow -> ch_tc_do_call_cold_impl. */
    CH_XOP_CALL_METHOD_STATIC,
    /* Adaptive runtime-quickened direct leaf prototype method site (CH_OP_CALL_METHOD ->
     * CH_XOP_CALL_METHOD_LEAF / CH_XOP_CALL_METHOD_LEAF_PROP): resolves CH_PIC_PROTO_LEAF_* inline. */
    CH_XOP_CALL_METHOD_LEAF,
    CH_XOP_CALL_METHOD_LEAF_PROP,
    /* Adaptive runtime-quickened 2..4-way polymorphic prototype method site (CH_OP_CALL_METHOD ->
     * CH_XOP_CALL_METHOD_POLY): probes all 4 CH_PIC_PROTO_METHOD entries inline without bouncing
     * through ch_tc_call_method -> ch_tc_call_method_general. */
    CH_XOP_CALL_METHOD_POLY,
    /* Adaptive runtime-quickened direct C builtin call site (CH_OP_CALL -> CH_XOP_CALL_BUILTIN):
     * dispatches pure C builtins and super() construct helpers directly without bouncing through
     * ch_tc_call -> ch_tc_call_slow -> ch_interp_call_native. */
    CH_XOP_CALL_BUILTIN,
    /* Adaptive runtime-quickened async helper call site (__ch_async_promise / __ch_async_resolve /
     * __ch_await_then): spill-free inline fast path without penalizing general C builtin calls. */
    CH_XOP_CALL_ASYNC,
    /* Adaptive runtime-quickened ByVal string-keyed object element read/write sites
     * (CH_OP_GET_ELEM / CH_OP_SET_ELEM -> ByVal fast path without numeric array miss). */
    CH_XOP_GET_ELEM_BYVAL,
    /* GET_ELEM of a typed array, of a string, and with a symbol or private name as the key (tail-call
     * interpreter only). */
    CH_XOP_GET_ELEM_TYPED,
    CH_XOP_GET_ELEM_STR,
    CH_XOP_GET_ELEM_SYMBOL,
    CH_XOP_SET_ELEM_BYVAL,
    CH_XOP_SET_ELEM_SYMBOL,
    /* Adaptive runtime-quickened primitive/function/prototype GET_PROP site
     * (CH_OP_GET_PROP -> ch_interp_get_prim_method directly for Object.assign, fn.apply, etc.). */
    CH_XOP_GET_PROP_PRIM,
    /* Adaptive runtime-quickened prototype / own-overflow / proto-absent GET_PROP site
     * (CH_OP_GET_PROP -> inline 4-entry probe without calling ch_pic_get_prop_poly). */
    CH_XOP_GET_PROP_PROTO,
    /* Adaptive runtime-quickened C builtin CALL_THIS site
     * (CH_OP_CALL_THIS -> direct C builtin / call / apply / bound / array-iter dispatch). */
    CH_XOP_CALL_THIS_BUILTIN,
    /* Non-escaping lazy `arguments` superinstructions (unmapped or 0-param functions without try):
     *   LOAD_LAZY_ARGS:       stores CH_ETAG_EMPTY instead of allocating an arguments object.
     *   GET_LENGTH_ARGS:      reads fp->argc directly.
     *   GET_ELEM_ARGS:        reads fp->argPtr[idx] directly (materializes on OOB/non-index).
     *   CALL_APPLY_LAZY_ARGS: forwards fp->argPtr/fp->argc directly through Function.prototype.apply
     *                         (materializes real arguments into arg2 on any slow fallback). */
    CH_XOP_LOAD_LAZY_ARGS,
    CH_XOP_GET_LENGTH_ARGS,
    CH_XOP_GET_ELEM_ARGS,
    CH_XOP_CALL_APPLY_LAZY_ARGS,
    /* Inner-loop arithmetic / array / bitwise / object-literal superinstructions:
     *   INC_GET_ELEM_ADD:         INC_REG i; GET_ELEM t, a, i; ADD d, x, t
     *   GET_ELEM_ADD:             GET_ELEM t, a, i; ADD d, x, t
     *   GET_ELEM_KI_AND:          GET_ELEM t, a, i; LOAD_INT k; BIT_AND d, t, k
     *   POSTINC_GET_ELEM_KI_SHR:  MOVE t, i; INC_REG i; GET_ELEM v, a, t; LOAD_INT k; SHR d, v, k
     *   KI_AND_SHL:               LOAD_INT k1; BIT_AND t, x, k1; LOAD_INT k2; SHL d, t, k2
     *   KI_SHR_ADD:               LOAD_INT k; SHR t, x, k; ADD d, y, t
     *   KC_AND_SET_ELEM:          LOAD_CONST k; BIT_AND v, x, k; SET_ELEM a, i, v
     *   MUL_ADD:                  MUL t, a, b; ADD d, x, t (strict IEEE-754 non-fused)
     *   SET_ELEM_MOVE:            SET_ELEM a, i, v; MOVE d, v
     *   NEW_OBJECT_PROPS:         NEW_OBJECT o, cap (C=count); count * SET_PROP o, vr_k */
    CH_XOP_INC_GET_ELEM_ADD,
    CH_XOP_GET_ELEM_ADD,
    CH_XOP_GET_ELEM_KI_AND,
    CH_XOP_POSTINC_GET_ELEM_KI_SHR,
    CH_XOP_KI_AND_SHL,
    CH_XOP_KI_SHR_ADD,
    CH_XOP_KC_AND_SET_ELEM,
    CH_XOP_MUL_ADD,
    CH_XOP_MUL_ADD_MUL,
    CH_XOP_MUL2_ADD,
    CH_XOP_SET_ELEM_MOVE,
    CH_XOP_MOVE_GET_ELEM,
    CH_XOP_POSTINC,
    CH_XOP_GET_PROP_NULLISH_JMP,
    CH_XOP_NEW_OBJECT_PROPS,
    /* 3-way string concat (`ADD t1, a, b; LOAD_STR rC, s; ADD dst, t1, rC`) when t1 is dead:
     * invokes ch_concat_str3_fast directly to avoid allocating a dead intermediate string. */
    CH_XOP_ADD_STR3,
    /* Fused property read(s) + numeric arithmetic (`a.x op b.x`, `a.x * s`). */
    CH_XOP_GET_PROP2_ADD,
    CH_XOP_GET_PROP2_SUB,
    CH_XOP_GET_PROP2_MUL,
    CH_XOP_GET_PROP_MUL,
    /* The parts of a step function (LLP 0007#resumable-functions) that each step runs.
     *   STEP_RESUME: GET_UPVAL t, i; LOAD_CELL t, t; SWITCH_INT t (the start). The handler also runs the
     *     instructions that restore registers after the jump.
     *   STEP_SAVE: at least two GET_UPVAL + STORE_CELL pairs with LOAD_INT and LOAD_IMM between them, then RET.
     *   STEP_RESULT: the NEW_OBJECT_PROPS of { value, done } when only a RET reads the object, directly or
     *     after a JMP to such a run of pairs. In a frame with CH_GEN_FRAME_VALUE it makes no object. */
    CH_XOP_STEP_RESUME,
    CH_XOP_STEP_SAVE,
    CH_XOP_STEP_RESULT,
    /* Word 0 of a function that has not run yet (see chamois_interp_fuse_on_entry). */
    CH_XOP_FUSE_ENTRY,
    CH_XOP_COUNT
};

/* Interpreter-private leaf kinds (beyond DispatchABI.h CH_LEAF_* 0..18, < CH_LEAF_CTOR_SET_PROPS=32):
 *   19: return (this.p & G1) != 0 || (this.p == G2);
 *   20: return arg0 ===/!== imm (undefined / null / false / true)
 *   21: return arg0 ===/!== arg1
 *   22: arg0.p = arg1; return undefined
 *   23: return typeof arg0
 *   24: return new G(arg0, arg1) (when G is a 2-prop CH_LEAF_CTOR_SET_PROPS)
 *   25: return this.p.m() (1-hop zero-arg delegating container method)
 *   26: return this.p.m(arg0) (1-hop 1-arg delegating container method)
 * Constructor-only kinds (>= 32, never dispatched by normal CALL / CALL_METHOD leaf paths):
 *   33: forwarding `function() { [return] this.<init>.apply(this, arguments); }` wrapper
 *   34: void initializer safe for direct 1-frame dispatch from CH_LEAF_CTOR_APPLY_INIT
 * Callback-only kind (normal calls ignore it, like the kinds of constructors):
 *   35: pure functions, which C builtins call without a frame (see PureFunctions.h) */
#define CH_LEAF_THIS_MASK_OR_EQ     19u
#define CH_LEAF_ARG0_STRICT_EQ_IMM  20u
#define CH_LEAF_ARGS_STRICT_EQ      21u
#define CH_LEAF_ARG0_SET_PROP_ARG1  22u
#define CH_LEAF_ARG0_TYPEOF         23u
#define CH_LEAF_NEW_GLOBAL_CTOR_2   24u
#define CH_LEAF_THIS_DELEGATE_0     25u
#define CH_LEAF_THIS_DELEGATE_1     26u
#define CH_LEAF_CTOR_APPLY_INIT     33u
#define CH_LEAF_CTOR_INIT_VOID      34u
#define CH_LEAF_PURE                35u

/* Pure static straight-line lookahead checking whether `regs[dst]` is guaranteed
 * to be overwritten before any read (safe to cache once at quicken time; caller
 * still checks `vm->debugFlags == 0 && fp->tryDepth == 0` at runtime). */
static inline int ch_interp_reg_dead_soon_static(
    const uint32_t *codeStart,
    const uint32_t *p,
    const uint32_t *end,
    uint8_t dst
) {
    for (int step = 0; step < 8 && p < end; step++) {
        const uint32_t nw = *p;
        const uint8_t nop = (uint8_t)(nw & 0xffu);
        const uint8_t na = A_OF(nw);
        const uint8_t nb = B_OF(nw);
        const uint8_t nc = C_OF(nw);
        switch (nop) {
        case CH_OP_LOAD_INT:
        case CH_OP_LOAD_CONST:
        case CH_OP_LOAD_IMM:
        case CH_OP_LOAD_STR:
        case CH_OP_GET_UPVAL:
        case CH_XOP_UPVAL_GET_ELEM:
        case CH_XOP_UPVAL_SET_ELEM:
        case CH_OP_NEW_OBJECT:
        case CH_OP_NEW_ARRAY:
        case CH_OP_NEW_CLOSURE:
        case CH_OP_NEW_OBJ_BUF:
        case CH_OP_NEW_ARR_BUF:
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_SET_PROP:
            if (na == dst || nb == dst) return 0;
            p += 2u;
            break;
        case CH_OP_ADD:
        case CH_OP_SUB:
        case CH_OP_MUL:
        case CH_OP_DIV:
            if (nb == dst || nc == dst) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_NEG:
            if (nb == dst) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_GET_GLOBAL:
            if (na == dst) return 1;
            p += 2u;
            break;
        case CH_XOP_UPVAL_LOAD_CELL: {
            if (na == dst) return 1;
            if (p + 1u < end && A_OF(p[1]) == dst) return 1;
            p += 2u;
            break;
        }
        case CH_OP_MOVE:
        case CH_XOP_MOVE2:
        case CH_XOP_MOVE_CALL:
        case CH_XOP_MOVE_CALL_METHOD:
        case CH_OP_GET_LENGTH:
        case CH_XOP_GET_LENGTH_ARGS:
        case CH_OP_LOAD_CELL:
            if (nb == dst) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_GET_PROP:
        case CH_XOP_GET_PROP_MEGA:
        case CH_XOP_GET_PROP_PRIM:
        case CH_XOP_GET_PROP_PROTO:
            if (nb == dst) return 0;
            if (na == dst) return 1;
            p += 2u;
            break;
        case CH_OP_GET_ELEM:
        case CH_XOP_GET_ELEM_BYVAL:
        case CH_XOP_GET_ELEM_TYPED:
        case CH_XOP_GET_ELEM_STR:
        case CH_XOP_GET_ELEM_SYMBOL:
        case CH_XOP_GET_ELEM_ARGS:
            if (nb == dst || nc == dst) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_CALL:
        case CH_XOP_CALL_BUILTIN:
        case CH_XOP_CALL_ASYNC:
            if (dst >= nb && dst <= (uint32_t)nb + (uint32_t)nc) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_CALL_METHOD:
        case CH_XOP_CALL_METHOD_BUILTIN:
        case CH_XOP_CALL_METHOD_BUILTIN_DEAD:
        case CH_XOP_CALL_METHOD_PROMISE_RESOLVE:
        case CH_XOP_CALL_METHOD_MEGA:
        case CH_XOP_CALL_METHOD_MAP_GET:
        case CH_XOP_CALL_METHOD_MAP_SET:
        case CH_XOP_CALL_METHOD_WEAKMAP_GET:
        case CH_XOP_CALL_METHOD_WEAKMAP_HAS:
        case CH_XOP_CALL_METHOD_WEAKMAP_SET:
        case CH_XOP_CALL_METHOD_STATIC:
        case CH_XOP_CALL_METHOD_LEAF:
        case CH_XOP_CALL_METHOD_LEAF_PROP:
        case CH_XOP_CALL_METHOD_POLY:
        case CH_XOP_CALL_APPLY_LAZY_ARGS:
            if (dst >= nb && dst <= (uint32_t)nb + (uint32_t)nc) return 0;
            if (na == dst) return 1;
            p += 2u;
            break;
        case CH_OP_CALL_THIS:
        case CH_XOP_CALL_THIS_BUILTIN:
            if (dst >= nb && dst <= (uint32_t)nb + 1u + (uint32_t)nc) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_OP_INC_REG:
        case CH_OP_DEC_REG:
            if (na == dst) return 0;
            p += 1u;
            break;
        case CH_OP_LT:
        case CH_OP_LE:
        case CH_OP_GT:
        case CH_OP_GE:
        case CH_OP_EQ:
        case CH_OP_NEQ:
        case CH_OP_STRICT_EQ:
        case CH_OP_STRICT_NEQ:
            if (nb == dst || nc == dst) return 0;
            if (na == dst) return 1;
            p += 1u;
            break;
        case CH_XOP_KI_LT_JF:
        case CH_XOP_KI_LE_JF:
        case CH_XOP_KI_GT_JF:
        case CH_XOP_KI_GE_JF:
        case CH_XOP_KI_EQ_JF:
        case CH_XOP_KI_NEQ_JF:
        case CH_XOP_KI_STRICT_EQ_JF:
        case CH_XOP_KI_STRICT_NEQ_JF:
        case CH_XOP_KC_LT_JF:
        case CH_XOP_KC_LE_JF:
        case CH_XOP_KC_GT_JF:
        case CH_XOP_KC_GE_JF:
        case CH_XOP_KC_EQ_JF:
        case CH_XOP_KC_NEQ_JF:
        case CH_XOP_KC_STRICT_EQ_JF:
        case CH_XOP_KC_STRICT_NEQ_JF: {
            if (na == dst) return 1;
            if (p + 1u < end) {
                const uint32_t w1 = p[1];
                if (B_OF(w1) == dst || C_OF(w1) == dst) return 0;
                if (A_OF(w1) == dst) return 1;
            }
            return 0;
        }
        case CH_XOP_INC_LOOP_KI_LT:
        case CH_XOP_INC_LOOP_KI_LE:
        case CH_XOP_INC_LOOP_KC_LT:
        case CH_XOP_INC_LOOP_KC_LE:
        case CH_XOP_INC_LOOP_R_LT:
        case CH_XOP_INC_LOOP_R_LE:
        case CH_XOP_INC_LOOP_LEN_LT:
        case CH_XOP_INC_LOOP_LEN_LE:
        case CH_XOP_INC_LOOP_UPVAL_LT:
        case CH_XOP_INC_LOOP_UPVAL_LE: {
            if (na == dst) return 0;
            const uint32_t *hp = p + 2 + SBX_OF(nw);
            if (hp < codeStart || hp + 1 >= end) return 0;
            if (nop == CH_XOP_INC_LOOP_R_LT || nop == CH_XOP_INC_LOOP_R_LE) {
                const uint32_t h0 = hp[0];
                if (B_OF(h0) == dst || C_OF(h0) == dst) return 0;
                return A_OF(h0) == dst ? 1 : 0;
            }
            const uint32_t h0 = hp[0];
            if (nop == CH_XOP_INC_LOOP_UPVAL_LT || nop == CH_XOP_INC_LOOP_UPVAL_LE) {
                if (hp + 2 >= end) return 0;
                if (A_OF(h0) == dst) return 1;
                const uint32_t h1 = hp[1];
                if (B_OF(h1) == dst) return 0;
                if (A_OF(h1) == dst) return 1;
                const uint32_t h2 = hp[2];
                if (B_OF(h2) == dst || C_OF(h2) == dst) return 0;
                return A_OF(h2) == dst ? 1 : 0;
            }
            if ((nop == CH_XOP_INC_LOOP_LEN_LT || nop == CH_XOP_INC_LOOP_LEN_LE) && B_OF(h0) == dst) {
                return 0;
            }
            if (A_OF(h0) == dst) return 1;
            const uint32_t h1 = hp[1];
            if (B_OF(h1) == dst || C_OF(h1) == dst) return 0;
            return A_OF(h1) == dst ? 1 : 0;
        }
        case CH_OP_JMP: {
            const uint32_t *target = p + 1 + SBX_OF(nw);
            if (target < codeStart || target >= end) return 0;
            p = target;
            break;
        }
        case CH_XOP_INC_JMP: {
            if (na == dst) return 0;
            const uint32_t *target = p + 2 + SBX_OF(nw);
            if (target < codeStart || target >= end) return 0;
            p = target;
            break;
        }
        case CH_OP_RET:
            return na != dst ? 1 : 0;
        default:
            return 0;
        }
    }
    return 0;
}

static inline int ch_interp_reg_dead_soon(
    const ChVmState *vm,
    const ChCallFrame *fp,
    const uint32_t *codeStart,
    const uint32_t *p,
    const uint32_t *end,
    uint8_t dst
) {
    if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u || fp->tryDepth != 0u, 0)) return 0;
    return ch_interp_reg_dead_soon_static(codeStart, p, end, dst);
}

static CH_NOINLINE int ch_interp_regexp_exec_tail(
    ChVmState *vm,
    const ChCallFrame *fp,
    const ChFuncMeta *fm,
    const uint32_t *nextIp,
    uint8_t dst,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    const int discard = ch_interp_reg_dead_soon(vm, fp, fm->code, nextIp, fm->code + fm->codeLen, dst);
    return ch_interp_regexp_test_exec_ex(vm, 1, discard, thisVal, args, argc, out);
}

static CH_NOINLINE int ch_interp_str_replace_tail(
    ChVmState *vm,
    const ChCallFrame *fp,
    const ChFuncMeta *fm,
    const uint32_t *nextIp,
    uint8_t dst,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (argc < 2u) return 0;
    const int discard = ch_interp_reg_dead_soon(vm, fp, fm->code, nextIp, fm->code + fm->codeLen, dst);
    return ch_interp_str_replace_fast_ex(vm, discard, thisVal, args[0], args[1], out);
}
_Static_assert(CH_XOP_COUNT <= 256, "fused opcodes must fit in the 8-bit opcode field");
_Static_assert(CH_LIT_SMI == CH_STAG_SMI, "CH_LIT_SMI must match CH_STAG_SMI");
_Static_assert(sizeof(ChLitObjEntry) == 8, "ChLitObjEntry must stay 8 bytes for zero-copy .chbc");
_Static_assert(sizeof(ChLitObjDesc) == 8, "ChLitObjDesc must stay 8 bytes for zero-copy .chbc");
_Static_assert(sizeof(ChLitArrDesc) == 8, "ChLitArrDesc must stay 8 bytes for zero-copy .chbc");
/* L_ret tells construct frames (newTarget = the closure) from call frames (newTarget = undefined)
 * by this one bit of the NaN-box tag. */
#define CH_CONSTRUCT_FRAME_BIT (UINT64_C(1) << 50)
_Static_assert((CH_PTAG_CLOSURE & CH_CONSTRUCT_FRAME_BIT) != 0 && (CH_ETAG_UNDEFINED & CH_CONSTRUCT_FRAME_BIT) == 0,
               "the construct-frame bit must be set for closures and clear for undefined");
_Static_assert(CH_XOP_MV_SET_PROP == CH_XOP_KI_SET_PROP + 1 && CH_XOP_IMM_SET_PROP == CH_XOP_KI_SET_PROP + 2 &&
               CH_XOP_STR_SET_PROP == CH_XOP_KI_SET_PROP + 3,
               "L_x_ki_set_prop finds store items by offset from CH_XOP_KI_SET_PROP");
_Static_assert(CH_XOP_KC_ARRAY_PUSH == CH_XOP_KI_ARRAY_PUSH + 1 && CH_XOP_MV_ARRAY_PUSH == CH_XOP_KI_ARRAY_PUSH + 2 &&
               CH_XOP_IMM_ARRAY_PUSH == CH_XOP_KI_ARRAY_PUSH + 3 && CH_XOP_STR_ARRAY_PUSH == CH_XOP_KI_ARRAY_PUSH + 4 &&
               CH_OP_ARRAY_PUSH < CH_XOP_KI_ARRAY_PUSH,
               "L_array_push finds array items by offset from CH_XOP_KI_ARRAY_PUSH");
_Static_assert(offsetof(ChDoubleArrayCell, len) == offsetof(ChSmallValueArrayCell, len) &&
               sizeof(ChDoubleArrayCell) == sizeof(ChSmallValueArrayCell),
               "L_array_push writes the storage length at one offset for both element kinds");
_Static_assert(CH_OP_LE == CH_OP_LT + 1 && CH_OP_GT == CH_OP_LT + 2 && CH_OP_GE == CH_OP_LT + 3 &&
               CH_OP_EQ == CH_OP_LT + 4 && CH_OP_NEQ == CH_OP_LT + 5 &&
               CH_OP_STRICT_EQ == CH_OP_LT + 6 && CH_OP_STRICT_NEQ == CH_OP_LT + 7,
               "chamois_interp_fuse maps compare opcodes to fused opcodes by offset from CH_OP_LT");

/* Frame-field writes for the JS -> JS call path. Adjacent fields are written with one store each
 * (fnId + closure, then argc + dstReg + tryDepth = 0); the static asserts pin the layout they need. */
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
_Static_assert(offsetof(ChCallFrame, closure) == offsetof(ChCallFrame, fnId) + 4, "fnId/closure must be adjacent");
_Static_assert(offsetof(ChCallFrame, dstReg) == offsetof(ChCallFrame, argc) + 2, "argc/dstReg must be adjacent");
_Static_assert(offsetof(ChCallFrame, tryDepth) == offsetof(ChCallFrame, argc) + 3, "dstReg/tryDepth must be adjacent");
static inline __attribute__((always_inline)) void ch_frame_store_ids(ChCallFrame *f, uint32_t fnId, uint32_t closure) {
    uint64_t packed = (uint64_t)fnId | ((uint64_t)closure << 32);
    memcpy((uint8_t *)f + offsetof(ChCallFrame, fnId), &packed, sizeof(packed));
}
static inline __attribute__((always_inline)) void ch_frame_store_argc_dst(ChCallFrame *f, uint32_t argc, uint8_t dst) {
    /* Clears tryDepth (byte 3) and pad (bytes 4..7, including CH_FRAME_LIVE_MASK_FLAG) in one 64-bit store. */
    uint64_t packed = (uint64_t)(argc & 0xffffu) | ((uint64_t)dst << 16);
    memcpy((uint8_t *)f + offsetof(ChCallFrame, argc), &packed, sizeof(packed));
}
#else
static inline void ch_frame_store_ids(ChCallFrame *f, uint32_t fnId, uint32_t closure) {
    f->fnId = fnId;
    f->closure = closure;
}
static inline void ch_frame_store_argc_dst(ChCallFrame *f, uint32_t argc, uint8_t dst) {
    f->argc = (uint16_t)argc;
    f->dstReg = dst;
    f->tryDepth = 0;
    f->pad = 0u;
}
#endif

static inline void ch_sync_before_slow(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip) {
    vm->fp = fp;
    vm->curIp = ip;
}

/* The state of a generator object (slot 1): 0 start, 1 running, 2 suspended, 3 done. */
#define CH_GEN_STATE_SV(n) (((uint32_t)(n) << 3) | CH_STAG_SMI)
static inline void ch_interp_gen_set_state(uint8_t *cage, uint64_t gen, uint32_t state) {
    const uint32_t sv = CH_GEN_STATE_SV(state);
    memcpy(cage + ch_as_ptr(gen) + sizeof(ChObjectCell) + 4u, &sv, 4);
}

/* Pushes the frame for a step of the generator `gen` (`cmd`: 0 next, 1 return, 2 throw) at fp + 1, not yet
 * active, and returns it. The step then runs in the interpreter loop of the caller, like a call of a closure.
 * `newRegs` is the first register after those of `fp`, and `mode` has CH_GEN_FRAME_* bits. Returns NULL,
 * with nothing changed, when the general path must run.
 *
 * newTarget of the frame is the generator, an object. RET and the unwind code know the frame by it: the
 * step function is an arrow function, so no script code can read it, and construct frames have a closure
 * there. */
// @ref LLP 0007#generator-steps -- each way out of this frame must set the state of the generator
static inline __attribute__((always_inline)) ChCallFrame *ch_interp_gen_frame(ChVmState *vm, ChCallFrame *fp, uint64_t *newRegs, const uint32_t *ip, ChPic4 *ics, uint64_t gen, uint32_t cmd, uint64_t arg, uint32_t dst, uint32_t mode) {
    uint8_t *const cage = vm->cageBase;
    const uint32_t genOff = ch_as_ptr(gen);
    if (__builtin_expect(!ch_is_object(gen) || genOff == 0u || (vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) return NULL;
    struct { ChObjectCell cell; uint32_t slots[2]; } g;
    memcpy(&g, cage + genOff, sizeof(g));
    if (__builtin_expect(g.cell.header.kind != CH_CELL_OBJECT || g.cell.header.extra != vm->genShapeId || vm->genShapeId == 0u ||
                         g.cell.header.aux < 2u || (g.cell.header.flags & CH_FLAG_FROZEN) != 0u || vm->iterResultShape == 0u, 0)) {
        return NULL;
    }
    if (__builtin_expect(g.slots[1] != CH_GEN_STATE_SV(2) && (cmd != 0u || g.slots[1] != CH_GEN_STATE_SV(0)), 0)) return NULL;
    const uint32_t stepOff = g.slots[0] & ~7u;
    if (__builtin_expect((g.slots[0] & CH_STAG_MASK) != CH_STAG_CLOSURE || stepOff == 0u, 0)) return NULL;
    ChCellHeader sh;
    memcpy(&sh, cage + stepOff, sizeof(sh));
    const uint32_t fnId = sh.extra;
    if (__builtin_expect(sh.kind != CH_CELL_CLOSURE || (sh.flags & CH_FLAG_CLASS_CTOR) != 0u || fnId >= vm->numFuncs, 0)) return NULL;
    const ChFuncMeta *cfm = &vm->funcs[fnId];
    const uint32_t numRegs = cfm->numRegs;
    ChCallFrame *nxt = fp + 1;
    if (__builtin_expect(cfm->pad1 != (uint16_t)vm->padFast || cfm->aotFn != NULL || numRegs < 2u ||
                         nxt >= vm->frameEnd || newRegs + numRegs > vm->regEnd, 0)) {
        return NULL;
    }
    ch_interp_gen_set_state(cage, gen, 1u);
    newRegs[0] = ch_f64_to_u64_nonan((double)cmd);
    newRegs[1] = arg;
    ch_fill_undefined_regs(newRegs + 2, numRegs - 2u);
    nxt->savedIp = ip;
    nxt->savedIcs = ics;
    nxt->regs = newRegs;
    nxt->argPtr = newRegs;
    ch_frame_store_ids(nxt, fnId, stepOff);
    nxt->thisVal = CH_ETAG_UNDEFINED;
    nxt->newTarget = gen;
    ch_frame_store_argc_dst(nxt, 2u, (uint8_t)dst);
    nxt->pad = mode;
    return nxt;
}

/* ch_interp_gen_frame for ch_interp_call_native. */
static CH_NOINLINE ChCallFrame *ch_interp_gen_call_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint64_t gen, uint32_t cmd, uint64_t arg, uint32_t dst, uint32_t mode) {
    return ch_interp_gen_frame(vm, fp, fp->regs + vm->funcs[fp->fnId].numRegs, ip, ics, gen, cmd, arg, dst, mode);
}

/* Whether the result object of a step ends the generator. The step function ends with its own object
 * { value, done: true }. yield* gives the objects of the inner iterator to the caller, but only after it
 * read a `done` that is not true, and nothing runs between this read and the return. So this function must
 * run no getter: the caller reads `done` later. */
static inline __attribute__((always_inline)) uint32_t ch_interp_gen_result_done(ChVmState *vm, uint8_t *cage, uint64_t res) {
    if (__builtin_expect(!ch_is_object(res) || ch_as_ptr(res) == 0u, 0)) return 0u;
    const uint32_t off = ch_as_ptr(res);
    ChCellHeader h;
    memcpy(&h, cage + off, sizeof(h));
    if (__builtin_expect(h.kind == CH_CELL_OBJECT && h.extra == vm->iterResultShape && h.aux >= 2u, 1)) {
        uint32_t sv;
        memcpy(&sv, cage + off + sizeof(ChObjectCell) + 4u, 4);
        return sv == CH_SV_TRUE;
    }
    uint64_t v = CH_ETAG_UNDEFINED;
    return ch_mega_get_fast(vm, cage, res, vm->doneAtom, &v, NULL) == 1 && v == CH_ETAG_TRUE;
}

uint32_t ch_generator_result_is_done(ChVmState *vm, uint64_t res) {
    return ch_interp_gen_result_done(vm, vm->cageBase, res);
}

/* `done` and `value` of the result object of a step, for a caller that needs no object. Returns 0 when the
 * caller must read the properties (an object that yield* got from a different iterator). */
static inline int ch_interp_gen_result_parts(const ChVmState *vm, const uint8_t *cage, uint64_t res, int *done, uint64_t *value) {
    if (__builtin_expect(!ch_is_object(res) || ch_as_ptr(res) == 0u, 0)) return 0;
    const uint32_t off = ch_as_ptr(res);
    struct { ChObjectCell cell; uint32_t slots[2]; } o;
    memcpy(&o, cage + off, sizeof(o));
    if (__builtin_expect(o.cell.header.kind != CH_CELL_OBJECT || o.cell.header.extra != vm->iterResultShape || o.cell.header.aux < 2u ||
                         (o.slots[1] != CH_SV_TRUE && o.slots[1] != CH_SV_FALSE), 0)) {
        return 0;
    }
    *done = o.slots[1] == CH_SV_TRUE;
    *value = ch_unpack_sv_hot(cage, o.slots[0]);
    return 1;
}

/* CH_XOP_STEP_RESULT (`w`, and the first SET_PROP at `ip`) in a frame whose caller needs no object: puts the
 * value into the register for the object. Returns 0 when the code must make the object. */
static inline __attribute__((always_inline)) int ch_interp_step_value(ChCallFrame *fp, uint64_t *regs, uint32_t w, const uint32_t *ip) {
    if ((fp->pad & CH_FRAME_LIVE_MASK_FLAG) != 0u || (fp->pad & (CH_GEN_FRAME_VALUE | CH_GEN_FRAME_DISCARD)) == 0u) return 0;
    const uint64_t done = regs[B_OF(ip[2])];
    if (__builtin_expect(done != CH_ETAG_FALSE && done != CH_ETAG_TRUE, 0)) return 0;
    fp->pad |= CH_GEN_FRAME_HAS_VALUE | (done == CH_ETAG_TRUE ? CH_GEN_FRAME_DONE : 0u);
    regs[A_OF(w)] = regs[B_OF(ip[0])];
    return 1;
}

/* The frames above `entry` are lost after a fatal status, without RET or the unwind code. */
static CH_NOINLINE CH_COLD void ch_interp_gen_abandon(ChVmState *vm, const ChCallFrame *entry) {
    for (const ChCallFrame *f = vm->fp; f > entry; f--) {
        if (ch_is_object(f->newTarget)) ch_interp_gen_set_state(vm->cageBase, f->newTarget, 3u);
    }
}

/* Reuses the current call frame `fp` in place for ES6 Proper Tail Calls (`CH_OP_TAIL_CALL`) when
 * `fp != entryFp`, `fp` is not a construct frame, and the callee is an interpreted JS closure
 * (or AOT/JIT has reached CH_AOT_MAX_DEPTH). Returns CH_INTERP_FRAME_PUSHED on reuse,
 * CH_DISPATCH_FALLBACK to execute as normal CALL_THIS (falling through to trailing CH_OP_RET),
 * or an error/budget status. */
static __attribute__((noinline)) uint32_t ch_interp_materialize_cold_mapped(ChVmState *vm, uint32_t mappedIdx);

static CH_NOINLINE int32_t ch_interp_tail_call_frame(
    ChVmState *vm,
    ChCallFrame *fp,
    ChCallFrame *entryFp,
    const uint32_t *ip,
    uint8_t baseReg,
    uint8_t argc
) {
    if (__builtin_expect(fp == entryFp || (fp->newTarget & CH_CONSTRUCT_FRAME_BIT) != 0, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    uint64_t *regs = fp->regs;
    uint64_t callee = regs[baseReg];
    if (!ch_is_closure(callee)) {
        return CH_DISPATCH_FALLBACK;
    }
    uint8_t *cage = vm->cageBase;
    uint32_t clOff = ch_as_ptr(callee);
    ChCellHeader hdr;
    memcpy(&hdr, cage + clOff, sizeof(hdr));
    if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0u, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    uint32_t calleeFnId = hdr.extra;
    int justPrepared = 0;
    if (__builtin_expect((calleeFnId & CH_UNMAT_FN_BIT) != 0u, 0)) {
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
                regs = fp->regs;
                callee = regs[baseReg];
                clOff = ch_as_ptr(callee);
                slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
                    ? vm->mappedFuncSlots[mappedIdx] : 0u;
                if (slot == 0u) return CH_DISPATCH_FALLBACK;
                justPrepared = 1;
            }
        }
        calleeFnId = slot - 1u;
        memcpy(cage + clOff + offsetof(ChCellHeader, extra), &calleeFnId, 4);
    }
    ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    if (__builtin_expect(cfm->pad1 != (uint16_t)vm->padFast, 0)) {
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
                    regs = fp->regs;
                    callee = regs[baseReg];
                    clOff = ch_as_ptr(callee);
                    cfm = &vm->funcs[calleeFnId];
                }
            }
        } else {
            return CH_DISPATCH_FALLBACK;
        }
    }
    if (__builtin_expect(cfm->aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    if (__builtin_expect(vm->hasFuelLimit != 0u, 0)) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            return CH_DISPATCH_BUDGET;
        }
    }

    uint64_t thisVal = regs[(uint8_t)(baseReg + 1u)];
    uint64_t tmpArgs[256];
    const uint64_t *argSrc = &regs[(uint8_t)(baseReg + 2u)];
    for (uint32_t i = 0; i < argc; i++) tmpArgs[i] = argSrc[i];

    ChCallFrame *prevFp = fp - 1;
    uint64_t *frameBase = prevFp->regs + vm->funcs[prevFp->fnId].numRegs;
    const uint32_t calleeRegs = cfm->numRegs;
    uint64_t *newRegs = frameBase + argc;
    if (__builtin_expect(newRegs + calleeRegs > vm->regEnd, 0)) {
        ch_sync_before_slow(vm, fp, ip);
        return vm->ops.stackOverflow(vm);
    }
    for (uint32_t i = 0; i < argc; i++) frameBase[i] = tmpArgs[i];
    const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
    for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = tmpArgs[i];
    ch_fill_undefined_regs(newRegs + copyCount, calleeRegs - copyCount);

    fp->regs = newRegs;
    fp->argPtr = frameBase;
    fp->thisVal = thisVal;
    ch_frame_store_ids(fp, calleeFnId, clOff);
    fp->argc = (uint16_t)argc;
    fp->tryDepth = 0u;
    fp->pad = 0u;

    if (__builtin_expect(vm->debugFlags != 0u, 0)) {
        if (!(vm->debugFlags == CH_DEBUG_FLAG_JIT && cfm->aotFn != NULL)) {
            ch_sync_before_slow(vm, fp, cfm->code);
            int32_t dbgSt = ch_handle_debug_event(vm, fp, cfm->code, CH_DEBUG_EVENT_CALL);
            if (dbgSt != CH_DISPATCH_OK) return dbgSt;
        }
    }
    return CH_INTERP_FRAME_PUSHED;
}

/* True when this backward jump of a cold function must make the function warm. Only one function at a
 * time is counted: a backward jump in a second large cold function starts a new count. A loop that calls
 * such functions cannot wait forever because of that, because each of them is warm after a few calls. */
static int ch_cold_backedge_promotes(ChVmState *vm, const ChFuncMeta *fm, uint32_t fnId) {
    const uint32_t wait = fm->codeLen >> CH_FUNC_COLD_EDGE_SHIFT;
    if (wait == 0u) return 1;
    if (vm->coldEdgeFn != fnId + 1u) {
        vm->coldEdgeFn = fnId + 1u;
        vm->coldEdgeLeft = wait;
    }
    if (vm->coldEdgeLeft != 0u) {
        vm->coldEdgeLeft--;
        return 0;
    }
    vm->coldEdgeFn = 0u;
    return 1;
}

/* Changes the opcode of the instruction word at `insn` to `op` (quickening), but only when the
 * word is in the writable code of the warm function `fm` (see ch_ip_in_code). */
static inline __attribute__((always_inline)) void ch_interp_quicken(const ChFuncMeta *fm, const uint32_t *insn, uint32_t op) {
    if ((fm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
        (uintptr_t)insn - (uintptr_t)fm->code < (uintptr_t)fm->codeLen * sizeof(uint32_t)) {
        *(uint32_t *)(uintptr_t)insn = (*insn & ~0xffu) | op;
    }
}

/* CH_XOP_FOR_OF_START for `w` = CALL it, b, 1 and the next word `ip`. Returns the first instruction of the body,
 * or the instruction after the loop for an empty array, or NULL (with nothing changed) when the canonical
 * instructions must run: the target is no plain array with the builtin iterator, the first element needs
 * Swift, or the nursery is full. */
// @ref LLP 0003#for-of-loops-in-the-interpreter -- the state of a loop, and which checks are necessary for each step
static __attribute__((noinline)) const uint32_t *ch_interp_for_of_start(
    ChVmState *vm, ChCallFrame *fp, const ChFuncMeta *fm, const ChPic4 *ics, uint64_t *regs, uint32_t w, const uint32_t *ip
) {
    uint8_t *const cage = vm->cageBase;
    const uint64_t callee = regs[B_OF(w)], target = regs[B_OF(w) + 1u];
    const uint32_t calleeOff = ch_as_ptr(callee), arrOff = ch_as_ptr(target);
    if (__builtin_expect(((callee ^ CH_PTAG_OBJECT) | (target ^ CH_PTAG_OBJECT)) >> 48 != 0u || calleeOff == 0u || arrOff == 0u ||
                         ics == NULL || (vm->hasFuelLimit | vm->debugFlags | vm->gcStress) != 0u || fp->tryDepth >= CH_MAX_TRY_DEPTH, 0)) {
        return NULL;
    }
    uint32_t fh;
    memcpy(&fh, cage + calleeOff, 4);
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY, 0)) {
        /* A loop over a Map, a Set, or an iterator: the next runs do not look at the target again. */
        ch_interp_quicken(fm, ip - 1, CH_XOP_CALL_BUILTIN);
        return NULL;
    }
    if (__builtin_expect((fh & CH_NATIVE_HDR_MASK) != CH_NATIVE_HDR_WORD(CH_NATIVE_FAST_GET_ITER) ||
                         !ch_interp_array_has_intrinsic_iter(vm, cage, &ac), 0)) {
        return NULL;
    }
    /* `next` of %ArrayIteratorPrototype%, as ch_interp_array_iter_next_is_intrinsic reads it. */
    const uint32_t nextSlot = vm->pristineArrayIterProtoNextSlot;
    ChCellHeader aip;
    memcpy(&aip, cage + vm->arrayIterProto, sizeof(aip));
    if (__builtin_expect(vm->arrayIterProto == 0u || vm->pristineArrayIterProtoShape == 0u || aip.extra != vm->pristineArrayIterProtoShape ||
                         nextSlot >= aip.aux || vm->arrayIterShape == 0u, 0)) {
        return NULL;
    }
    uint32_t nextSv, nh;
    memcpy(&nextSv, cage + vm->arrayIterProto + sizeof(ChObjectCell) + (size_t)nextSlot * 4u, 4);
    if (__builtin_expect((nextSv & CH_STAG_MASK) != CH_STAG_OBJECT || nextSv == 0u, 0)) return NULL;
    memcpy(&nh, cage + nextSv, 4);
    /* The global __ch_iter_step, as ch_tc_get_global reads it. */
    const ChPicEntry *const e = &ics[ip[3] >> 16].entries[0];
    const uint32_t ke = e->kindEpoch ^ (vm->picEpoch << 8);
    ChObjectCell global;
    memcpy(&global, cage + vm->globalObj, sizeof(global));
    uint32_t stepSv, sh;
    if (__builtin_expect(e->shapeId != global.header.extra, 0)) return NULL;
    if (__builtin_expect(ke == CH_PIC_OWN_OVERFLOW && global.overflow != 0u, 1)) {
        memcpy(&stepSv, cage + global.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e->slot * 4u, 4);
    } else if (ke == CH_PIC_OWN_INLINE) {
        memcpy(&stepSv, cage + vm->globalObj + sizeof(ChObjectCell) + (size_t)e->slot * 4u, 4);
    } else {
        return NULL;
    }
    if (__builtin_expect((stepSv & CH_STAG_MASK) != CH_STAG_OBJECT || stepSv == 0u, 0)) return NULL;
    memcpy(&sh, cage + stepSv, 4);
    if (__builtin_expect((nh & CH_NATIVE_HDR_MASK) != CH_NATIVE_HDR_WORD(CH_NATIVE_FAST_ARRAY_ITER_NEXT) ||
                         (sh & CH_NATIVE_HDR_MASK) != CH_NATIVE_HDR_WORD(CH_NATIVE_FAST_ITER_STEP), 0)) {
        return NULL;
    }
    const uint32_t *const l = ip + 4u + (OP_OF(ip[4]) == CH_OP_LOAD_IMM);
    if (ac.header.extra == 0u) return l + 7 + SBX_OF(l[6]);
    /* The first element. */
    uint32_t len;
    if (__builtin_expect(ac.storage == 0u, 0)) return NULL;
    memcpy(&len, cage + ac.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(len == 0u, 0)) return NULL;
    uint64_t v;
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        double d;
        memcpy(&d, cage + ac.storage + sizeof(ChDoubleArrayCell), 8);
        v = ch_f64_to_u64(d);
    } else {
        uint32_t sv;
        memcpy(&sv, cage + ac.storage + sizeof(ChSmallValueArrayCell), 4);
        if (__builtin_expect(sv == CH_SV_EMPTY, 0)) return NULL;
        v = ch_unpack_sv_hot(cage, sv);
    }
    /* The iterator, as ch_interp_get_array_iter makes it, after its first step. */
    const uint32_t itSize = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~7u);
    const uint32_t itOff = vm->nurseryPtr;
    if (__builtin_expect(itOff + itSize > vm->nurseryEnd || itOff + itSize < itOff, 0)) return NULL;
    vm->nurseryPtr = itOff + itSize;
    const ChObjectCell ic = { { CH_CELL_OBJECT, vm->allocFlags, 4u, vm->arrayIterShape }, 0u, vm->arrayIterProto };
    memcpy(cage + itOff, &ic, sizeof(ic));
    const uint32_t slots[4] = { arrOff | CH_STAG_OBJECT, (1u << 3) | CH_STAG_SMI, (1u << 3) | CH_STAG_SMI, CH_SV_UNDEFINED };
    memcpy(cage + itOff + sizeof(ChObjectCell), slots, sizeof(slots));
    /* The registers, in the order of the instructions. */
    regs[A_OF(w)] = CH_PTAG_OBJECT | (uint64_t)itOff;
    regs[A_OF(ip[0])] = CH_PTAG_OBJECT | (uint64_t)nextSv;
    regs[A_OF(ip[2])] = CH_PTAG_OBJECT | (uint64_t)stepSv;
    if (l != ip + 4u) regs[A_OF(ip[4])] = CH_ETAG_UNDEFINED;
    regs[A_OF(l[3])] = CH_FOR_OF_ARRAY;
    const uint32_t val = A_OF(l[7]);
    regs[val] = v;
    ChTryHandler *const h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];
    h->excReg = A_OF(l[9]);
    h->catchPc = (uint32_t)((l + 10 - fm->code) + SBX_OF(l[9]));
    if (OP_OF(l[10]) != CH_OP_MOVE || B_OF(l[10]) != val) return l + 10;
    regs[A_OF(l[10])] = v;
    return l + 11;
}

/* Resolves and prepares a closure at `clOff` for direct C call or construct dispatch.
 * Handles dense warm closures, unmaterialized mapped .chbc v2 closures (resolving via
 * mappedFuncSlots or calling ops.prepareFunc and patching header.extra), and Cold-tier
 * closures (decrementing countdown or promoting on the 4th call). Returns dense fnId
 * (< vm->numFuncs) ready for active-realm execution, or UINT32_MAX to fall back to Swift. */
/* Pure-C cold materialization of a trusted mapped .chbc v2 function (zero Swift boundary calls).
 * Returns the newly assigned dense fnId, or UINT32_MAX to fall back to Swift vm->ops.prepareFunc. */
static __attribute__((noinline)) uint32_t ch_interp_materialize_cold_mapped(ChVmState *vm, uint32_t mappedIdx) {
    if (vm->trustVerifiedBytecode == 0 || (vm->debugFlags & (CH_DEBUG_FLAG_PROFILE | CH_DEBUG_FLAG_DEBUGGER)) != 0 ||
        vm->mappedFuncTable == NULL || vm->funcOrigins == NULL ||
        (vm->mappedCodeSection == NULL && vm->mappedCompactCode == NULL) || vm->mappedConstSection == NULL ||
        vm->mappedStrPool == NULL || vm->mappedAtomMap == NULL ||
        vm->numFuncs >= vm->funcCap) {
        return UINT32_MAX;
    }
    const uint32_t baseSlot = vm->mappedBaseFnId & ~CH_UNMAT_FN_BIT;
    if (mappedIdx < baseSlot) return UINT32_MAX;
    const uint32_t localId = mappedIdx - baseSlot;
    if (localId >= vm->mappedFuncCount) return UINT32_MAX;

    const uint8_t *p = vm->mappedFuncTable + (size_t)localId * 16u;
    uint32_t w0;
    memcpy(&w0, p, 4);
    uint32_t codeWordOffset, codeLen, constOffset, constLen, closureBase;
    uint16_t numRegs, numParams, numUpvalues, numICs;
    uint8_t flags, generatorKind;
    if (__builtin_expect((w0 & 0x80000000u) == 0u, 1)) {
        uint32_t w1, w2, w3;
        memcpy(&w1, p + 4, 4);
        memcpy(&w2, p + 8, 4);
        memcpy(&w3, p + 12, 4);
        codeWordOffset = w0 & 0x00FFFFFFu;
        flags          = (uint8_t)((w0 >> 24) & 0x7Fu);
        codeLen        = w1 & 0xFFFFu;
        numRegs        = (uint16_t)((w1 >> 16) & 0xFFu);
        numICs         = (uint16_t)((w1 >> 24) & 0xFFu);
        constOffset    = w2 & 0x000FFFFFu;
        constLen       = (w2 >> 20) & 0x3Fu;
        numParams      = (uint16_t)((w2 >> 26) & 0x3Fu);
        closureBase    = w3 & 0x00FFFFFFu;
        numUpvalues    = (uint16_t)((w3 >> 24) & 0x3Fu);
        generatorKind  = (uint8_t)((w3 >> 30) & 0x3u);
    } else {
        const uint32_t ovIdx = w0 & 0x7FFFFFFFu;
        if (__builtin_expect(vm->mappedFuncOverflow == NULL || ovIdx >= vm->mappedFuncOverflowCount, 0)) {
            return UINT32_MAX;
        }
        const uint8_t *lp = vm->mappedFuncOverflow + (size_t)ovIdx * 48u;
        flags = lp[46];
        generatorKind = lp[47];
        memcpy(&codeWordOffset, lp + 0, 4);
        memcpy(&codeLen, lp + 4, 4);
        memcpy(&constOffset, lp + 8, 4);
        memcpy(&constLen, lp + 12, 4);
        memcpy(&closureBase, lp + 32, 4);
        memcpy(&numRegs, lp + 36, 2);
        memcpy(&numParams, lp + 38, 2);
        memcpy(&numUpvalues, lp + 42, 2);
        memcpy(&numICs, lp + 44, 2);
    }
    if (codeLen == 0u ||
        (uint64_t)constOffset + (uint64_t)constLen > (uint64_t)vm->mappedTotalConsts) {
        return UINT32_MAX;
    }
    const uint32_t *rawCode = NULL;
    if (__builtin_expect(vm->mappedCompactCode != NULL, 0)) {
        if (codeWordOffset >= vm->mappedTotalCodeBytes) return UINT32_MAX;
        const size_t needWords = (size_t)codeLen + 2u;
        if (vm->mappedColdCodeCur == NULL ||
            (size_t)(vm->mappedColdCodeEnd - vm->mappedColdCodeCur) < needWords) {
            return UINT32_MAX;
        }
        uint32_t *dst = vm->mappedColdCodeCur;
        if (!chamois_chbc_decode_func(
                vm->mappedCompactCode + codeWordOffset,
                (size_t)(vm->mappedTotalCodeBytes - codeWordOffset),
                dst,
                codeLen)) {
            return UINT32_MAX;
        }
        const uint32_t lastOpAndZeroBC = dst[codeLen - 1u] & 0xffff00ffu;
        if (lastOpAndZeroBC != CH_OP_RET && lastOpAndZeroBC != CH_OP_THROW) {
            return UINT32_MAX;
        }
        dst[codeLen] = 0u;
        dst[codeLen + 1u] = 0u;
        vm->mappedColdCodeCur = dst + needWords;
        rawCode = dst;
    } else {
        if ((uint64_t)codeWordOffset + (uint64_t)codeLen > (uint64_t)vm->mappedTotalCodeWords) {
            return UINT32_MAX;
        }
        rawCode = vm->mappedCodeSection + codeWordOffset;
        const uint32_t lastOpAndZeroBC = rawCode[codeLen - 1u] & 0xffff00ffu;
        if (lastOpAndZeroBC != CH_OP_RET && lastOpAndZeroBC != CH_OP_THROW) {
            return UINT32_MAX;
        }
    }

    uint8_t cFlags = 0;
    if ((flags & 0x02u) != 0) cFlags |= CH_FLAG_CLASS_CTOR;
    if ((flags & 0x10u) != 0) cFlags |= CH_FLAG_NON_CTOR;
    uint8_t fFlags = CH_FUNC_FLAG_COLD;
    if ((flags & 0x01u) != 0) fFlags |= CH_FUNC_FLAG_STRICT;
    if ((flags & 0x04u) != 0) fFlags |= CH_FUNC_FLAG_DERIVED_CTOR;
    if ((flags & 0x08u) != 0) fFlags |= CH_FUNC_FLAG_TOP_LEVEL;
    if ((flags & 0x10u) != 0) fFlags |= CH_FUNC_FLAG_NON_CTOR;
    if ((flags & (0x01u | 0x20u)) != 0) fFlags |= CH_FUNC_FLAG_UNMAPPED_ARGS;
    if (generatorKind == 0u) fFlags |= CH_FUNC_FLAG_PLAIN_FN_PROTO;

    const uint32_t denseIdx = vm->numFuncs;
    ChFuncMeta *fm = &vm->funcs[denseIdx];
    fm->code = rawCode;
    fm->ics = NULL;
    fm->consts = vm->mappedConstSection + constOffset;
    fm->strPool = vm->mappedStrPool;
    fm->atomMap = vm->mappedAtomMap;
    fm->aotFn = NULL;
    fm->codeLen = codeLen;
    fm->numStrings = vm->mappedStringCount;
    fm->atomMapCount = vm->mappedAtomCount;
    fm->numRegs = numRegs;
    fm->numParams = numParams;
    fm->numUpvalues = numUpvalues;
    fm->numIcs = numICs;
    fm->closureFlags = cFlags;
    fm->pad0 = fFlags;
    fm->pad1 = (uint16_t)(vm->mappedRealmPad | CH_FUNC_PAD1_COLD | (CH_FUNC_COLD_INIT_COUNT << CH_FUNC_PAD1_COUNT_SHIFT));
    fm->ctorInlineCap = 0;
    fm->leafKind = CH_LEAF_NONE;
    fm->leafAux = 0;
    fm->closureBase = vm->mappedBaseFnId + closureBase;
    fm->nameVal = 0;
    fm->litBuf = vm->mappedLitBuf;
    vm->funcOrigins[denseIdx].modIndex = vm->mappedModIndex;
    vm->funcOrigins[denseIdx].localId = localId;
    vm->mappedFuncSlots[mappedIdx] = denseIdx + 1u;
    vm->numFuncs = denseIdx + 1u;
    return denseIdx;
}

/* Pure-C lazy materialization for ASCII strings from the primary mapped .chbc v2 image.
 * Allocates inline (<= 64 B) or zero-copy external (> 64 B) strings directly in old gen
 * (matching JSVM.materializeModuleStringLocked) and tracks [mappedStrMinIdx..mappedStrMaxIdx]
 * so major GC visits every materialized entry. */
static __attribute__((noinline)) int ch_interp_load_mapped_str(
    ChVmState *vm,
    const ChFuncMeta *fm,
    uint32_t idx,
    uint64_t *outVal
) {
    if (vm->gcStress != 0 || vm->mappedStrPool == NULL || fm->strPool != vm->mappedStrPool ||
        idx >= vm->mappedStringCount || vm->mappedStringTable == NULL || vm->mappedUtf8Blob == NULL) {
        return 0;
    }
    uint32_t off, len;
    memcpy(&off, vm->mappedStringTable + (size_t)idx * 8u, 4);
    memcpy(&len, vm->mappedStringTable + (size_t)idx * 8u + 4u, 4);
    if ((uint64_t)off + (uint64_t)len > (uint64_t)vm->mappedUtf8BlobSize) return 0;
    const uint8_t *p = vm->mappedUtf8Blob + off;
    uint64_t val = 0;
    if (len == 1u && p[0] < 0x80u && vm->asciiCharStrings != NULL && vm->asciiCharStrings[p[0]] != 0) {
        val = vm->asciiCharStrings[p[0]];
    } else {
        if (len >= 6u && len <= 9u) {
            if (len == 9u && memcmp(p, "undefined", 9) == 0) val = vm->typeofUndefined;
            else if (len == 7u && memcmp(p, "boolean", 7) == 0) val = vm->typeofBoolean;
            else if (len == 6u && memcmp(p, "number", 6) == 0) val = vm->typeofNumber;
            else if (len == 6u && memcmp(p, "string", 6) == 0) val = vm->typeofString;
            else if (len == 6u && memcmp(p, "symbol", 6) == 0) val = vm->typeofSymbol;
            else if (len == 6u && memcmp(p, "object", 6) == 0) val = vm->typeofObject;
            else if (len == 8u && memcmp(p, "function", 8) == 0) val = vm->typeofFunction;
            else if (len == 6u && memcmp(p, "bigint", 6) == 0) val = vm->typeofBigInt;
        }
        if (val == 0) {
            uint8_t orMask = 0;
            for (uint32_t i = 0; i < len; i++) orMask |= p[i];
            if ((orMask & 0x80u) != 0) return 0;
            if (len > 64u) {
                const uint32_t cellSize = (uint32_t)((sizeof(ChStringExternalCell) + 7u) & ~7u);
                const uint32_t cellOff = vm->oldPtr;
                if (__builtin_expect(vm->barrierLimit <= 8u || cellOff < vm->nurseryEnd || cellOff + cellSize > vm->oldEnd, 0)) return 0;
                vm->oldPtr = cellOff + cellSize;
                ChStringExternalCell ext = { { CH_CELL_STRING_EXT, CH_FLAG_OLD_GEN | CH_FLAG_ASCII, 0, len }, 0, 0, p };
                memcpy(vm->cageBase + cellOff, &ext, sizeof(ext));
                val = CH_PTAG_STRING | (uint64_t)cellOff;
            } else {
                const uint32_t cellSize = (uint32_t)((sizeof(ChStringInlineCell) + len + 7u) & ~7u);
                const uint32_t cellOff = vm->oldPtr;
                if (__builtin_expect(vm->barrierLimit <= 8u || cellOff < vm->nurseryEnd || cellOff + cellSize > vm->oldEnd, 0)) return 0;
                vm->oldPtr = cellOff + cellSize;
                ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, CH_FLAG_OLD_GEN | CH_FLAG_ASCII, 0, len }, 0, 0 };
                memcpy(vm->cageBase + cellOff, &sc, sizeof(sc));
                if (len > 0) {
                    const uint64_t zero = 0;
                    memcpy(vm->cageBase + cellOff + cellSize - 8u, &zero, 8u);
                    memcpy(vm->cageBase + cellOff + sizeof(ChStringInlineCell), p, len);
                }
                val = CH_PTAG_STRING | (uint64_t)cellOff;
            }
        }
    }
    vm->mappedStrPool[idx] = val;
    if (idx < vm->mappedStrMinIdx) vm->mappedStrMinIdx = idx;
    if (idx > vm->mappedStrMaxIdx) vm->mappedStrMaxIdx = idx;
    *outVal = val;
    return 1;
}

/* Loads the strings of literal entries that no code needed before. Returns 0 when Swift must do it. */
static int ch_interp_load_literal_strings(ChVmState *vm, const ChFuncMeta *fm, uint32_t packed) {
    if ((packed & 7u) != CH_LIT_STR_IDX) return 1;
    const uint32_t idx = packed >> 3;
    if (idx >= fm->numStrings) return 0;
    uint64_t value;
    return fm->strPool[idx] != 0u || ch_interp_load_mapped_str(vm, fm, idx, &value);
}

/* The first object of a literal (it loads the strings, and finds or adds the shape), and all objects of large literals.
 * Returns 0 when Swift must do it. */
static CH_NOINLINE int ch_interp_new_obj_buf_first(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    if (ch_new_large_obj_buf(vm, fm, tplIdx, outVal)) return 1;
    const ChLitBufTable *tbl = fm->litBuf;
    if (vm->gcStress != 0u || tbl == NULL || tplIdx >= tbl->objCount || tbl->objCache == NULL || fm->strPool == NULL) return 0;
    const ChLitObjDesc desc = tbl->objs[tplIdx];
    if (desc.count < 2u || (desc.inlineCap < desc.count && desc.inlineCap != 255u) ||
        (uint64_t)desc.entryOffset + (uint64_t)desc.count > (uint64_t)tbl->objEntryCount) {
        return 0;
    }
    const ChLitObjEntry *entries = tbl->objEntries + desc.entryOffset;
    for (uint32_t i = 0; i < desc.count; i++) {
        if (!ch_interp_load_literal_strings(vm, fm, entries[i].packed)) return 0;
    }
    if (tbl->objCache[tplIdx].shapeId == 0u && desc.count > desc.inlineCap) {
        uint32_t *atoms = (uint32_t *)malloc((size_t)desc.count * sizeof(uint32_t));
        if (atoms == NULL) return 0;
        uint32_t i = 0;
        for (; i < desc.count && entries[i].atomIdx < fm->atomMapCount; i++) {
            atoms[i] = ch_module_atom(vm, fm, entries[i].atomIdx);
            if (atoms[i] == 0u) break;
        }
        const uint32_t shape = i == desc.count ? ch_shape_of_literal(vm->shapeStore, atoms, desc.count, desc.inlineCap) : CH_SHAPE_NONE;
        free(atoms);
        if (shape == CH_SHAPE_NONE) return 0;
        tbl->objCache[tplIdx].shapeId = shape;
    } else if (tbl->objCache[tplIdx].shapeId == 0u) {
        uint32_t shape = 0u;
        for (uint32_t i = 0; i < desc.count; i++) {
            if (entries[i].atomIdx >= fm->atomMapCount) return 0;
            const uint32_t atom = ch_module_atom(vm, fm, entries[i].atomIdx);
            if (atom == 0u || ch_shape_find(vm->shapeStore, ch_shape_desc(vm->shapeStore, shape), atom) != NULL) return 0;
            shape = ch_shape_with_property(vm->shapeStore, shape, atom, CH_PROP_DEFAULT_ATTRS, 0, desc.inlineCap);
            if (shape == CH_SHAPE_NONE) return 0;
        }
        tbl->objCache[tplIdx].shapeId = shape;
    }
    return ch_new_obj_buf_fast(vm, fm, tplIdx, outVal) || ch_new_large_obj_buf(vm, fm, tplIdx, outVal);
}

/* The first array of a literal: loads the strings. Returns 0 when Swift must do it. */
static CH_NOINLINE int ch_interp_new_arr_buf_first(ChVmState *vm, const ChFuncMeta *fm, uint32_t tplIdx, uint64_t *outVal) {
    const ChLitBufTable *tbl = fm->litBuf;
    if (vm->gcStress != 0u || tbl == NULL || tplIdx >= tbl->arrCount || fm->strPool == NULL) return 0;
    const ChLitArrDesc desc = tbl->arrs[tplIdx];
    if (desc.elemKind != CH_ELEM_PACKED_SV || desc.count > 4096u ||
        (uint64_t)desc.entryOffset + (uint64_t)desc.count > (uint64_t)tbl->arrEntryCount) {
        return 0;
    }
    for (uint32_t i = 0; i < desc.count; i++) {
        if (!ch_interp_load_literal_strings(vm, fm, tbl->arrEntries[desc.entryOffset + i])) return 0;
    }
    return ch_new_arr_buf_fast(vm, fm, tplIdx, outVal);
}

static inline uint32_t ch_interp_prepare_closure_target(
    ChVmState *vm,
    ChCallFrame *fp,
    const uint32_t *ip,
    uint32_t clOff,
    uint8_t rejectFlags,
    int allowAot
) {
    uint8_t *cage = vm->cageBase;
    ChCellHeader ch;
    memcpy(&ch, cage + clOff, sizeof(ch));
    if ((ch.flags & rejectFlags) != 0u) return UINT32_MAX;
    uint32_t fnId = ch.extra;
    int justPrepared = 0;
    if (__builtin_expect((fnId & CH_UNMAT_FN_BIT) != 0u, 0)) {
        const uint32_t mappedIdx = fnId & ~CH_UNMAT_FN_BIT;
        uint32_t slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
            ? vm->mappedFuncSlots[mappedIdx] : 0u;
        if (slot == 0u) {
            const uint32_t mat = ch_interp_materialize_cold_mapped(vm, mappedIdx);
            if (mat != UINT32_MAX) {
                slot = mat + 1u;
                justPrepared = 1;
            } else {
                if (fp != NULL) ch_sync_before_slow(vm, fp, ip);
                if (vm->ops.prepareFunc(vm, fnId, 0u) != CH_DISPATCH_OK) return UINT32_MAX;
                slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
                    ? vm->mappedFuncSlots[mappedIdx] : 0u;
                if (slot == 0u) return UINT32_MAX;
                justPrepared = 1;
            }
        }
        fnId = slot - 1u;
        /* Patch closure header.extra to the dense ID so future calls skip mappedFuncSlots. */
        memcpy(vm->cageBase + clOff + offsetof(ChCellHeader, extra), &fnId, 4);
    }
    if (__builtin_expect(fnId >= vm->numFuncs, 0)) return UINT32_MAX;
    ChFuncMeta *cfm = &vm->funcs[fnId];
    if (!allowAot && cfm->aotFn != NULL) return UINT32_MAX;
    const uint16_t p1 = cfm->pad1;
    if (__builtin_expect(p1 != (uint16_t)vm->padFast, 0)) {
        if ((p1 & CH_FUNC_PAD1_REALM_MASK) != (uint16_t)vm->padFast) return UINT32_MAX;
        if ((cfm->pad0 & CH_FUNC_FLAG_COLD) != 0u) {
            if (!justPrepared) {
                if ((p1 & CH_FUNC_PAD1_COUNT_MASK) != 0u) {
                    cfm->pad1 = (uint16_t)(p1 - CH_FUNC_PAD1_COUNT_STEP);
                } else {
                    if (fp != NULL) ch_sync_before_slow(vm, fp, ip);
                    if (vm->ops.prepareFunc(vm, fnId, 1u) != CH_DISPATCH_OK) return UINT32_MAX;
                    cfm = &vm->funcs[fnId];
                    if (!allowAot && cfm->aotFn != NULL) return UINT32_MAX;
                }
            }
        } else {
            return UINT32_MAX;
        }
    }
    return fnId;
}

/* The function id of `target` when it is a plain closure that L_do_call could call directly (not a
 * class constructor, active realm, no AOT code), else UINT32_MAX. Inline warm-closure check avoids
 * an out-of-line call to ch_interp_prepare_closure_target on hot call/apply/bound sites. */
static inline uint32_t ch_interp_plain_call_target(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint64_t target) {
    if (__builtin_expect(!ch_is_closure(target), 0)) return UINT32_MAX;
    const uint32_t clOff = ch_as_ptr(target);
    if (__builtin_expect(clOff == 0u, 0)) return UINT32_MAX;
    ChCellHeader ch;
    memcpy(&ch, vm->cageBase + clOff, sizeof(ch));
    const uint32_t fnId = ch.extra;
    if (__builtin_expect(((ch.flags & CH_FLAG_CLASS_CTOR) | (fnId & CH_UNMAT_FN_BIT)) == 0u && fnId < vm->numFuncs, 1)) {
        const ChFuncMeta *cfm = &vm->funcs[fnId];
        if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn) == 0u, 1)) {
            return fnId;
        }
    }
    return ch_interp_prepare_closure_target(vm, fp, ip, clOff, CH_FLAG_CLASS_CTOR, 0);
}

/* Fills in the frame at fp + 1 for the closure at clOff (function calleeFnId, from
 * ch_interp_plain_call_target) whose n arguments the caller already wrote at `base`, the end of
 * fp's registers. When n <= calleeRegs (the common case), `base` is reused directly as the callee's
 * register window (zero second copy, matching JSVM.callLocked). When n > calleeRegs, the callee's
 * registers follow the n arguments so extra arguments remain GC-rooted via `argPtr`. */
static inline ChCallFrame *ch_interp_finish_arg_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t clOff, uint32_t calleeFnId, uint64_t *base, uint32_t n, uint64_t thisArg, uint32_t dst) {
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    const uint32_t calleeRegs = cfm->numRegs;
    const int isDerivedCtor = (cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0u;
    uint64_t *newRegs;
    if (__builtin_expect(n <= calleeRegs && !(isDerivedCtor && n > 0u), 1)) {
        newRegs = base;
        if (__builtin_expect(newRegs + calleeRegs > vm->regEnd, 0)) return NULL;
        ch_fill_undefined_regs(newRegs + n, calleeRegs - n);
    } else {
        newRegs = base + n;
        if (__builtin_expect(newRegs + calleeRegs > vm->regEnd, 0)) return NULL;
        const uint32_t copyCount = n < calleeRegs ? n : calleeRegs;
        for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = base[i];
        ch_fill_undefined_regs(newRegs + copyCount, calleeRegs - copyCount);
    }
    ChCallFrame *nxt = fp + 1;
    nxt->savedIp = ip;
    nxt->savedIcs = ics;
    nxt->regs = newRegs;
    nxt->argPtr = base;
    nxt->thisVal = thisArg;
    nxt->newTarget = CH_ETAG_UNDEFINED;
    ch_frame_store_ids(nxt, calleeFnId, clOff);
    ch_frame_store_argc_dst(nxt, n, (uint8_t)dst);
    return nxt;
}

/* `obj[key]` after the fast paths, for a key with an atom. 1 = the value is in *outVal, CH_ELEM_CACHED = the same, from a
 * cache of the VM, 3 = a JS getter is in *outVal, 0 = call ops.getElem. `cached` as in ch_get_prop_uncached. */
#define CH_ELEM_CACHED 2
static CH_NOINLINE int ch_get_elem_by_atom(const ChVmState *vm, const uint8_t *cage, uint64_t obj, uint64_t key, int cached, uint64_t *outVal) {
    const uint32_t atom = ch_elem_key_atom(vm, cage, obj, key);
    if (atom == 0u) return ch_get_elem_uncached(vm, cage, obj, key, outVal);
    const int hit = ch_mega_get_fast(vm, cage, obj, atom, outVal, NULL);
    if (hit == 1) return CH_ELEM_CACHED;
    if (hit == 3) return 3;
    if (ch_interp_absent_cache_hit(vm, cage, obj, atom)) {
        *outVal = CH_ETAG_UNDEFINED;
        return CH_ELEM_CACHED;
    }
    if (ch_private_key_bits(cage, key) != 0u) return ch_private_get(vm, obj, key, outVal);
    const int plainHit = ch_plain_get_prop_cached((ChVmState *)vm, cage, obj, atom, NULL, cached, outVal);
    if (plainHit != 0) {
        if (plainHit == 1 && cached && ch_is_string(key)) {
            ch_record_byval_get((ChVmState *)vm, obj, key, atom);
            return CH_ELEM_CACHED;
        }
        return plainHit;
    }
    return ch_get_prop_uncached(vm, cage, obj, atom, cached, outVal);
}

/* Frame push for a JS getter or setter (`target` is the JS callable unpacked from ChAccessorCell)
 * whose function is a plain closure (ch_interp_plain_call_target), with `this` = recv. A getter
 * (val NULL) has no arguments and returns into register dst. A setter has the one argument *val,
 * and its result goes to the first register after the caller's registers, which nothing uses once
 * the frame returns. Returns the new frame (not yet active), or NULL when the Swift path must run. */
static __attribute__((noinline)) ChCallFrame *ch_interp_accessor_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint64_t target, uint64_t recv, const uint64_t *val, uint32_t dst) {
    if (vm->hasFuelLimit != 0 && vm->fuelBudgetLeft <= 1) return NULL;
    const uint32_t calleeFnId = ch_interp_plain_call_target(vm, fp, ip, target);
    if (calleeFnId == UINT32_MAX) return NULL;
    const uint32_t numRegs = vm->funcs[fp->fnId].numRegs;
    uint64_t *base = fp->regs + numRegs;
    if (fp + 1 >= vm->frameEnd || base + 1 >= vm->regEnd) return NULL;
    uint32_t n = 0;
    if (val != NULL) {
        if (numRegs > 255u) return NULL;
        base[0] = *val;
        n = 1;
        dst = numRegs;
    }
    ChCallFrame *nxt = ch_interp_finish_arg_frame(vm, fp, ip, ics, ch_as_ptr(target), calleeFnId, base, n, recv, dst);
    if (nxt != NULL && __builtin_expect(vm->hasFuelLimit != 0, 0)) {
        vm->fuelSpent++;
        vm->fuelBudgetLeft--;
    }
    return nxt;
}

/* Frame push for Function.prototype.apply / call or Reflect.apply (`callee`, a native function
 * with that fast kind) when the target is a plain closure (ch_interp_plain_call_target) and
 * ch_interp_list_elems accepts the argument list. The arguments go right after the caller's
 * registers (see ch_interp_finish_arg_frame). Returns the new frame (not yet active), or NULL when
 * the Swift path must run. No allocation. */
static __attribute__((noinline)) ChCallFrame *ch_interp_apply_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint32_t dst) {
    if (vm->hasFuelLimit != 0 && vm->fuelBudgetLeft <= 1) return NULL;
    uint64_t target, thisArg, list;
    const uint64_t *raw;
    uint32_t rawN;
    if (!ch_interp_apply_parts(kind, thisVal, args, argc, &target, &thisArg, &list, &raw, &rawN)) return NULL;
    const uint32_t calleeFnId = ch_interp_plain_call_target(vm, fp, ip, target);
    if (calleeFnId == UINT32_MAX) return NULL;
    const ChFuncMeta *fm = &vm->funcs[fp->fnId];
    uint64_t *base = fp->regs + fm->numRegs;
    if (fp + 1 >= vm->frameEnd || base >= vm->regEnd) return NULL;
    const size_t room = (size_t)(vm->regEnd - base);
    const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
    uint32_t n;
    if (raw != NULL) {
        if (rawN > cap) return NULL;
        n = rawN;
        for (uint32_t i = 0; i < n; i++) base[i] = raw[i];
    } else if (!ch_interp_list_elems(vm, list, base, cap, &n)) {
        return NULL;
    }
    ChCallFrame *nxt = ch_interp_finish_arg_frame(vm, fp, ip, ics, ch_as_ptr(target), calleeFnId, base, n, thisArg, dst);
    if (nxt != NULL && __builtin_expect(vm->hasFuelLimit != 0, 0)) {
        vm->fuelSpent++;
        vm->fuelBudgetLeft--;
    }
    return nxt;
}

/* Frame push for a call of the bound function at fnOff (CH_NATIVE_FAST_BOUND) when its own-property
 * object still has vm->boundFnShape and its target is a plain closure
 * (ch_interp_plain_call_target): the bound arguments, then `args`, go right after the caller's
 * registers (see ch_interp_finish_arg_frame), and `this` is the bound this. `args` are caller
 * registers, below that area. Returns the new frame (not yet active), or NULL when the Swift path
 * must run. No allocation. */
static __attribute__((noinline)) ChCallFrame *ch_interp_bound_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, uint32_t fnOff, const uint64_t *args, uint32_t argc, uint32_t dst) {
    if ((vm->hasFuelLimit != 0 && vm->fuelBudgetLeft <= 1) || vm->boundFnShape == 0) return NULL;
    const uint8_t *cage = vm->cageBase;
    uint32_t propsOff;
    memcpy(&propsOff, cage + fnOff + offsetof(ChNativeFnCell, hostId), sizeof(propsOff));
    if (propsOff == 0) return NULL;
    ChCellHeader ph;
    memcpy(&ph, cage + propsOff, sizeof(ph));
    if (ph.kind != CH_CELL_OBJECT || ph.extra != vm->boundFnShape || ph.aux <= CH_BOUND_SLOT_ARGS) return NULL;
    uint32_t sv[3];
    memcpy(sv, cage + propsOff + sizeof(ChObjectCell), sizeof(sv));
    const uint64_t target = ch_unpack_sv(cage, sv[CH_BOUND_SLOT_TARGET]);
    const uint32_t calleeFnId = ch_interp_plain_call_target(vm, fp, ip, target);
    if (calleeFnId == UINT32_MAX) return NULL;
    const ChFuncMeta *fm = &vm->funcs[fp->fnId];
    uint64_t *base = fp->regs + fm->numRegs;
    if (fp + 1 >= vm->frameEnd || base >= vm->regEnd) return NULL;
    const size_t room = (size_t)(vm->regEnd - base);
    const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
    uint32_t nb;
    if (!ch_interp_list_elems(vm, ch_unpack_sv(cage, sv[CH_BOUND_SLOT_ARGS]), base, cap, &nb)) return NULL;
    if (argc > cap - nb) return NULL;
    for (uint32_t i = 0; i < argc; i++) base[nb + i] = args[i];
    ChCallFrame *nxt = ch_interp_finish_arg_frame(vm, fp, ip, ics, ch_as_ptr(target), calleeFnId, base, nb + argc,
                                                  ch_unpack_sv(cage, sv[CH_BOUND_SLOT_THIS]), dst);
    if (nxt != NULL && __builtin_expect(vm->hasFuelLimit != 0, 0)) {
        vm->fuelSpent++;
        vm->fuelBudgetLeft--;
    }
    return nxt;
}

/* Frame push for `new F(...)` (CONSTRUCT, word `w`) when F is a constructor closure in the active
 * realm without AOT code: the same steps as JSVM.constructValue. For a base constructor whose
 * `prototype` object already exists (ChClosureCell.env != 0), it allocates the new object (8 inline
 * slots, proto = F.prototype) as `this`. A derived class constructor gets `this` = undefined: its
 * code keeps its own `this` register, which super() fills in. The frame has the copied arguments
 * and newTarget = F. L_ret treats a non-entry frame with newTarget set as a construct frame (see
 * L_ret_construct). Returns the new frame (not yet active), or NULL when the Swift path must run:
 * other callees, an exhausted fuel limit, no stack space, or an allocation failure.
 * Out of line, so the code does not change register allocation in the dispatch loop. */
static __attribute__((noinline)) ChCallFrame *ch_interp_construct_frame(ChVmState *vm, ChCallFrame *fp, uint64_t *regs, const uint32_t *ip, ChPic4 *ics, uint32_t w) {
    const uint32_t dst = A_OF(w);
    const uint32_t calleeReg = B_OF(w);
    const uint32_t argc = C_OF(w);
    uint8_t *cage = vm->cageBase;
    uint64_t callee = regs[calleeReg];
    if (!ch_is_closure(callee) || (vm->hasFuelLimit != 0 && vm->fuelBudgetLeft <= 1)) return NULL;
    uint32_t clOff = ch_as_ptr(callee);
    if (clOff == 0) return NULL;
    ChClosureCell cl;
    memcpy(&cl, cage + clOff, sizeof(cl));
    if ((cl.header.flags & CH_FLAG_NON_CTOR) != 0) return NULL;
    if (cl.env == 0 && (cl.header.flags & CH_FLAG_CLASS_CTOR) == 0) return NULL;
    const uint32_t calleeFnId = ch_interp_prepare_closure_target(vm, fp, ip, clOff, CH_FLAG_NON_CTOR, 0);
    if (calleeFnId == UINT32_MAX) return NULL;
    const ChFuncMeta *fm = &vm->funcs[fp->fnId];
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    const int derived = (cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0;
    if (!derived && cl.env == 0) return NULL;
    ChCallFrame *nxt = fp + 1;
    uint64_t *newRegs = regs + fm->numRegs;
    const uint32_t calleeRegs = cfm->numRegs;
    if (nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd) return NULL;

    /* The callee is new.target here; its hint is even (8 or a multiple of 4). */
    const uint32_t cap = derived ? 0u : ch_ctor_inline_cap(vm, cfm, clOff);
    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
    uint32_t objOff = vm->nurseryPtr;
    if (derived) {
        objOff = 0;
    } else if (__builtin_expect(vm->gcStress == 0 && objOff + objSize <= vm->nurseryEnd, 1)) {
        /* Nursery bump allocation: no GC, so nothing moves before the frame roots the object. */
        vm->nurseryPtr = objOff + objSize;
        ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, cl.env };
        memcpy(cage + objOff, &oc, sizeof(oc));
        ch_fill_undefined_slots(cage + objOff + sizeof(ChObjectCell), cap);
    } else {
        /* Swift allocation (a full nursery, or gcStress). It can run a GC, which moves F and
         * F.prototype, so read them again from the register (a GC root), then set the proto. */
        ch_sync_before_slow(vm, fp, ip);
        uint64_t objVal = CH_ETAG_UNDEFINED;
        if (vm->ops.newObject(vm, cap, &objVal) != CH_DISPATCH_OK) return NULL;
        cage = vm->cageBase;
        objOff = ch_as_ptr(objVal);
        callee = regs[calleeReg];
        clOff = ch_as_ptr(callee);
        memcpy(&cl, cage + clOff, sizeof(cl));
        memcpy(cage + objOff + offsetof(ChObjectCell, proto), &cl.env, sizeof(cl.env));
        ChCellHeader protoHdr;
        memcpy(&protoHdr, cage + cl.env, sizeof(protoHdr));
        ch_check_write_barrier(vm, objOff, cl.env | (protoHdr.kind == CH_CELL_CLOSURE ? CH_STAG_CLOSURE : CH_STAG_OBJECT));
    }

    const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
    const uint64_t *argSrc = &regs[calleeReg + 1];
    for (uint32_t i = 0; i < copyCount; i++) {
        newRegs[i] = argSrc[i];
    }
    ch_fill_undefined_regs(newRegs + copyCount, calleeRegs - copyCount);
    nxt->savedIp = ip;
    nxt->savedIcs = ics;
    nxt->regs = newRegs;
    nxt->argPtr = argSrc;
    nxt->thisVal = derived ? CH_ETAG_UNDEFINED : (CH_PTAG_OBJECT | (uint64_t)objOff);
    nxt->newTarget = callee;
    ch_frame_store_ids(nxt, calleeFnId, clOff);
    ch_frame_store_argc_dst(nxt, argc, (uint8_t)dst);
    if (__builtin_expect(vm->hasFuelLimit != 0, 0)) {
        vm->fuelSpent++;
        vm->fuelBudgetLeft--;
    }
    return nxt;
}

/* Frame push for Reflect.construct(target, argumentsList, newTarget) (CH_NATIVE_FAST_REFLECT_CONSTRUCT)
 * when target is a closure that ch_interp_construct_frame would accept (its own `prototype` object
 * need not exist), newTarget is a constructor closure whose `prototype` object exists
 * (ChClosureCell.env), and ch_interp_list_elems accepts argumentsList. The same steps as the Swift
 * Reflect.construct and JSVM.constructValue: the new object (8 inline slots) has
 * proto = newTarget.prototype, the list elements go right after the caller's registers (see
 * ch_interp_finish_arg_frame), and the new frame is a construct frame with `this` = the new object
 * and newTarget. With `direct` set, the call is __ch_construct_args(target, newTarget, ...args)
 * (CH_NATIVE_FAST_CONSTRUCT_ARGS) and the arguments are args[2...] in place of a list. `args` are
 * caller registers, so a GC keeps them current. Returns the new frame (not yet active), or NULL
 * when the Swift path must run. */
static __attribute__((noinline)) ChCallFrame *ch_interp_reflect_construct_frame(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, ChPic4 *ics, const uint64_t *args, uint32_t argc, uint32_t dst, int direct) {
    if ((vm->hasFuelLimit != 0 && vm->fuelBudgetLeft <= 1) || argc < 2 || (!direct && !ch_is_object(args[1]))) return NULL;
    uint8_t *cage = vm->cageBase;
    uint64_t target = args[0];
    uint64_t newTarget = direct ? args[1] : (argc >= 3 ? args[2] : target);
    if (!ch_is_closure(target) || !ch_is_closure(newTarget)) return NULL;
    ChClosureCell cl, nt;
    const uint32_t clOff = ch_as_ptr(target);
    const uint32_t ntOff = ch_as_ptr(newTarget);
    if (clOff == 0 || ntOff == 0) return NULL;
    memcpy(&cl, cage + clOff, sizeof(cl));
    memcpy(&nt, cage + ntOff, sizeof(nt));
    if ((cl.header.flags & CH_FLAG_NON_CTOR) != 0) return NULL;
    if ((nt.header.flags & CH_FLAG_NON_CTOR) != 0 || nt.env == 0) return NULL;
    const uint32_t calleeFnId = ch_interp_prepare_closure_target(vm, fp, ip, clOff, CH_FLAG_NON_CTOR, 0);
    if (calleeFnId == UINT32_MAX) return NULL;
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    const int derived = (cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0;
    uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (fp + 1 >= vm->frameEnd || base >= vm->regEnd) return NULL;

    const uint32_t ntDenseId = ch_resolve_dense_fn_id(vm, nt.header.extra);
    const uint32_t objCap = !derived && ntDenseId != UINT32_MAX ? ch_ctor_inline_cap(vm, &vm->funcs[ntDenseId], ntOff) : CH_CTOR_INLINE_DEFAULT;
    const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)objCap * 4u + 7u) & ~7u);
    uint32_t objOff = vm->nurseryPtr;
    if (derived) {
        /* A derived class constructor: no object; super() in its code makes one. */
        objOff = 0;
    } else if (__builtin_expect(vm->gcStress == 0 && objOff + objSize <= vm->nurseryEnd, 1)) {
        /* Nursery bump allocation: no GC, so nothing moves before the frame roots the object. */
        vm->nurseryPtr = objOff + objSize;
        ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)objCap, 0 }, 0, nt.env };
        memcpy(cage + objOff, &oc, sizeof(oc));
        ch_fill_undefined_slots(cage + objOff + sizeof(ChObjectCell), objCap);
    } else {
        /* Swift allocation (a full nursery, or gcStress). It can run a GC, which moves the
         * closures, so read them again from the caller registers, then set the proto. */
        ch_sync_before_slow(vm, fp, ip);
        uint64_t objVal = CH_ETAG_UNDEFINED;
        if (vm->ops.newObject(vm, objCap, &objVal) != CH_DISPATCH_OK) return NULL;
        cage = vm->cageBase;
        objOff = ch_as_ptr(objVal);
        target = args[0];
        newTarget = direct ? args[1] : (argc >= 3 ? args[2] : target);
        memcpy(&nt, cage + ch_as_ptr(newTarget), sizeof(nt));
        memcpy(cage + objOff + offsetof(ChObjectCell, proto), &nt.env, sizeof(nt.env));
        ChCellHeader protoHdr;
        memcpy(&protoHdr, cage + nt.env, sizeof(protoHdr));
        ch_check_write_barrier(vm, objOff, nt.env | (protoHdr.kind == CH_CELL_CLOSURE ? CH_STAG_CLOSURE : CH_STAG_OBJECT));
    }

    /* The list is read after the allocation: the elements sit in an area that no GC root covers
     * until the frame is active. */
    const size_t room = (size_t)(vm->regEnd - base);
    const uint32_t cap = room < 4096u ? (uint32_t)room : 4096u;
    uint32_t n;
    if (direct == 2) {
        n = fp->argc;
        if (n > cap || (n > 0 && fp->argPtr == NULL)) return NULL;
        for (uint32_t i = 0; i < n; i++) base[i] = fp->argPtr[i];
    } else if (direct) {
        n = argc - 2u;
        if (n > cap) return NULL;
        for (uint32_t i = 0; i < n; i++) base[i] = args[2u + i];
    } else if (!ch_interp_list_elems(vm, args[1], base, cap, &n)) {
        return NULL;
    }
    ChCallFrame *nxt = ch_interp_finish_arg_frame(vm, fp, ip, ics, ch_as_ptr(target), calleeFnId, base, n,
                                                  derived ? CH_ETAG_UNDEFINED : (CH_PTAG_OBJECT | (uint64_t)objOff), dst);
    if (nxt != NULL) {
        nxt->newTarget = newTarget;
        if (__builtin_expect(vm->hasFuelLimit != 0, 0)) {
            vm->fuelSpent++;
            vm->fuelBudgetLeft--;
        }
    }
    return nxt;
}

/* The value of LOAD_IMM's immediate k: 0 undefined, 1 null, 2 false, 3 true, 4 the hole marker, and
 * undefined for any other k. */
static inline __attribute__((always_inline)) uint64_t ch_interp_imm_value(uint32_t k) {
    static const uint64_t vals[8] = { CH_ETAG_UNDEFINED, CH_ETAG_NULL, CH_ETAG_FALSE, CH_ETAG_TRUE, CH_ETAG_EMPTY,
                                      CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED };
    return vals[k & 7u];
}

#include "PureFunctions.h"
#include "ArraySort.h"

/* a === b with no calls: numbers by value, strings by contents, BigInts by value, and every other
 * value by identity (the same cases as L_strict_eq). */
static inline __attribute__((always_inline)) int ch_interp_strict_eq(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (__builtin_expect(ch_is_number(a) && ch_is_number(b), 1)) return ch_u64_to_f64(a) == ch_u64_to_f64(b);
    if (a == b) return 1;
    if (ch_is_string(a) && ch_is_string(b)) return ch_str_eq_fast(cage, a, b);
    if (ch_is_cell(a) && ch_is_cell(b)) return ch_bigint_eq_fast(cage, a, b);
    return 0;
}

/* The appends of L_array_push. `w` is the ARRAY_PUSH or array item word (see
 * CH_XOP_KI_ARRAY_PUSH) at ip[-1]; for an item, `ip` points at its ARRAY_PUSH. The run appends the
 * value to a packed array with free capacity, then the items and ARRAY_PUSHes that directly follow
 * on the same array register, and writes the length once at the end. Nothing in the run
 * allocates, so the array and its storage stay in place. A value that the run does not take ends
 * it: a number that needs a heap double (or a non-number for a double array), a hole, a pointer
 * into old-gen storage that is not remembered (it needs the write barrier), or a full storage.
 * Returns the number of words consumed after `ip`, shifted left by one. Bit 0 is set when the run
 * ended at an instruction that it does not continue with, which the caller dispatches. Bit 0 is
 * clear when the instruction at ip[-1] (with `ip` advanced) must run canonically; the register
 * writes of the instructions before it are done. It is out of line to keep register pressure in
 * chamois_dispatch_run low. */
/* Classifies the next instruction at `ip[0]` for `ch_interp_array_run`:
 * 0..4 = fused CH_XOP_*_ARRAY_PUSH or unfused LOAD_INT/LOAD_CONST/MOVE/LOAD_IMM/LOAD_STR + ARRAY_PUSH,
 * 5 = standalone CH_OP_ARRAY_PUSH on `arrReg`, 6 = end of run.
 * Reading `ip[1]` when `op` is a non-terminator is always in bounds: Warm code has 2 zero sentinel
 * words after `codeLen`, and Cold mapped code only enters Tier 1 when it ends with RET/THROW/JMP. */
static inline uint32_t ch_array_run_next_kind(const uint32_t *ip, uint32_t arrReg, uint32_t nw) {
    const uint32_t op = OP_OF(nw);
    const uint32_t fk = op - CH_XOP_KI_ARRAY_PUSH;
    if (fk < 5u) return A_OF(ip[1]) == arrReg ? fk : 6u;
    if (op == CH_OP_ARRAY_PUSH) return A_OF(nw) == arrReg ? 5u : 6u;
    uint32_t uk;
    switch (op) {
        case CH_OP_LOAD_INT:   uk = 0u; break;
        case CH_OP_LOAD_CONST: uk = 1u; break;
        case CH_OP_MOVE:       uk = 2u; break;
        case CH_OP_LOAD_IMM:   uk = 3u; break;
        case CH_OP_LOAD_STR:   uk = 4u; break;
        default: return 6u;
    }
    const uint32_t w2 = ip[1];
    if (OP_OF(w2) == CH_OP_ARRAY_PUSH && A_OF(w2) == arrReg && B_OF(w2) == A_OF(nw) && A_OF(nw) != arrReg) {
        return uk;
    }
    return 6u;
}

static __attribute__((noinline)) uint32_t ch_interp_array_run(uint8_t *cage, uint32_t barrierLimit, uint64_t *regs, const uint32_t *ip,
                                                             uint32_t w, const ChFuncMeta *fm) {
    const uint32_t *const ip0 = ip;
    uint32_t kind = OP_OF(w) - CH_XOP_KI_ARRAY_PUSH; /* 5 or more for ARRAY_PUSH */
    const uint32_t arrReg = kind < 5u ? A_OF(ip[0]) : A_OF(w);
    const uint64_t arrVal = regs[arrReg];
    if (__builtin_expect(!ch_is_object(arrVal), 0)) return 0;
    const uint32_t off = ch_as_ptr(arrVal);
    if (__builtin_expect(off == 0, 0)) return 0;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || ac.storage == 0, 0)) return 0;
    const uint32_t st = ac.storage;
    ChCellHeader sh;
    memcpy(&sh, cage + st, sizeof(sh));
    const uint32_t cap = sh.extra;
    const uint32_t len0 = ac.header.extra;
    uint32_t len = len0;
    uint32_t done = 0;
    if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
        const int ptrNeedsBarrier = (sh.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN;
        uint8_t *const elems = cage + st + sizeof(ChSmallValueArrayCell);
        for (;;) {
            if (__builtin_expect(len >= cap, 0)) break;
            uint64_t v;
            uint32_t sv;
            if (kind == 0u) {
                /* LOAD_INT: an int16, always in the SMI range. */
                const int32_t k = SBX_OF(w);
                v = ch_f64_to_u64_nonan((double)k);
                sv = ((uint32_t)k << 3) | CH_STAG_SMI;
            } else {
                if (kind == 1u) {
                    v = ch_f64_to_u64(fm->consts[BX_OF(w)]);
                } else if (kind == 3u) {
                    /* LOAD_IMM: undefined, null, false, true (the hole and unknown codes take
                     * L_load_imm). */
                    static const uint64_t immVals[4] = { CH_ETAG_UNDEFINED, CH_ETAG_NULL, CH_ETAG_FALSE, CH_ETAG_TRUE };
                    const uint32_t k = B_OF(w);
                    if (__builtin_expect(k > 3u, 0)) break;
                    v = immVals[k];
                } else if (kind == 4u) {
                    const uint32_t idx = BX_OF(w);
                    if (__builtin_expect(fm->strPool == NULL || idx >= fm->numStrings, 0)) break;
                    v = fm->strPool[idx];
                    if (__builtin_expect(v == 0u, 0)) break;
                } else {
                    /* MOVE and ARRAY_PUSH: the value is the B register. */
                    v = regs[B_OF(w)];
                }
                if (__builtin_expect(!ch_interp_pack_sv_noalloc(v, &sv), 0)) break;
                if (__builtin_expect(ptrNeedsBarrier && ch_sv_is_barrier_ptr(barrierLimit, sv), 0)) break;
            }
            memcpy(elems + (size_t)len * 4u, &sv, 4);
            len++;
            if (kind < 5u) {
                regs[A_OF(w)] = v;
                ip++;
            }
            const uint32_t nw = ip[0];
            const uint32_t nk = ch_array_run_next_kind(ip, arrReg, nw);
            if (nk >= 6u) {
                done = 1;
                break;
            }
            kind = nk;
            w = nw;
            ip++;
        }
    } else if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint8_t *const elems = cage + st + sizeof(ChDoubleArrayCell);
        for (;;) {
            if (__builtin_expect(len >= cap, 0)) break;
            uint64_t v;
            if (kind == 0u) {
                v = ch_f64_to_u64_nonan((double)SBX_OF(w));
            } else if (kind == 1u) {
                v = ch_f64_to_u64(fm->consts[BX_OF(w)]);
            } else if (kind == 2u || kind >= 5u) {
                v = regs[B_OF(w)];
                if (__builtin_expect(!ch_is_number(v), 0)) break;
            } else {
                break;
            }
            memcpy(elems + (size_t)len * 8u, &v, 8);
            len++;
            if (kind < 5u) {
                regs[A_OF(w)] = v;
                ip++;
            }
            const uint32_t nw = ip[0];
            const uint32_t nk = ch_array_run_next_kind(ip, arrReg, nw);
            if (nk >= 6u) {
                done = 1;
                break;
            }
            kind = nk;
            w = nw;
            ip++;
        }
    }
    if (len != len0) {
        memcpy(cage + off + offsetof(ChCellHeader, extra), &len, 4);
        memcpy(cage + st + offsetof(ChSmallValueArrayCell, len), &len, 4);
    }
    /* If we bailed on an unfused Cold-tier LOAD_star/MOVE item (already stepped past via ip++),
     * rewind `ip` by 1 and set done=1 so the dispatch loop executes that canonical instruction. */
    if (done == 0 && OP_OF(w) < CH_XOP_KI_ARRAY_PUSH && OP_OF(w) != CH_OP_ARRAY_PUSH) {
        ip--;
        done = 1;
    }
    return ((uint32_t)(ip - ip0) << 1) | done;
}

/* One ARRAY_PUSH whose value is not from the instruction before it (that is ch_interp_array_run), for
 * storage with free space. Returns 0, with nothing changed, when ch_interp_array_push_slow must run. */
static inline __attribute__((always_inline)) int ch_interp_array_push_one(uint8_t *cage, uint32_t barrierLimit, uint64_t arr, uint64_t v) {
    const uint32_t off = ch_as_ptr(arr);
    if (__builtin_expect(!ch_is_object(arr) || off == 0u, 0)) return 0;
    ChArrayCell ac;
    ChSmallValueArrayCell st;
    memcpy(&ac, cage + off, sizeof(ac));
    if (__builtin_expect(ac.header.kind != CH_CELL_ARRAY || ac.storage == 0u, 0)) return 0;
    memcpy(&st, cage + ac.storage, sizeof(st));
    const uint32_t len = ac.header.extra;
    if (__builtin_expect(len >= st.header.extra, 0)) return 0;
    uint8_t *const el = cage + ac.storage + sizeof(st);
    if (__builtin_expect(ac.header.aux == CH_ELEM_PACKED_SV, 1)) {
        uint32_t sv;
        if (__builtin_expect(!ch_interp_pack_sv_noalloc(v, &sv), 0)) return 0;
        if (__builtin_expect((st.header.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(barrierLimit, sv), 0)) return 0;
        memcpy(el + (size_t)len * 4u, &sv, 4);
    } else {
        if (__builtin_expect(ac.header.aux != CH_ELEM_PACKED_DOUBLE || !ch_is_number(v), 0)) return 0;
        memcpy(el + (size_t)len * 8u, &v, 8);
    }
    const uint32_t newLen = len + 1u;
    memcpy(cage + off + offsetof(ChCellHeader, extra), &newLen, 4);
    memcpy(cage + ac.storage + offsetof(ChSmallValueArrayCell, len), &newLen, 4);
    return 1;
}

/* ARRAY_PUSH that needs a heap double, the write barrier, or larger storage. Returns 0, with nothing
 * changed, when Swift must run. */
static CH_NOINLINE int ch_interp_array_push_slow(ChVmState *vm, uint64_t arr, uint64_t v) {
    uint64_t len;
    return ch_array_push_fast(vm, arr, v) || ch_try_array_append_fast(vm, vm->cageBase, arr, v, &len);
}

/* Cold helper: resolves a CH_LEAF_CTOR_SET_PROPS (or single-prop setter ctor) into a cached
 * ChCtorPlanEntry keyed by (fnId, protoOff, picEpoch, cap) so steady-state construction skips
 * bytecode decoding and per-property PIC probing. Returns NULL if any IC is cold or mismatched. */
static CH_NOINLINE CH_COLD const ChCtorPlanEntry *ch_interp_build_ctor_plan(
    ChVmState *vm,
    const uint8_t *cage,
    const ChFuncMeta *cfm,
    uint32_t fnId,
    uint32_t protoOff,
    uint32_t cap
) {
    if (cfm == NULL || cfm->code == NULL || cfm->ics == NULL) return NULL;
    const uint32_t *const code = cfm->code;
    const uint32_t len = cfm->codeLen;
    const ChPic4 *const cics = cfm->ics;
    const uint32_t epoch = vm->picEpoch;
    const uint32_t addProtoKE = (epoch << 8) | CH_PIC_ADD_INLINE_PROTO;
    const uint32_t ownKE = (epoch << 8) | CH_PIC_OWN_INLINE;

    ChCtorPlanEntry tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.fnId = fnId;
    tmp.protoOff = protoOff;
    tmp.epoch = epoch;
    tmp.cap = (uint16_t)cap;

    uint32_t pc = 1u;
    uint32_t falsyParamMask = 0u;
    uint32_t count = 1u;
    if (cfm->leafKind == CH_LEAF_CTOR_SET_PROPS) {
        count = (uint32_t)cfm->leafAux;
        if (count == 0u || count > CH_CTOR_PLAN_MAX_PROPS) return NULL;
        while (pc + 2u <= len &&
               OP_OF(code[pc]) == CH_OP_JMP_TRUE && A_OF(code[pc]) < 8u && SBX_OF(code[pc]) == 1 &&
               OP_OF(code[pc + 1u]) == CH_OP_LOAD_INT && A_OF(code[pc + 1u]) == A_OF(code[pc]) &&
               SBX_OF(code[pc + 1u]) == 0) {
            falsyParamMask |= (1u << A_OF(code[pc]));
            pc += 2u;
        }
    } else if (cfm->leafKind != CH_LEAF_THIS_SET_PROP_ARG0 && cfm->leafKind != CH_LEAF_THIS_SET_PROP_IMM) {
        return NULL;
    }

    uint32_t shape = 0u;
    uint8_t contiguous = 1u;
    for (uint32_t idx = 0u; idx < count; idx++) {
        if (pc >= len) return NULL;
        const uint32_t wi = code[pc];
        const uint32_t opi = OP_OF(wi);
        uint32_t icIdx = 0u;
        uint8_t sKind = 0u;
        int16_t sVal = 0;
        if (opi == CH_OP_SET_PROP) {
            if (pc + 2u > len) return NULL;
            const uint8_t pIdx = B_OF(wi);
            sKind = (pIdx < 8u && (falsyParamMask & (1u << pIdx)) != 0u) ? 1u : 0u;
            sVal = (int16_t)pIdx;
            icIdx = code[pc + 1u] >> 16;
            pc += 2u;
        } else if (opi == CH_OP_LOAD_INT || opi == CH_XOP_KI_SET_PROP) {
            if (pc + 3u > len) return NULL;
            sKind = 2u;
            sVal = SBX_OF(wi);
            icIdx = code[pc + 2u] >> 16;
            pc += 3u;
        } else if (opi == CH_OP_LOAD_IMM || opi == CH_XOP_IMM_SET_PROP) {
            if (pc + 3u > len) return NULL;
            sKind = 3u;
            sVal = (int16_t)B_OF(wi);
            icIdx = code[pc + 2u] >> 16;
            pc += 3u;
        } else if (opi == CH_OP_JMP_FALSE && pc + 6u <= len) {
            const uint8_t pIdx = A_OF(wi);
            sKind = 1u;
            sVal = (int16_t)pIdx;
            icIdx = code[pc + 5u] >> 16;
            pc += 6u;
        } else {
            return NULL;
        }
        if (icIdx >= cfm->numIcs) return NULL;
        const ChPicEntry *e0 = &cics[icIdx].entries[0];
        if (e0->shapeId != shape) {
            e0 = ch_interp_set_scan(&cics[icIdx], shape);
            if (e0 == NULL) return NULL;
        }
        const uint32_t ke = e0->kindEpoch;
        uint32_t slot, newShape;
        if (ke == addProtoKE) {
            if (protoOff != e0->aux) return NULL;
            slot = CH_PIC_ADD_PROTO_SLOT(e0->slot);
            newShape = CH_PIC_ADD_PROTO_SHAPE(e0->slot);
        } else if (ke == ownKE) {
            slot = e0->slot;
            newShape = shape;
        } else {
            return NULL;
        }
        if (slot >= cap || slot > 255u || CH_SHAPE_IS_DICT(newShape)) return NULL;
        if (slot != idx) contiguous = 0u;
        tmp.slots[idx] = (uint8_t)slot;
        tmp.srcKind[idx] = sKind;
        tmp.srcVal[idx] = sVal;
        shape = newShape;
    }
    if (protoOff != 0u && (cage[protoOff + offsetof(ChCellHeader, flags)] & CH_FLAG_OLD_GEN) == 0u) {
        vm->hasNurseryMethodInPIC = 1u;
    }
    tmp.finalShape = shape;
    tmp.count = (uint8_t)count;
    tmp.contiguous = contiguous;
    const uint32_t cidx = ((protoOff >> 3) ^ fnId) & (CH_CTOR_PLAN_CACHE_SIZE - 1u);
    vm->ctorPlanCache[cidx] = tmp;
    return &vm->ctorPlanCache[cidx];
}

#if CH_HAVE_TAIL_DISPATCH
#include "DispatchTail.h"
#else
static int32_t chamois_dispatch_run_impl(
    ChVmState *vm, ChCallFrame *entryFp, ChCallFrame *startFp,
    const uint32_t *startIp, uint64_t *outRet
) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    ChCallFrame *prevEntry = vm->entryFp;
    vm->entryFp = entryFp;

    ChCallFrame *fp = startFp;
    vm->fp = fp;
    ChFuncMeta *fm = &vm->funcs[fp->fnId];
    const uint32_t *ip = startIp;
    uint64_t *regs = fp->regs;
    ChPic4 *ics = fm->ics;
    uint8_t *cage = vm->cageBase;
    /* The result of an iterator step, for L_x_iter_step_finish. */
    uint64_t stepVal = CH_ETAG_UNDEFINED, stepHow = CH_FOR_OF_NONE;
    int stepDone = 0;

    static const void *dispatchTable[CH_XOP_COUNT] = {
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
        [CH_OP_SWITCH_INT] = &&L_switch_int,
        [CH_OP_SWITCH_STR] = &&L_switch_str,
        [CH_OP_NEW_OBJ_BUF] = &&L_new_obj_buf,
        [CH_OP_NEW_ARR_BUF] = &&L_new_arr_buf,
        [CH_OP_TAIL_CALL] = &&L_tail_call,

        /* Interpreter-only fused opcodes (see chamois_interp_fuse). */
        [CH_XOP_LT_JF] = &&L_x_lt_jf,
        [CH_XOP_LE_JF] = &&L_x_le_jf,
        [CH_XOP_GT_JF] = &&L_x_gt_jf,
        [CH_XOP_GE_JF] = &&L_x_ge_jf,
        [CH_XOP_EQ_JF] = &&L_x_eq_jf,
        [CH_XOP_NEQ_JF] = &&L_x_neq_jf,
        [CH_XOP_STRICT_EQ_JF] = &&L_x_strict_eq_jf,
        [CH_XOP_STRICT_NEQ_JF] = &&L_x_strict_neq_jf,
        [CH_XOP_LT_JT] = &&L_x_lt_jt,
        [CH_XOP_LE_JT] = &&L_x_le_jt,
        [CH_XOP_GT_JT] = &&L_x_gt_jt,
        [CH_XOP_GE_JT] = &&L_x_ge_jt,
        [CH_XOP_EQ_JT] = &&L_x_eq_jt,
        [CH_XOP_NEQ_JT] = &&L_x_neq_jt,
        [CH_XOP_STRICT_EQ_JT] = &&L_x_strict_eq_jt,
        [CH_XOP_STRICT_NEQ_JT] = &&L_x_strict_neq_jt,
        [CH_XOP_INC_JMP] = &&L_x_inc_jmp,
        [CH_XOP_GET_PROP2] = &&L_x_get_prop2,
        [CH_XOP_ADD_MOVE] = &&L_x_add_move,
        [CH_XOP_SUB_MOVE] = &&L_x_sub_move,
        [CH_XOP_MUL_MOVE] = &&L_x_mul_move,
        [CH_XOP_KI_ADD] = &&L_x_ki_add,
        [CH_XOP_KI_SUB] = &&L_x_ki_sub,
        [CH_XOP_KI_MUL] = &&L_x_ki_mul,
        [CH_XOP_KI_BIT_AND] = &&L_x_ki_bit_and,
        [CH_XOP_KI_BIT_OR] = &&L_x_ki_bit_or,
        [CH_XOP_KI_BIT_XOR] = &&L_x_ki_bit_xor,
        [CH_XOP_KI_SHL] = &&L_x_ki_shl,
        [CH_XOP_KI_SHR] = &&L_x_ki_shr,
        [CH_XOP_KI_USHR] = &&L_x_ki_ushr,
        [CH_XOP_KC_ADD] = &&L_x_kc_add,
        [CH_XOP_KC_SUB] = &&L_x_kc_sub,
        [CH_XOP_KC_MUL] = &&L_x_kc_mul,
        [CH_XOP_KC_BIT_AND] = &&L_x_kc_bit_and,
        [CH_XOP_KC_BIT_OR] = &&L_x_kc_bit_or,
        [CH_XOP_KC_BIT_XOR] = &&L_x_kc_bit_xor,
        [CH_XOP_KI_LT_JF] = &&L_x_ki_lt_jf,
        [CH_XOP_KI_LE_JF] = &&L_x_ki_le_jf,
        [CH_XOP_KI_GT_JF] = &&L_x_ki_gt_jf,
        [CH_XOP_KI_GE_JF] = &&L_x_ki_ge_jf,
        [CH_XOP_KI_EQ_JF] = &&L_x_ki_eq_jf,
        [CH_XOP_KI_NEQ_JF] = &&L_x_ki_neq_jf,
        [CH_XOP_KI_STRICT_EQ_JF] = &&L_x_ki_strict_eq_jf,
        [CH_XOP_KI_STRICT_NEQ_JF] = &&L_x_ki_strict_neq_jf,
        [CH_XOP_KC_LT_JF] = &&L_x_kc_lt_jf,
        [CH_XOP_KC_LE_JF] = &&L_x_kc_le_jf,
        [CH_XOP_KC_GT_JF] = &&L_x_kc_gt_jf,
        [CH_XOP_KC_GE_JF] = &&L_x_kc_ge_jf,
        [CH_XOP_KC_EQ_JF] = &&L_x_kc_eq_jf,
        [CH_XOP_KC_NEQ_JF] = &&L_x_kc_neq_jf,
        [CH_XOP_KC_STRICT_EQ_JF] = &&L_x_kc_strict_eq_jf,
        [CH_XOP_KC_STRICT_NEQ_JF] = &&L_x_kc_strict_neq_jf,
        [CH_XOP_KI_SET_PROP] = &&L_x_ki_set_prop,
        [CH_XOP_INC_LOOP_KI_LT] = &&L_x_inc_loop_ki_lt,
        [CH_XOP_INC_LOOP_KI_LE] = &&L_x_inc_loop_ki_le,
        [CH_XOP_INC_LOOP_KC_LT] = &&L_x_inc_loop_kc_lt,
        [CH_XOP_INC_LOOP_KC_LE] = &&L_x_inc_loop_kc_le,
        [CH_XOP_INC_LOOP_R_LT] = &&L_x_inc_loop_r_lt,
        [CH_XOP_INC_LOOP_R_LE] = &&L_x_inc_loop_r_le,
        [CH_XOP_INC_LOOP_LEN_LT] = &&L_x_inc_loop_len_lt,
        [CH_XOP_INC_LOOP_LEN_LE] = &&L_x_inc_loop_len_le,
        [CH_XOP_INC_LOOP_UPVAL_LT] = &&L_x_inc_loop_upval_lt,
        [CH_XOP_INC_LOOP_UPVAL_LE] = &&L_x_inc_loop_upval_le,
        [CH_XOP_MV_SET_PROP] = &&L_x_mv_set_prop,
        [CH_XOP_IMM_SET_PROP] = &&L_x_imm_set_prop,
        [CH_XOP_STR_SET_PROP] = &&L_x_str_set_prop,
        [CH_XOP_TYPEOF_IS] = &&L_x_typeof_is,
        [CH_XOP_TYPEOF_IS_JMP] = &&L_x_typeof_is,
        [CH_XOP_NEW_CLOSURE_UPVALS] = &&L_x_new_closure_upvals,
        [CH_XOP_ITER_STEP] = &&L_x_iter_step,
        [CH_XOP_ITER_STEP_IMM] = &&L_x_iter_step,
        [CH_XOP_ITER_STEP_NOT] = &&L_x_iter_step,
        [CH_XOP_ITER_MOVE3] = &&L_x_iter_moves,
        [CH_XOP_ITER_MOVE2] = &&L_x_iter_moves,
        [CH_XOP_LEAVE_TRY_JMP] = &&L_leave_try,
        [CH_XOP_FOR_OF_NEXT] = &&L_x_for_of_next,
        [CH_XOP_FOR_OF_START] = &&L_x_for_of_start,
        [CH_XOP_KI_STRICT_EQ_JT] = &&L_x_ki_strict_eq_jt,
        [CH_XOP_UPVAL_LOAD_CELL] = &&L_x_upval_load_cell,
        [CH_XOP_UPVAL_STORE_CELL] = &&L_x_upval_store_cell,
        [CH_XOP_UPVAL_STRICT_JMP] = &&L_get_upval,
        [CH_XOP_UPVAL_CELL_STRICT_JMP] = &&L_x_upval_load_cell,
        [CH_XOP_UPVAL_GET_ELEM] = &&L_get_upval,
        [CH_XOP_UPVAL_SET_ELEM] = &&L_get_upval,
        [CH_XOP_IMM_STRICT_JMP] = &&L_x_imm_strict_jmp,
        [CH_XOP_IMM_NULLISH_JMP] = &&L_x_imm_nullish_jmp,
        [CH_XOP_IMM_RET] = &&L_x_imm_ret,
        [CH_XOP_MOVE_RET] = &&L_x_move_ret,
        [CH_XOP_MOVE2] = &&L_x_move2,
        [CH_XOP_MOVE_CALL] = &&L_x_move_call,
        [CH_XOP_MOVE_CALL_METHOD] = &&L_x_move_call_method,
        [CH_XOP_KI_ARRAY_PUSH] = &&L_x_ki_array_push,
        [CH_XOP_KC_ARRAY_PUSH] = &&L_x_kc_array_push,
        [CH_XOP_MV_ARRAY_PUSH] = &&L_x_mv_array_push,
        [CH_XOP_IMM_ARRAY_PUSH] = &&L_x_imm_array_push,
        [CH_XOP_STR_ARRAY_PUSH] = &&L_x_str_array_push,
        [CH_XOP_KI_GET_ELEM] = &&L_x_ki_get_elem,
        [CH_XOP_INC_GET_ELEM] = &&L_x_inc_get_elem,
        [CH_XOP_POSTINC_GET_ELEM] = &&L_x_postinc_get_elem,
        [CH_XOP_DEC_KI_GE_JF] = &&L_x_dec_ki_ge_jf,
        [CH_XOP_DEC_KI_GT_JF] = &&L_x_dec_ki_gt_jf,
        [CH_XOP_JMP_DEC_LOOP_GE] = &&L_x_jmp_dec_loop_ge,
        [CH_XOP_JMP_DEC_LOOP_GT] = &&L_x_jmp_dec_loop_gt,
        [CH_XOP_THIS_GET_PROP] = &&L_x_this_get_prop,
        [CH_XOP_THIS_SET_PROP] = &&L_x_this_set_prop,
        [CH_XOP_THIS_CALL_METHOD] = &&L_x_this_call_method,
        [CH_XOP_GET_PROP_MEGA] = &&L_x_get_prop_mega,
        [CH_XOP_CALL_METHOD_MEGA] = &&L_x_call_method_mega,
        [CH_XOP_CALL_METHOD_JSI] = &&L_x_call_method_jsi,
        [CH_XOP_CALL_METHOD_BUILTIN] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_BUILTIN_DEAD] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_PROMISE_RESOLVE] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_MAP_GET] = &&L_x_call_method_map_get,
        [CH_XOP_CALL_METHOD_MAP_SET] = &&L_x_call_method_map_set,
        [CH_XOP_CALL_METHOD_WEAKMAP_GET] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_WEAKMAP_HAS] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_WEAKMAP_SET] = &&L_x_call_method_builtin,
        [CH_XOP_CALL_METHOD_STATIC] = &&L_x_call_method_static,
        [CH_XOP_CALL_METHOD_LEAF] = &&L_call_method,
        [CH_XOP_CALL_METHOD_LEAF_PROP] = &&L_call_method,
        [CH_XOP_CALL_METHOD_POLY] = &&L_call_method,
        [CH_XOP_CALL_BUILTIN] = &&L_x_call_builtin,
        [CH_XOP_CALL_ASYNC] = &&L_x_call_builtin,
        [CH_XOP_GET_ELEM_BYVAL] = &&L_x_get_elem_byval,
        [CH_XOP_GET_ELEM_TYPED] = &&L_get_elem,
        [CH_XOP_GET_ELEM_STR] = &&L_get_elem,
        [CH_XOP_GET_ELEM_SYMBOL] = &&L_get_elem,
        [CH_XOP_SET_ELEM_BYVAL] = &&L_x_set_elem_byval,
        [CH_XOP_SET_ELEM_SYMBOL] = &&L_set_elem,
        [CH_XOP_GET_PROP_PRIM] = &&L_x_get_prop_prim,
        [CH_XOP_GET_PROP_PROTO] = &&L_x_get_prop_proto,
        [CH_XOP_CALL_THIS_BUILTIN] = &&L_x_call_this_builtin,
        [CH_XOP_LOAD_LAZY_ARGS] = &&L_x_load_lazy_args,
        [CH_XOP_GET_LENGTH_ARGS] = &&L_x_get_length_args,
        [CH_XOP_GET_ELEM_ARGS] = &&L_x_get_elem_args,
        [CH_XOP_CALL_APPLY_LAZY_ARGS] = &&L_x_call_apply_lazy_args,
        [CH_XOP_INC_GET_ELEM_ADD] = &&L_x_inc_get_elem,
        [CH_XOP_GET_ELEM_ADD] = &&L_get_elem,
        [CH_XOP_GET_ELEM_KI_AND] = &&L_get_elem,
        [CH_XOP_POSTINC_GET_ELEM_KI_SHR] = &&L_x_postinc_get_elem,
        [CH_XOP_KI_AND_SHL] = &&L_x_ki_bit_and,
        [CH_XOP_KI_SHR_ADD] = &&L_x_ki_shr,
        [CH_XOP_KC_AND_SET_ELEM] = &&L_x_kc_bit_and,
        [CH_XOP_MUL_ADD] = &&L_mul,
        [CH_XOP_MUL_ADD_MUL] = &&L_mul,
        [CH_XOP_MUL2_ADD] = &&L_mul,
        [CH_XOP_SET_ELEM_MOVE] = &&L_set_elem,
        [CH_XOP_MOVE_GET_ELEM] = &&L_move,
        [CH_XOP_POSTINC] = &&L_move,
        [CH_XOP_GET_PROP_NULLISH_JMP] = &&L_get_prop,
        [CH_XOP_NEW_OBJECT_PROPS] = &&L_new_object,
        [CH_XOP_STEP_RESUME] = &&L_x_upval_load_cell,
        [CH_XOP_STEP_SAVE] = &&L_x_upval_store_cell,
        [CH_XOP_STEP_RESULT] = &&L_x_step_result,
        [CH_XOP_ADD_STR3] = &&L_add,
        [CH_XOP_GET_PROP2_ADD] = &&L_get_prop,
        [CH_XOP_GET_PROP2_SUB] = &&L_get_prop,
        [CH_XOP_GET_PROP2_MUL] = &&L_get_prop,
        [CH_XOP_GET_PROP_MUL] = &&L_get_prop,
        [CH_XOP_UNDEF_PROLOGUE] = &&L_x_undef_prologue,
        [CH_XOP_FUSE_ENTRY] = &&L_x_fuse_entry,
    };

    uint32_t w;
    uint8_t callDst = 0, callReg = 0, callArgStart = 0, callArgc = 0;
    uint64_t callCallee = CH_ETAG_UNDEFINED, callThis = CH_ETAG_UNDEFINED;
/* Each DISPATCH site keeps its own indirect branch. The empty asm takes a unique immediate
 * operand, so no two sites are identical and Clang's tail merging cannot fold the handlers'
 * `ldr/br` tails into one shared jump (which would make every handler share a single
 * branch-predictor entry). The asm template is empty, so it emits no instructions. */
#define DISPATCH() do { \
    w = *ip++; \
    const void *_target = dispatchTable[OP_OF(w)]; \
    __asm__("" : "+r"(_target) : "i"(__COUNTER__)); \
    goto *_target; \
} while (0)

/* Placed where a handler's inline fast path ends and its slow path starts. The empty asm makes
 * `w` and `ip` look like new values, so Clang recomputes operand fields in the slow path instead of
 * keeping the fast path's copies alive across slow-path calls. Those long-lived copies otherwise
 * take callee-saved registers and force extra register moves on the hot path. */
#define CH_SLOW_PATH_BARRIER() __asm__("" : "+r"(w), "+r"(ip))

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
    // @ref LLP 0001#source-positions-and-debugger-markers -- operand A != 0 is a debugger marker; fusion must not rewrite NOP
    if (__builtin_expect(A_OF(w) != 0u && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u, 0)) {
        const ptrdiff_t dbgPc = ip - fm->code;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_handle_debug_marker(vm, fp, ip, A_OF(w)));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ics = fm->ics;
        ip = fm->code + dbgPc;
    }
    DISPATCH();

L_load_const:
    /* Constants are pre-canonicalized at load/verify time so NaN checks are unnecessary. */
    regs[A_OF(w)] = ch_f64_to_u64_nonan(fm->consts[BX_OF(w)]);
    DISPATCH();

L_load_int:
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)SBX_OF(w));
    DISPATCH();

L_load_imm:
    regs[A_OF(w)] = ch_interp_imm_value(B_OF(w));
    DISPATCH();

L_load_str: {
    uint8_t a = A_OF(w);
    uint16_t idx = BX_OF(w);
    if (__builtin_expect(fm->strPool != NULL && idx < fm->numStrings, 1)) {
        uint64_t sv = fm->strPool[idx];
        if (__builtin_expect(sv != 0u, 1)) {
            regs[a] = sv;
            DISPATCH();
        }
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_interp_load_mapped_str(vm, fm, idx, &out)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.loadStr(vm, idx, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[a] = out;
    DISPATCH();
}

L_move:
    regs[A_OF(w)] = regs[B_OF(w)];
    DISPATCH();

L_add: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) + ch_u64_to_f64(rb));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    uint64_t out = CH_ETAG_UNDEFINED;
    if (ch_concat_str_fast(vm, lb, rb, &out)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    {
        double l, r;
        if ((ch_is_number(lb) || lb == CH_ETAG_FALSE || lb == CH_ETAG_NULL || lb == CH_ETAG_TRUE || lb == CH_ETAG_UNDEFINED) &&
            (ch_is_number(rb) || rb == CH_ETAG_FALSE || rb == CH_ETAG_NULL || rb == CH_ETAG_TRUE || rb == CH_ETAG_UNDEFINED)) {
            l = ch_is_number(lb) ? ch_u64_to_f64(lb) : (lb == CH_ETAG_TRUE ? 1.0 : (lb == CH_ETAG_UNDEFINED ? NAN : 0.0));
            r = ch_is_number(rb) ? ch_u64_to_f64(rb) : (rb == CH_ETAG_TRUE ? 1.0 : (rb == CH_ETAG_UNDEFINED ? NAN : 0.0));
            regs[A_OF(w)] = ch_f64_to_u64(l + r);
            DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.add(vm, lb, rb, &out));
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_sub: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) - ch_u64_to_f64(rb));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) * ch_u64_to_f64(rb));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    if ((ch_is_number(lb) || lb == CH_ETAG_FALSE || lb == CH_ETAG_NULL || lb == CH_ETAG_TRUE || lb == CH_ETAG_UNDEFINED) &&
        (ch_is_number(rb) || rb == CH_ETAG_FALSE || rb == CH_ETAG_NULL || rb == CH_ETAG_TRUE || rb == CH_ETAG_UNDEFINED)) {
        l = ch_is_number(lb) ? ch_u64_to_f64(lb) : (lb == CH_ETAG_TRUE ? 1.0 : (lb == CH_ETAG_UNDEFINED ? NAN : 0.0));
        r = ch_is_number(rb) ? ch_u64_to_f64(rb) : (rb == CH_ETAG_TRUE ? 1.0 : (rb == CH_ETAG_UNDEFINED ? NAN : 0.0));
        regs[A_OF(w)] = ch_f64_to_u64(l * r);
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
    HANDLE_STATUS(vm->ops.toNumber(vm, lb, &l));
    HANDLE_STATUS(vm->ops.toNumber(vm, regs[C_OF(w)], &r));
    regs[A_OF(w)] = ch_f64_to_u64(l * r);
    DISPATCH();
}

L_div: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = ch_box_arith_result(ch_u64_to_f64(lb) / ch_u64_to_f64(rb));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const double l = ch_u64_to_f64(lb), r = ch_u64_to_f64(rb);
            /* A dividend in [+0, 2^31) and a divisor in [1, 2^31), both integral: the integer
             * remainder is exact and gives fmod's result (a +0 or positive result, as the dividend
             * has no sign bit). */
            if ((lb >> 63) == 0 && l < 2147483648.0 && r >= 1.0 && r < 2147483648.0) {
                const int32_t li = (int32_t)l, ri = (int32_t)r;
                if ((double)li == l && (double)ri == r) {
                    regs[A_OF(w)] = ch_f64_to_u64((double)(li % ri));
                    DISPATCH();
                }
            }
            regs[A_OF(w)] = ch_f64_to_u64(fmod(l, r));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(li & ri));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(li | ri));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(li ^ ri));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((int32_t)((uint32_t)li << ((uint32_t)ri & 31u))));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)(li >> ((uint32_t)ri & 31u)));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb));
            const int32_t ri = ch_interp_to_i32(ch_u64_to_f64(rb));
            /* An int32 or uint32 result is never NaN, so it needs no canonicalization. */
            regs[A_OF(w)] = ch_f64_to_u64_nonan((double)((uint32_t)li >> ((uint32_t)ri & 31u)));
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    double l, r;
    {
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) < ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order < 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLt(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_le: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) <= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order <= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.compareLe(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_gt: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) > ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order > 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) >= ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    int32_t order;
    if (chamois_string_compare(vm, lb, rb, &order)) {
        regs[A_OF(w)] = order >= 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    {
        const int eq = ch_interp_loose_eq(cage, lb, rb);
        if (eq >= 0) {
            regs[A_OF(w)] = eq ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    DISPATCH();
}

L_neq: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
    {
        const int eq = ch_interp_loose_eq(cage, lb, rb);
        if (eq >= 0) {
            regs[A_OF(w)] = eq ? CH_ETAG_FALSE : CH_ETAG_TRUE;
            DISPATCH();
        }
    }
    ch_sync_before_slow(vm, fp, ip);
    int32_t cr = vm->ops.abstractEq(vm, lb, rb);
    if (__builtin_expect(cr < 0, 0)) { HANDLE_STATUS(CH_DISPATCH_THROW); }
    regs[A_OF(w)] = cr ? CH_ETAG_FALSE : CH_ETAG_TRUE;
    DISPATCH();
}

L_strict_eq: {
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) == ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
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
    {
        uint64_t lb = regs[B_OF(w)];
        uint64_t rb = regs[C_OF(w)];
        if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) {
            regs[A_OF(w)] = (ch_u64_to_f64(lb) != ch_u64_to_f64(rb)) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t lb = regs[B_OF(w)];
    uint64_t rb = regs[C_OF(w)];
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
    if (__builtin_expect(off < 0, 0)) {
        if (vm->hasFuelLimit) {
            vm->fuelSpent++;
            if (--vm->fuelBudgetLeft <= 0) {
                vm->entryFp = prevEntry;
                return CH_DISPATCH_BUDGET;
            }
        }
        ip += off;
        if (__builtin_expect(vm->debugFlags != 0u, 0)) {
            const ptrdiff_t dbgPc = ip - fm->code;
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(ch_handle_debug_event(vm, fp, ip, CH_DEBUG_EVENT_LOOP));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            ip = fm->code + dbgPc;
        }
        if (__builtin_expect((fm->pad0 & CH_FUNC_FLAG_COLD) != 0, 0) && ch_cold_backedge_promotes(vm, fm, fp->fnId)) {
            const ptrdiff_t targetPc = ip - fm->code;
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 1u));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            ip = fm->code + targetPc;
        }
        DISPATCH();
    }
    ip += off;
    DISPATCH();
}

L_jmp_false: {
    int16_t off = SBX_OF(w);
    uint64_t v = regs[A_OF(w)];
    /* TRUE and FALSE differ only in bit 0, so one compare classifies both booleans. */
    uint64_t boolBits = v ^ CH_ETAG_FALSE;
    if (__builtin_expect(boolBits <= 1u, 1) ? boolBits == 0 : !ch_inline_truthy(vm, v)) {
        if (__builtin_expect(off < 0, 0)) {
            if (vm->hasFuelLimit) {
                vm->fuelSpent++;
                if (--vm->fuelBudgetLeft <= 0) {
                    vm->entryFp = prevEntry;
                    return CH_DISPATCH_BUDGET;
                }
            }
            ip += off;
            if (__builtin_expect(vm->debugFlags != 0u, 0)) {
                const ptrdiff_t dbgPc = ip - fm->code;
                ch_sync_before_slow(vm, fp, ip);
                HANDLE_STATUS(ch_handle_debug_event(vm, fp, ip, CH_DEBUG_EVENT_LOOP));
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                ics = fm->ics;
                ip = fm->code + dbgPc;
            }
            if (__builtin_expect((fm->pad0 & CH_FUNC_FLAG_COLD) != 0, 0) && ch_cold_backedge_promotes(vm, fm, fp->fnId)) {
                const ptrdiff_t targetPc = ip - fm->code;
                ch_sync_before_slow(vm, fp, ip);
                HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 1u));
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                ics = fm->ics;
                ip = fm->code + targetPc;
            }
            DISPATCH();
        }
        ip += off;
    }
    DISPATCH();
}

L_jmp_true: {
    int16_t off = SBX_OF(w);
    uint64_t v = regs[A_OF(w)];
    uint64_t boolBits = v ^ CH_ETAG_FALSE;
    if (__builtin_expect(boolBits <= 1u, 1) ? boolBits != 0 : ch_inline_truthy(vm, v)) {
        if (__builtin_expect(off < 0, 0)) {
            if (vm->hasFuelLimit) {
                vm->fuelSpent++;
                if (--vm->fuelBudgetLeft <= 0) {
                    vm->entryFp = prevEntry;
                    return CH_DISPATCH_BUDGET;
                }
            }
            ip += off;
            if (__builtin_expect(vm->debugFlags != 0u, 0)) {
                const ptrdiff_t dbgPc = ip - fm->code;
                ch_sync_before_slow(vm, fp, ip);
                HANDLE_STATUS(ch_handle_debug_event(vm, fp, ip, CH_DEBUG_EVENT_LOOP));
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                ics = fm->ics;
                ip = fm->code + dbgPc;
            }
            if (__builtin_expect((fm->pad0 & CH_FUNC_FLAG_COLD) != 0, 0) && ch_cold_backedge_promotes(vm, fm, fp->fnId)) {
                const ptrdiff_t targetPc = ip - fm->code;
                ch_sync_before_slow(vm, fp, ip);
                HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 1u));
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                ics = fm->ics;
                ip = fm->code + targetPc;
            }
            DISPATCH();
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

L_new_obj_buf: {
    uint8_t a = A_OF(w);
    uint32_t tplIdx = BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_obj_buf_inline(vm, fm, tplIdx, &out), 1) || ch_interp_new_obj_buf_first(vm, fm, tplIdx, &out)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newObjBuf(vm, tplIdx, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    ics = fm->ics;
    regs[a] = out;
    DISPATCH();
}

L_new_arr_buf: {
    uint8_t a = A_OF(w);
    uint32_t tplIdx = BX_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(ch_new_arr_buf_fast(vm, fm, tplIdx, &out), 1) || ch_interp_new_arr_buf_first(vm, fm, tplIdx, &out)) {
        regs[a] = out;
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.newArrBuf(vm, tplIdx, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    ics = fm->ics;
    regs[a] = out;
    DISPATCH();
}

L_switch_int: {
    uint32_t range = BX_OF(w);
    int32_t minVal;
    memcpy(&minVal, ip, 4);
    uint32_t slot = ch_switch_int_slot(regs[A_OF(w)], minVal, range);
    int32_t rel;
    memcpy(&rel, (slot < range) ? (ip + 2u + slot) : (ip + 1u), 4);
    ip = ip + 2u + range + rel;
    DISPATCH();
}

L_switch_str: {
    uint32_t log2Sz = BX_OF(w);
    uint32_t size = 1u << log2Sz;
    uint32_t a = A_OF(w);
    while (1) {
        uint32_t needIdx = 0;
        int32_t slot = ch_switch_str_probe(cage, fm->strPool, fm->numStrings, regs[a], ip, log2Sz, &needIdx);
        if (__builtin_expect(slot >= 0, 1)) {
            int32_t rel;
            memcpy(&rel, ((uint32_t)slot < size) ? (ip + 2u + ((uint32_t)slot << 1)) : ip, 4);
            ip = ip + 1u + (size << 1) + rel;
            DISPATCH();
        }
        uint64_t tmp = CH_ETAG_UNDEFINED;
        if (!ch_interp_load_mapped_str(vm, fm, needIdx, &tmp)) {
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.loadStr(vm, needIdx, &tmp));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
        }
    }
}

L_get_prop: {
    if (__builtin_expect(ics != NULL, 1)) {
        /* Own-inline hit on any PIC entry, with the result kept in a register. The fast path
         * reads the ext word in place and steps over it only on exit, so no copy of `ip` or of
         * the operand fields has to stay live for the slow path below. */
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint32_t ext = *ip++;
    uint64_t obj = regs[B_OF(w)];
    ChPic4 *ic = (ics != NULL) ? &ics[ext >> 16] : NULL;
    uint32_t atomId = ext & 0xffffu;
    uint64_t out = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    int hit = (ic != NULL) ? ch_pic_get_prop_fast(vm, cage, vm->picEpoch, obj, ic, &out, &accFnId) : 0;
    if (__builtin_expect(hit == 1, 1)) {
        regs[A_OF(w)] = out;
        DISPATCH();
    }
    if (hit == 3) {
        if (ch_interp_eval_getter(vm, out, obj, &out)) {
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, out, obj, NULL, A_OF(w));
        if (nxt != NULL) {
            fp = nxt;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
    } else if (hit == 2) {
        ch_sync_before_slow(vm, fp, ip);
        if (!ch_interp_coll_size(vm, accFnId, obj, &out)) {
            HANDLE_STATUS(vm->ops.callNativeId(vm, accFnId, obj, NULL, 0, &out));
        }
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
                        uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
                        if (globalAtom != 0u) {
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
        }
        if (ic != NULL && ch_interp_get_prim_method(vm, cage, vm->picEpoch, obj, ic, &out)) {
            if (OP_OF(ip[-2]) == CH_OP_GET_PROP) {
                ch_interp_quicken(fm, ip - 2, CH_XOP_GET_PROP_PRIM);
            }
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        const int mhit = ch_mega_get_fast(vm, cage, obj, globalAtom, &out, ic);
        if (mhit == 1) {
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        if (mhit == 3) {
            if (ch_interp_eval_getter(vm, out, obj, &out)) {
                regs[A_OF(w)] = out;
                DISPATCH();
            }
            ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, out, obj, NULL, A_OF(w));
            if (nxt != NULL) {
                fp = nxt;
                vm->fp = fp;
                fm = &vm->funcs[fp->fnId];
                ip = fm->code;
                regs = fp->regs;
                ics = fm->ics;
                DISPATCH();
            }
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
            cage = vm->cageBase;
            regs[A_OF(w)] = out;
            DISPATCH();
        }
        if (ch_interp_absent_cache_hit(vm, cage, obj, globalAtom)) {
            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
            DISPATCH();
        }
        {
            int found = ch_plain_get_prop_cached(vm, cage, obj, globalAtom, ic, ic != NULL, &out);
            if (found == 0) {
                found = ch_get_prop_uncached(vm, cage, obj, globalAtom, ic != NULL, &out);
            }
            if (found == 1) {
                regs[A_OF(w)] = out;
                DISPATCH();
            }
            if (found == 3) {
                if (ch_interp_eval_getter(vm, out, obj, &out)) {
                    regs[A_OF(w)] = out;
                    DISPATCH();
                }
                ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, out, obj, NULL, A_OF(w));
                if (nxt != NULL) {
                    fp = nxt;
                    vm->fp = fp;
                    fm = &vm->funcs[fp->fnId];
                    ip = fm->code;
                    regs = fp->regs;
                    ics = fm->ics;
                    DISPATCH();
                }
                ch_sync_before_slow(vm, fp, ip);
                HANDLE_STATUS(chamois_aot_call_native_c(vm, fp, out, obj, NULL, 0, &out));
                cage = vm->cageBase;
                regs[A_OF(w)] = out;
                DISPATCH();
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
    if (__builtin_expect(ics != NULL && ch_interp_set_prop_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], &ics[ip[0] >> 16]), 1)) {
        ip++;
        DISPATCH();
    }
    CH_SLOW_PATH_BARRIER();
    uint32_t ext = *ip++;
    uint32_t atomId = ext & 0xffffu;
    uint32_t icIdx = ext >> 16;
    uint64_t obj = regs[A_OF(w)];
    uint64_t val = regs[B_OF(w)];
    uint32_t accFnId = 0;
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    int hit = (ic != NULL) ? ch_pic_set_prop_fast(vm, vm->picEpoch, obj, val, ic, &accFnId) : 0;
    if (__builtin_expect(hit == 1, 1)) {
        DISPATCH();
    }
    CH_SLOW_PATH_BARRIER();
    obj = regs[A_OF(w)];
    val = regs[B_OF(w)];
    ext = ip[-1];
    atomId = ext & 0xffffu;
    ic = (ics != NULL) ? &ics[ext >> 16] : NULL;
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
            DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        uint64_t ignored = CH_ETAG_UNDEFINED;
        HANDLE_STATUS(vm->ops.callNative(vm, setterTarget, obj, &val, 1, &ignored));
    } else if (hit == 2) {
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
                        uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
                        if (globalAtom != 0u) {
                            ch_sync_before_slow(vm, fp, ip);
                            HANDLE_STATUS(vm->jsiHostObjSetFast(vm, ctx, globalAtom, val));
                            cage = vm->cageBase;
                            DISPATCH();
                        }
                    }
                }
            }
        }
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        if (ch_mega_set_fast(vm, obj, globalAtom, val, C_OF(w) != 0, ic) ||
            ch_plain_set_prop_cached(vm, obj, globalAtom, val, C_OF(w) != 0, ic, ic != NULL)) {
            DISPATCH();
        }
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.setProp(vm, obj, atomId | ((uint32_t)C_OF(w) << 31), val, ic));
    }
    cage = vm->cageBase;
    DISPATCH();
}

L_get_elem: {
    {
        /* Fast-path results stay in registers; only the slow call below needs `out` in memory. */
        uint64_t hitVal;
        if (__builtin_expect(ch_get_elem_sv_array_fast(cage, regs[B_OF(w)], regs[C_OF(w)], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t obj = regs[B_OF(w)];
    uint64_t key = regs[C_OF(w)];
    {
        uint64_t hitVal;
        if (__builtin_expect(ch_get_elem_fast(vm, cage, obj, key, &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            DISPATCH();
        }
        if (ch_interp_args_read(vm, obj, 0, key, &hitVal) || ch_ascii_string_index(vm, obj, key, &hitVal) ||
            ch_string_char_at_c(vm, obj, key, 1, &hitVal)) {
            regs[A_OF(w)] = hitVal;
            DISPATCH();
        }
        if (ch_number_key_absent(vm, cage, obj, key)) {
            regs[A_OF(w)] = CH_ETAG_UNDEFINED;
            DISPATCH();
        }
        const int hit = ch_get_elem_by_atom(vm, cage, obj, key, (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u, &hitVal);
        if (hit == 1 || hit == CH_ELEM_CACHED) {
            regs[A_OF(w)] = hitVal;
            DISPATCH();
        }
        if (hit == 3) {
            if (ch_interp_eval_getter(vm, hitVal, obj, &hitVal)) {
                regs[A_OF(w)] = hitVal;
                DISPATCH();
            }
            ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, hitVal, obj, NULL, A_OF(w));
            if (nxt != NULL) {
                fp = nxt;
                vm->fp = fp;
                fm = &vm->funcs[fp->fnId];
                ip = fm->code;
                regs = fp->regs;
                ics = fm->ics;
                DISPATCH();
            }
            obj = regs[B_OF(w)];
            key = regs[C_OF(w)];
        }
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.getElem(vm, obj, key, &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_set_elem: {
    if (__builtin_expect(ch_interp_set_elem_array_fast(cage, vm->barrierLimit, regs[A_OF(w)], regs[B_OF(w)], regs[C_OF(w)]), 1)) {
        DISPATCH();
    }
    CH_SLOW_PATH_BARRIER();
    uint64_t obj = regs[A_OF(w)];
    uint64_t key = regs[B_OF(w)];
    uint64_t val = regs[C_OF(w)];
    if (__builtin_expect(ch_set_elem_fast(vm, obj, key, val), 1)) {
        DISPATCH();
    }
    if (ch_interp_set_elem_append(vm, obj, key, val)) {
        DISPATCH();
    }
    const uint32_t atom = ch_elem_key_atom(vm, cage, obj, key);
    if (atom != 0u && ch_interp_set_elem_atom(vm, obj, key, atom, val, (fm->pad0 & CH_FUNC_FLAG_COLD) != 0u)) {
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
                regs[A_OF(w)] = ch_f64_to_u64_nonan((double)ch_interp_typed_array_len(cage, off, hdr));
                DISPATCH();
            }
            uint64_t hitVal;
            if (ch_interp_args_read(vm, obj, 1, 0, &hitVal)) {
                regs[A_OF(w)] = hitVal;
                DISPATCH();
            }
            const int hit = chamois_cached_length(vm, obj, &hitVal);
            if (hit == 1) {
                regs[A_OF(w)] = hitVal;
                DISPATCH();
            }
            if (hit == 3) {
                if (ch_interp_eval_getter(vm, hitVal, obj, &hitVal)) {
                    regs[A_OF(w)] = hitVal;
                    DISPATCH();
                }
                ChCallFrame *nxt = ch_interp_accessor_frame(vm, fp, ip, ics, hitVal, obj, NULL, A_OF(w));
                if (nxt != NULL) {
                    fp = nxt;
                    vm->fp = fp;
                    fm = &vm->funcs[fp->fnId];
                    ip = fm->code;
                    regs = fp->regs;
                    ics = fm->ics;
                    DISPATCH();
                }
                obj = regs[B_OF(w)];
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

/* The array items (see CH_XOP_KI_ARRAY_PUSH): ch_interp_array_run appends the run of values. When it
 * stops before a value that it does not take, that instruction runs here canonically. */
L_x_ki_array_push:
L_x_kc_array_push:
L_x_mv_array_push:
L_x_imm_array_push:
L_x_str_array_push: {
    {
        const uint32_t r = ch_interp_array_run(cage, vm->barrierLimit, regs, ip, w, fm);
        ip += r >> 1;
        if (__builtin_expect((r & 1u) != 0, 1)) {
            DISPATCH();
        }
        w = ip[-1];
    }
    CH_SLOW_PATH_BARRIER();
    switch (OP_OF(w) - CH_XOP_KI_ARRAY_PUSH) {
        case 0u: goto L_load_int;
        case 1u: goto L_load_const;
        case 2u: goto L_move;
        case 3u: goto L_load_imm;
        case 4u: goto L_load_str;
        default: break;
    }
    goto L_array_push;
}

L_array_push: {
    if (__builtin_expect(ch_interp_array_push_one(cage, vm->barrierLimit, regs[A_OF(w)], regs[B_OF(w)]) ||
                         ch_interp_array_push_slow(vm, regs[A_OF(w)], regs[B_OF(w)]), 1)) {
        DISPATCH();
    }
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.arrayPush(vm, regs[A_OF(w)], regs[B_OF(w)]));
    cage = vm->cageBase;
    DISPATCH();
}

L_new_closure: {
    uint8_t a = A_OF(w);
    const uint32_t fnId = fm->closureBase + BX_OF(w);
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
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            DISPATCH();
        }
    } else {
        uint64_t hitVal;
        const uint32_t atomId0 = ip[0] & 0xffffu;
        const uint32_t globalAtom0 = (atomId0 < fm->atomMapCount) ? fm->atomMap[atomId0] : atomId0;
        if (__builtin_expect(ch_global_cache_get_fast(vm, cage, globalAtom0, &hitVal, NULL), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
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
            DISPATCH();
        }
    }
    {
        const uint32_t globalAtom = ch_module_atom(vm, fm, atomId);
        if (ch_global_cache_get_fast(vm, cage, globalAtom, &out, ic)) {
            regs[A_OF(w)] = out;
            DISPATCH();
        }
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
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    if (ic != NULL) {
        if (__builtin_expect(ch_pic_set_global_fast(vm, vm->picEpoch, val, ic), 1)) {
            DISPATCH();
        }
        uint64_t gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
        uint32_t accFnId = 0;
        if (ch_pic_set_prop_fast(vm, vm->picEpoch, gObj, val, ic, &accFnId) == 1) {
            DISPATCH();
        }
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

L_tail_call: {
    const uint8_t tcBase = B_OF(w);
    const uint8_t tcArgc = C_OF(w);
    const int32_t tcSt = ch_interp_tail_call_frame(vm, fp, entryFp, ip, tcBase, tcArgc);
    if (__builtin_expect(tcSt == CH_INTERP_FRAME_PUSHED, 1)) {
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        regs = fp->regs;
        ics = fm->ics;
        DISPATCH();
    }
    if (__builtin_expect(tcSt != CH_DISPATCH_FALLBACK, 0)) {
        HANDLE_STATUS(tcSt);
    }
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    ics = fm->ics;
    goto L_call_this;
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

    if (__builtin_expect(ch_is_closure(callee), 1)) {
        uint32_t clOff = ch_as_ptr(callee);
        ChCellHeader hdr;
        memcpy(&hdr, cage + clOff, sizeof(hdr));
        uint32_t calleeFnId = hdr.extra;
        if (__builtin_expect(((hdr.flags & CH_FLAG_CLASS_CTOR) | (calleeFnId & CH_UNMAT_FN_BIT)) != 0u, 0)) {
            goto L_call_closure_slow;
        }
        ChFuncMeta *cfm = &vm->funcs[calleeFnId];
        if (__builtin_expect((((uint64_t)(cfm->pad1 ^ (uint16_t)vm->padFast)) | (uintptr_t)cfm->aotFn | (uint64_t)(vm->hasFuelLimit | vm->debugFlags)) != 0u, 0)) {
            goto L_call_closure_slow;
        }
        ChCallFrame *nxt = fp + 1;
        uint64_t *newRegs = regs + fm->numRegs;
        const uint32_t calleeRegs = cfm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd, 0)) {
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.stackOverflow(vm));
        }
        const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
        const uint64_t *argSrc = &regs[argStart];
        {
            uint64_t *dstp = newRegs;
            const uint64_t *srcp = argSrc;
            if (__builtin_expect(copyCount <= 4u, 1)) {
                if (copyCount >= 1u) dstp[0] = srcp[0];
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
            uint32_t fillCount = calleeRegs - copyCount;
#if defined(__aarch64__) || defined(_M_ARM64)
            uint64x2_t vUndef = vdupq_n_u64(CH_ETAG_UNDEFINED);
            while (fillCount >= 4u) {
                vst1q_u64(dstp, vUndef);
                vst1q_u64(dstp + 2, vUndef);
                dstp += 4;
                fillCount -= 4u;
            }
            if (fillCount >= 2u) {
                vst1q_u64(dstp, vUndef);
                dstp += 2;
                fillCount -= 2u;
            }
            if (fillCount != 0u) {
                *dstp = CH_ETAG_UNDEFINED;
            }
#else
            uint64_t undefBits = CH_ETAG_UNDEFINED;
            __asm__("" : "+r"(undefBits));
            while (fillCount >= 2u) {
                __asm__("" : "+r"(dstp));
                dstp[0] = undefBits;
                dstp[1] = undefBits;
                dstp += 2;
                fillCount -= 2u;
            }
            if (fillCount != 0u) {
                *dstp = undefBits;
            }
#endif
        }

        nxt->savedIp = ip;
        nxt->savedIcs = ics;
        nxt->regs = newRegs;
        nxt->argPtr = argSrc;
        nxt->thisVal = thisVal;
        nxt->newTarget = CH_ETAG_UNDEFINED;
        ch_frame_store_ids(nxt, calleeFnId, clOff);
        ch_frame_store_argc_dst(nxt, argc, dst);

        fp = nxt;
        vm->fp = fp;
        fm = cfm;
        ip = cfm->code;
        regs = newRegs;
        ics = cfm->ics;
        DISPATCH();

    L_call_closure_slow:
        if (vm->hasFuelLimit) {
            vm->fuelSpent++;
            if (--vm->fuelBudgetLeft <= 0) {
                vm->entryFp = prevEntry;
                return CH_DISPATCH_BUDGET;
            }
        }
        if (__builtin_expect((hdr.flags & CH_FLAG_CLASS_CTOR) != 0, 0)) {
            goto L_call_slow;
        }
        int justPrepared = 0;
        if (__builtin_expect((calleeFnId & CH_UNMAT_FN_BIT) != 0u, 0)) {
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
                    HANDLE_STATUS(vm->ops.prepareFunc(vm, calleeFnId, 0u));
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    slot = (mappedIdx < vm->mappedSlotCount && vm->mappedFuncSlots != NULL)
                        ? vm->mappedFuncSlots[mappedIdx] : 0u;
                    if (slot == 0u) goto L_call_slow;
                    justPrepared = 1;
                }
            }
            calleeFnId = slot - 1u;
            memcpy(cage + clOff + offsetof(ChCellHeader, extra), &calleeFnId, 4);
        }
        cfm = &vm->funcs[calleeFnId];
        if (__builtin_expect(cfm->pad1 != (uint16_t)vm->padFast, 0)) {
            const uint16_t p1 = cfm->pad1;
            if ((p1 & CH_FUNC_PAD1_REALM_MASK) == (uint16_t)vm->padFast &&
                (cfm->pad0 & CH_FUNC_FLAG_COLD) != 0) {
                if (!justPrepared) {
                    if ((p1 & CH_FUNC_PAD1_COUNT_MASK) != 0u) {
                        cfm->pad1 = (uint16_t)(p1 - CH_FUNC_PAD1_COUNT_STEP);
                    } else {
                        ch_sync_before_slow(vm, fp, ip);
                        HANDLE_STATUS(vm->ops.prepareFunc(vm, calleeFnId, 1u));
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        cfm = &vm->funcs[calleeFnId];
                    }
                }
            } else {
                goto L_call_slow;
            }
        }
        nxt = fp + 1;
        newRegs = regs + fm->numRegs;
        const uint32_t slowCalleeRegs = cfm->numRegs;
        if (__builtin_expect(nxt >= vm->frameEnd || newRegs + slowCalleeRegs > vm->regEnd, 0)) {
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.stackOverflow(vm));
        }
        const uint32_t slowCopy = argc < slowCalleeRegs ? argc : slowCalleeRegs;
        const uint64_t *slowArgSrc = &regs[argStart];
        for (uint32_t i = 0; i < slowCopy; i++) newRegs[i] = slowArgSrc[i];
        ch_fill_undefined_regs(newRegs + slowCopy, slowCalleeRegs - slowCopy);

        nxt->savedIp = ip;
        nxt->savedIcs = ics;
        nxt->regs = newRegs;
        nxt->argPtr = slowArgSrc;
        nxt->thisVal = thisVal;
        nxt->newTarget = CH_ETAG_UNDEFINED;
        ch_frame_store_ids(nxt, calleeFnId, clOff);
        ch_frame_store_argc_dst(nxt, argc, dst);

        if (cfm->aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
            vm->fp = nxt;
            vm->curIp = ip;
            if (__builtin_expect((vm->debugFlags & (CH_DEBUG_FLAG_PROFILE | CH_DEBUG_FLAG_DEBUGGER)) != 0u, 0)) {
                HANDLE_STATUS(ch_handle_debug_event(vm, nxt, cfm->code, CH_DEBUG_EVENT_CALL));
                cage = vm->cageBase;
                fm = &vm->funcs[fp->fnId];
                cfm = &vm->funcs[calleeFnId];
            }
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
        if (__builtin_expect(vm->debugFlags != 0u, 0)) {
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(ch_handle_debug_event(vm, fp, ip, CH_DEBUG_EVENT_CALL));
            cage = vm->cageBase;
            fm = &vm->funcs[fp->fnId];
            ics = fm->ics;
            ip = fm->code;
            if (__builtin_expect(fm->aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH, 0)) {
                vm->aotDepth++;
                uint64_t aotRet = CH_ETAG_UNDEFINED;
                int32_t st = fm->aotFn(vm, fp, &aotRet);
                vm->aotDepth--;
                ChCallFrame *caller = fp - 1;
                uint8_t retDst = fp->dstReg;
                const uint32_t *callerIp = fp->savedIp;
                ChPic4 *callerIcs = fp->savedIcs;
                fp = caller;
                vm->fp = fp;
                regs = fp->regs;
                ip = callerIp;
                ics = callerIcs;
                fm = &vm->funcs[fp->fnId];
                cage = vm->cageBase;
                HANDLE_STATUS(st);
                regs[retDst] = aotRet;
                DISPATCH();
            }
        }
        DISPATCH();
    }

    if (__builtin_expect(vm->hasFuelLimit != 0u, 0)) {
        vm->fuelSpent++;
        if (--vm->fuelBudgetLeft <= 0) {
            vm->entryFp = prevEntry;
            return CH_DISPATCH_BUDGET;
        }
    }

    /* Direct C-to-C++ JSI HostFunction fast path (avoids C -> Swift -> C++ bounce) */
    if (ch_is_object(callee) && vm->jsiHostCallFast != NULL) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN && (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0 &&
                hdr.aux != CH_JSI_FN_AUX_CLASS &&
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

    /* Native builtin (C fast paths, then Swift) or HostCap call */
L_call_slow:;
    /* `w`, not ip[-1]: a CALL_METHOD also comes here, and its last word holds an atom and a PIC index. */
    if (vm->hasFuelLimit == 0u &&
        OP_OF(w) == CH_OP_CALL_THIS && ch_is_object(callee)) {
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
    const int32_t nativeSt = ch_interp_call_native(vm, fp, ip, ics, callee, thisVal, &regs[argStart], argc, dst, &out);
    if (__builtin_expect(nativeSt == CH_INTERP_FRAME_PUSHED, 0)) {
        /* apply / call or a bound function on a closure: run the frame that ch_interp_apply_frame
         * or ch_interp_bound_frame pushed. */
        fp = fp + 1;
        vm->fp = fp;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        regs = fp->regs;
        ics = fm->ics;
        DISPATCH();
    }
    HANDLE_STATUS(nativeSt);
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
    ChPic4 *ic = (ics != NULL) ? &ics[icIdx] : NULL;
    if (__builtin_expect(ic != NULL, 1)) {
        uint64_t hitVal;
        const uint32_t epoch = vm->picEpoch;
        if (__builtin_expect(ch_interp_get_method_fast(cage, epoch, callThis, ic, &hitVal), 1)) {
            callCallee = hitVal;
            goto L_do_call;
        }
    }
    /* `calleeOut` takes the address-of uses, so `callCallee` itself can stay in a register. */
    uint64_t calleeOut = CH_ETAG_UNDEFINED;
    uint32_t accFnId = 0;
    int hit = (ic != NULL) ? ch_pic_get_prop_fast(vm, vm->cageBase, vm->picEpoch, callThis, ic, &calleeOut, &accFnId) : 0;
    if (__builtin_expect(hit != 1, 0)) {
        if (hit == 0 && ic != NULL && ch_interp_call_method_prim(vm, callThis, ic, &calleeOut)) {
            callCallee = calleeOut;
            goto L_do_call;
        }
        /* One out-of-line call for every miss case keeps the register allocation of the hot
         * CALL_METHOD / CALL paths unchanged. */
        HANDLE_STATUS(ch_interp_call_method_lookup_slow(vm, fp, ip, callThis, atomId, ic, hit, accFnId, &calleeOut));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        callThis = regs[callReg]; /* reload in case GC moved receiver */
    }
    callCallee = calleeOut;
    goto L_do_call;
}

L_construct: {
    {
        /* `new F(...)` for a plain constructor function: push its frame here (see
         * ch_interp_construct_frame), then run it like a call. */
        ChCallFrame *nxt = ch_interp_construct_frame(vm, fp, regs, ip, ics, w);
        if (__builtin_expect(nxt != NULL, 1)) {
            fp = nxt;
            vm->fp = fp;
            fm = &vm->funcs[fp->fnId];
            ip = fm->code;
            regs = fp->regs;
            ics = fm->ics;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    /* Recomputed (not kept across the call above), so `fm` can stay in a caller-saved register. */
    fm = &vm->funcs[fp->fnId];
    uint8_t dst = A_OF(w);
    uint8_t calleeReg = B_OF(w);
    uint8_t argc = C_OF(w);
    ch_sync_before_slow(vm, fp, ip);
    uint64_t out = CH_ETAG_UNDEFINED;
    HANDLE_STATUS(chamois_construct_value(vm, fp, fm->numRegs, regs[calleeReg], &regs[calleeReg + 1], argc, &out));
    cage = vm->cageBase;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = out;
    DISPATCH();
}

L_typeof: {
    regs[A_OF(w)] = ch_typeof_fast(vm, vm->cageBase, regs[B_OF(w)]);
    DISPATCH();
}

L_ret: {
    uint64_t retVal = regs[A_OF(w)];
    if (__builtin_expect(fp == entryFp, 0)) {
        *outRet = retVal;
        vm->entryFp = prevEntry;
        return CH_DISPATCH_OK;
    }
    /* A construct frame (see L_construct) has a closure as newTarget; every other non-entry frame
     * has undefined. One bit tells them apart (see the static assert below). */
    if (__builtin_expect((fp->newTarget & CH_CONSTRUCT_FRAME_BIT) != 0, 0)) goto L_ret_construct;
    uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = retVal;
    DISPATCH();
}

/* RET from a construct frame: the result is `this` unless the function returned an object. A
 * derived class constructor frame (`this` undefined, see ch_interp_construct_frame) returns its own
 * `this` register or an explicit value; anything but an object throws in the caller, as in
 * JSVM.constructValue. */
L_ret_construct: {
    uint64_t retVal = regs[A_OF(w)];
    if (ch_is_object(fp->newTarget)) goto L_ret_gen;
    if (!ch_is_object(retVal) && !ch_is_closure(retVal)) {
        if (__builtin_expect(!ch_is_object(fp->thisVal), 0)) {
            ip = fp->savedIp;
            ics = fp->savedIcs;
            fp--;
            vm->fp = fp;
            regs = fp->regs;
            fm = &vm->funcs[fp->fnId];
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.derivedCtorReturn(vm, retVal));
            cage = vm->cageBase;
            DISPATCH();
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
    DISPATCH();
}

/* RET from a generator step (see ch_interp_gen_frame). */
L_ret_gen: {
    const uint64_t res = regs[A_OF(w)];
    const uint32_t mode = fp->pad;
    const uint32_t ends = (mode & CH_GEN_FRAME_HAS_VALUE) != 0u ? mode & CH_GEN_FRAME_DONE : ch_interp_gen_result_done(vm, vm->cageBase, res);
    ch_interp_gen_set_state(vm->cageBase, fp->newTarget, ends != 0u ? 3u : 2u);
    const uint8_t dst = fp->dstReg;
    ip = fp->savedIp;
    ics = fp->savedIcs;
    fp--;
    vm->fp = fp;
    regs = fp->regs;
    fm = &vm->funcs[fp->fnId];
    regs[dst] = (mode & CH_GEN_FRAME_DISCARD) != 0u ? CH_ETAG_UNDEFINED : res;
    if ((mode & CH_GEN_FRAME_VALUE) != 0u) {
        stepDone = ends != 0u;
        stepVal = res;
        if ((mode & CH_GEN_FRAME_HAS_VALUE) != 0u || ch_interp_gen_result_parts(vm, vm->cageBase, res, &stepDone, &stepVal)) {
            w = ip[-1];
            stepHow = CH_FOR_OF_GEN;
            goto L_x_iter_step_finish;
        }
    }
    DISPATCH();
}

L_enter_try: {
    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {
        ChTryHandler *h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];
        h->excReg = A_OF(w);
        /* catchPc is an index in the code of the function, also for a frame that runs raw code. */
        const uint32_t pc = __builtin_expect(ch_ip_in_code(fm, ip), 1)
            ? (uint32_t)(ip - fm->code) : vm->ops.rawCodePc(vm, fp->fnId, ip);
        h->catchPc = pc + (uint32_t)(int32_t)SBX_OF(w);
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
    vm->exceptionPauseReported = 0u;
    goto L_unwind_throw;
}

L_unwind_throw: {
    if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u &&
            vm->exceptionPauseMode != CH_DEBUG_EXC_NONE &&
            vm->exceptionPauseReported == 0u, 0)) {
        /* A frame that stays in raw code keeps its ip (see ch_ip_in_code). */
        const int dbgInCode = fm->code != NULL && ch_ip_in_code(fm, ip);
        const ptrdiff_t dbgPc = dbgInCode ? (ip - fm->code) : 0;
        ch_handle_exception_debug_event(vm, fp, ip);
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ics = fm->ics;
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
            DISPATCH();
        }
        if (fp == entryFp) {
            vm->entryFp = prevEntry;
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

L_inc_reg: {
    {
        uint8_t a = A_OF(w);
        uint64_t v = regs[a];
        if (__builtin_expect(ch_is_number(v), 1)) {
            regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (CH_KEEPS_OLD(w)) {
        uint64_t old = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_to_numeric(vm, v, &old));
        cage = vm->cageBase;
        regs[B_OF(w)] = old;
        v = old;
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
    {
        const int r = ch_interp_instanceof_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)]);
        if (__builtin_expect(r >= 0, 1)) {
            regs[A_OF(w)] = r ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
        const int r2 = ch_instanceof_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)]);
        if (r2 >= 0) {
            regs[A_OF(w)] = r2 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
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

L_super_init:
    regs[A_OF(w)] = regs[B_OF(w)];
    DISPATCH();

L_load_arguments: {
    uint8_t dst = A_OF(w);
    uint16_t restStart = BX_OF(w);
    uint64_t argsObj;
    if (restStart == 0xFFFFu) {
        if (ch_interp_new_arguments(vm, fp, &argsObj)) {
            regs[dst] = argsObj;
            DISPATCH();
        }
    } else if (ch_interp_new_rest_array(vm, fp, (uint32_t)restStart, &argsObj)) {
        regs[dst] = argsObj;
        DISPATCH();
    }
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
    {
        uint8_t a = A_OF(w);
        uint64_t v = regs[a];
        if (__builtin_expect(ch_is_number(v), 1)) {
            regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) - 1.0);
            DISPATCH();
        }
    }
    CH_SLOW_PATH_BARRIER();
    uint8_t a = A_OF(w);
    uint64_t v = regs[a];
    if (CH_KEEPS_OLD(w)) {
        uint64_t old = CH_ETAG_UNDEFINED;
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(ch_slow_to_numeric(vm, v, &old));
        cage = vm->cageBase;
        regs[B_OF(w)] = old;
        v = old;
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

/* ---- Interpreter-only fused opcodes (see chamois_interp_fuse) ----
 * On entry `w` is the first instruction (with the fused opcode byte) and `ip` points at the second
 * instruction. Each handler runs the number / own-property fast paths of both instructions. When a
 * fast path does not apply, it continues at the canonical handler of the instruction it is on, so
 * all slow paths, exceptions, and fuel accounting stay in the canonical handlers. */

/* Compare + conditional jump. The compare result is still stored, as the canonical pair does.
 * A taken backward jump under a fuel limit dispatches the canonical jump, which charges the fuel. */
#define CH_FUSED_CMP_JUMP(LABEL, CANON, CMP, JUMP_WHEN) \
LABEL: { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        const int cond = (ch_u64_to_f64(lb) CMP ch_u64_to_f64(rb)); \
        regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
        if (cond == (JUMP_WHEN)) { \
            const int16_t off = SBX_OF(ip[0]); \
            if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) DISPATCH(); \
            ip += off; \
        } \
        ip++; \
        DISPATCH(); \
    } \
    goto CANON; \
}

CH_FUSED_CMP_JUMP(L_x_lt_jf, L_lt, <, 0)
CH_FUSED_CMP_JUMP(L_x_le_jf, L_le, <=, 0)
CH_FUSED_CMP_JUMP(L_x_gt_jf, L_gt, >, 0)
CH_FUSED_CMP_JUMP(L_x_ge_jf, L_ge, >=, 0)

CH_FUSED_CMP_JUMP(L_x_lt_jt, L_lt, <, 1)
CH_FUSED_CMP_JUMP(L_x_le_jt, L_le, <=, 1)
CH_FUSED_CMP_JUMP(L_x_gt_jt, L_gt, >, 1)
CH_FUSED_CMP_JUMP(L_x_ge_jt, L_ge, >=, 1)
#undef CH_FUSED_CMP_JUMP

/* EQ / NEQ + conditional jump: handles numbers, same-type objects/closures, and nullish
 * comparisons inline (avoiding out-of-line ch_loose_eq_fast on `a == b` and `x == null`). */
#define CH_FUSED_LOOSE_EQ_JUMP(LABEL, CANON, NEGATE, JUMP_WHEN) \
LABEL: { \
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
        goto CANON; \
    } \
    const int cond = eq != (NEGATE); \
    regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (cond == (JUMP_WHEN)) { \
        const int16_t off = SBX_OF(ip[0]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) DISPATCH(); \
        ip += off; \
    } \
    ip++; \
    DISPATCH(); \
}

CH_FUSED_LOOSE_EQ_JUMP(L_x_eq_jf, L_eq, 0, 0)
CH_FUSED_LOOSE_EQ_JUMP(L_x_neq_jf, L_neq, 1, 0)
CH_FUSED_LOOSE_EQ_JUMP(L_x_eq_jt, L_eq, 0, 1)
CH_FUSED_LOOSE_EQ_JUMP(L_x_neq_jt, L_neq, 1, 1)
#undef CH_FUSED_LOOSE_EQ_JUMP

/* STRICT_EQ / STRICT_NEQ + conditional jump. ch_interp_strict_eq answers every case with no call,
 * so only a taken backward jump under a fuel limit goes to the canonical jump (for the fuel). */
#define CH_FUSED_STRICT_JUMP(LABEL, NEGATE, JUMP_WHEN) \
LABEL: { \
    const int cond = ch_interp_strict_eq(cage, regs[B_OF(w)], regs[C_OF(w)]) != (NEGATE); \
    regs[A_OF(w)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
    if (cond == (JUMP_WHEN)) { \
        const int16_t off = SBX_OF(ip[0]); \
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) DISPATCH(); \
        ip += off; \
    } \
    ip++; \
    DISPATCH(); \
}

CH_FUSED_STRICT_JUMP(L_x_strict_eq_jf, 0, 0)
CH_FUSED_STRICT_JUMP(L_x_strict_neq_jf, 1, 0)
CH_FUSED_STRICT_JUMP(L_x_strict_eq_jt, 0, 1)
CH_FUSED_STRICT_JUMP(L_x_strict_neq_jt, 1, 1)
#undef CH_FUSED_STRICT_JUMP

/* LOAD_INT k; STRICT_EQ c, x, k; JMP_TRUE c. A value that is not a number is never strictly equal
 * to k, so only the fuel charge of a taken backward jump goes to the canonical JMP_TRUE. When the
 * case does not match and the next instruction is another such case (a `switch`), the handler goes
 * on with it without a dispatch. */
L_x_ki_strict_eq_jt:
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
                DISPATCH();
            }
            ip += 2 + off;
            DISPATCH();
        }
        ip += 2;
        if (OP_OF(ip[0]) != CH_XOP_KI_STRICT_EQ_JT) break;
        w = *ip++;
    }
    DISPATCH();

/* LOAD_IMM or MOVE, then the canonical RET with no dispatch in between. */
L_x_imm_ret:
    regs[A_OF(w)] = ch_interp_imm_value(B_OF(w));
    w = *ip++;
    goto L_ret;

L_x_move_ret:
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    goto L_ret;

/* MOVE, then a second MOVE, or the canonical CALL or CALL_METHOD, with no dispatch in between. */
L_x_move2:
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    regs[A_OF(w)] = regs[B_OF(w)];
    DISPATCH();

L_x_move_call:
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL, 0)) {
        goto *dispatchTable[OP_OF(w)];
    }
    goto L_call;

L_x_move_call_method:
    regs[A_OF(w)] = regs[B_OF(w)];
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL_METHOD, 0)) {
        goto *dispatchTable[OP_OF(w)];
    }
    goto L_call_method;

/* The first LOAD_IMM undefined of the run at pc 0 (CH_XOP_UNDEF_PROLOGUE). Every frame push fills
 * the registers after the arguments with undefined (L_do_call, ch_interp_finish_arg_frame,
 * ch_interp_construct_frame, ch_interp_call_closure_nested, JSVM.callLocked), and nothing has run
 * in this frame yet. So when no argument went to a register of the run, all of them already hold
 * undefined and the run is skipped. Otherwise this runs the first LOAD_IMM and the rest of the run
 * runs as usual. */
L_x_undef_prologue:
    if (__builtin_expect(fp->argc <= C_OF(w), 1)) {
        ip += B_OF(w) - 1u;
        DISPATCH();
    }
    regs[A_OF(w)] = CH_ETAG_UNDEFINED;
    DISPATCH();

/* The first run of a function (CH_XOP_FUSE_ENTRY): either prepares an unprepared function via
 * vm->ops.prepareFunc (lazy verification, atom interning, IC allocation, and code fusion) or,
 * for legacy pre-copied buffers from chamois_interp_fuse_on_entry, restores word 0 and fuses in
 * place. Every frame push starts at pc 0 and no jump goes to pc 0 before the first run, so no
 * other frame of this function exists yet. */
L_x_fuse_entry: {
    fm = &vm->funcs[fp->fnId];
    if (__builtin_expect(fm->code == chamois_interp_prep_stub_ptr(), 1)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.prepareFunc(vm, fp->fnId, 0u));
        cage = vm->cageBase;
        fm = &vm->funcs[fp->fnId];
        ip = fm->code;
        ics = fm->ics;
        DISPATCH();
    }
    uint32_t *code = (uint32_t *)(uintptr_t)fm->code;
    code[0] = code[fm->codeLen];
    chamois_interp_classify_leaf(fm);
    chamois_interp_fuse(code, fm->codeLen, fm->atomMap[fm->atomMapCount], fm->atomMap[fm->atomMapCount + 1u]);
    ip = code;
    ics = fm->ics;
    DISPATCH();
}

/* LOAD_IMM t, k; STRICT_EQ or STRICT_NEQ c, x, t (or c, t, x); JMP_FALSE or JMP_TRUE c. An immediate
 * is strictly equal only to itself, so the compare is one 64-bit compare. chamois_interp_fuse
 * guarantees that exactly one compare operand is t. */
L_x_imm_strict_jmp: {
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
            DISPATCH();
        }
        ip += off;
    }
    ip += 2;
    DISPATCH();
}

L_x_imm_nullish_jmp: {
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
            DISPATCH();
        }
        ip += off;
    }
    ip += 2;
    DISPATCH();
}

/* GET_UPVAL a, i; LOAD_CELL b, a. An empty cell (a TDZ read) goes to the canonical LOAD_CELL. */
L_x_upval_load_cell: {
    {
        uint32_t sv;
        memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
        if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) {
            /* The cell offset comes straight from the SmallValue, so the slot load does not wait
             * for the tag switch of ch_unpack_sv. */
            const uint32_t cellOff = sv & ~7u;
            regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
            const uint32_t w2 = ip[0];
            uint32_t csv;
            memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
            if (__builtin_expect(csv != CH_SV_EMPTY, 1)) {
                regs[A_OF(w2)] = ch_unpack_sv_hot(cage, csv);
                ip++;
                DISPATCH();
            }
            DISPATCH();
        }
        regs[A_OF(w)] = ch_unpack_sv(cage, sv);
    }
    DISPATCH();
}

/* GET_UPVAL a, i; STORE_CELL a, v. A TDZ check on an empty cell, or a value that needs a heap
 * double, goes to the canonical STORE_CELL. */
L_x_upval_store_cell: {
    {
        uint32_t sv;
        memcpy(&sv, cage + fp->closure + sizeof(ChClosureCell) + (size_t)B_OF(w) * 4u, 4);
        if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_CELL, 0)) {
            regs[A_OF(w)] = ch_unpack_sv(cage, sv);
            DISPATCH();
        }
        const uint32_t cellOff = sv & ~7u;
        regs[A_OF(w)] = CH_PTAG_CELL | (uint64_t)cellOff;
        const uint32_t w2 = ip[0];
        uint32_t prevSv;
        memcpy(&prevSv, cage + cellOff + offsetof(ChUpvalCell, slot), 4);
        uint32_t nsv;
        if (__builtin_expect((C_OF(w2) == 0 || prevSv != CH_SV_EMPTY) && ch_interp_pack_sv_noalloc(regs[B_OF(w2)], &nsv), 1)) {
            memcpy(cage + cellOff + offsetof(ChUpvalCell, slot), &nsv, 4);
            ch_check_write_barrier(vm, cellOff, nsv);
            ip++;
            DISPATCH();
        }
    }
    DISPATCH();
}

/* INC_REG + JMP; SBX_OF(w) is the JMP's offset. A backward jump under a fuel limit dispatches the
 * canonical JMP, which charges the fuel. */
L_x_inc_jmp: {
    {
        uint8_t a = A_OF(w);
        uint64_t v = regs[a];
        if (__builtin_expect(ch_is_number(v), 1)) {
            regs[a] = ch_f64_to_u64_nonan(ch_u64_to_f64(v) + 1.0);
            const int16_t off = SBX_OF(w);
            if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
                DISPATCH();
            }
            ip += 1 + off;
            DISPATCH();
        }
    }
    goto L_inc_reg;
}

/* GET_PROP + GET_PROP. When only the first read hits, it completes and the second GET_PROP
 * dispatches normally. The second read sees the first one's result (`a.b.c` chains). */
L_x_get_prop2: {
    {
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            const uint32_t w2 = ip[1];
            if (__builtin_expect(ch_pic_get_prop_own4(cage, regs[B_OF(w2)], &ics[ip[2] >> 16], &hitVal), 1)) {
                regs[A_OF(w2)] = hitVal;
                ip += 3;
                DISPATCH();
            }
            ip++;
            DISPATCH();
        }
    }
    goto L_get_prop;
}

/* ADD / SUB / MUL + MOVE whose source is the arithmetic result (`s += f()` compiles to this). */
#define CH_FUSED_ARITH_MOVE(LABEL, CANON, OPER) \
LABEL: { \
    uint64_t lb = regs[B_OF(w)]; \
    uint64_t rb = regs[C_OF(w)]; \
    if (__builtin_expect(ch_is_number(lb) && ch_is_number(rb), 1)) { \
        const uint64_t res = ch_box_arith_result(ch_u64_to_f64(lb) OPER ch_u64_to_f64(rb)); \
        regs[A_OF(w)] = res; \
        regs[A_OF(ip[0])] = res; \
        ip++; \
        DISPATCH(); \
    } \
    goto CANON; \
}

CH_FUSED_ARITH_MOVE(L_x_add_move, L_add, +)
CH_FUSED_ARITH_MOVE(L_x_sub_move, L_sub, -)
CH_FUSED_ARITH_MOVE(L_x_mul_move, L_mul, *)
#undef CH_FUSED_ARITH_MOVE

/* Constant load + consumer. `w` is the LOAD_INT / LOAD_CONST word and `ip` points at the consumer.
 * The constant register is written first, exactly as the canonical LOAD does, so every later reader
 * (and the canonical consumer on fallback) sees the same state. The consumer reads its left operand
 * after that write, so `k op k` also works. When the consumer's fast path does not apply, the handler
 * dispatches the canonical consumer instruction. */
#define CH_K_INT() \
    const double kd = (double)SBX_OF(w); \
    const uint64_t kb = ch_f64_to_u64_nonan(kd)
#define CH_K_CONST() \
    const uint64_t kb = ch_f64_to_u64_nonan(fm->consts[BX_OF(w)]); \
    const double kd = ch_u64_to_f64(kb)

#define CH_FUSED_K_ARITH(LABEL, KLOAD, OPER) \
LABEL: { \
    { \
        KLOAD(); \
        regs[A_OF(w)] = kb; \
        const uint32_t w2 = ip[0]; \
        const uint64_t lb = regs[B_OF(w2)]; \
        if (__builtin_expect(ch_is_number(lb), 1)) { \
            regs[A_OF(w2)] = ch_box_arith_result(ch_u64_to_f64(lb) OPER kd); \
            ip++; \
            DISPATCH(); \
        } \
    } \
    DISPATCH(); \
}

/* EXPR uses li (left operand) and ki (constant), both after ToInt32. */
#define CH_FUSED_K_BITOP(LABEL, KLOAD, EXPR) \
LABEL: { \
    { \
        KLOAD(); \
        regs[A_OF(w)] = kb; \
        const uint32_t w2 = ip[0]; \
        const uint64_t lb = regs[B_OF(w2)]; \
        if (__builtin_expect(ch_is_number(lb), 1)) { \
            const int32_t li = ch_interp_to_i32(ch_u64_to_f64(lb)); \
            const int32_t ki = ch_interp_to_i32(kd); \
            regs[A_OF(w2)] = ch_f64_to_u64_nonan((double)(EXPR)); \
            ip++; \
            DISPATCH(); \
        } \
    } \
    DISPATCH(); \
}

/* Three instructions: constant load, compare, JMP_FALSE. A taken backward jump under a fuel limit
 * dispatches the canonical JMP_FALSE, which charges the fuel. */
#define CH_FUSED_K_CMP_JF(LABEL, KLOAD, CMP) \
LABEL: { \
    { \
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
                    DISPATCH(); \
                } \
                ip += off; \
            } \
            ip += 2; \
            DISPATCH(); \
        } \
    } \
    DISPATCH(); \
}

CH_FUSED_K_ARITH(L_x_ki_add, CH_K_INT, +)
CH_FUSED_K_ARITH(L_x_ki_sub, CH_K_INT, -)
CH_FUSED_K_ARITH(L_x_ki_mul, CH_K_INT, *)
CH_FUSED_K_BITOP(L_x_ki_bit_and, CH_K_INT, li & ki)
CH_FUSED_K_BITOP(L_x_ki_bit_or, CH_K_INT, li | ki)
CH_FUSED_K_BITOP(L_x_ki_bit_xor, CH_K_INT, li ^ ki)
CH_FUSED_K_BITOP(L_x_ki_shl, CH_K_INT, (int32_t)((uint32_t)li << ((uint32_t)ki & 31u)))
CH_FUSED_K_BITOP(L_x_ki_shr, CH_K_INT, li >> ((uint32_t)ki & 31u))
CH_FUSED_K_BITOP(L_x_ki_ushr, CH_K_INT, (uint32_t)li >> ((uint32_t)ki & 31u))
CH_FUSED_K_ARITH(L_x_kc_add, CH_K_CONST, +)
CH_FUSED_K_ARITH(L_x_kc_sub, CH_K_CONST, -)
CH_FUSED_K_ARITH(L_x_kc_mul, CH_K_CONST, *)
CH_FUSED_K_BITOP(L_x_kc_bit_and, CH_K_CONST, li & ki)
CH_FUSED_K_BITOP(L_x_kc_bit_or, CH_K_CONST, li | ki)
CH_FUSED_K_BITOP(L_x_kc_bit_xor, CH_K_CONST, li ^ ki)
CH_FUSED_K_CMP_JF(L_x_ki_lt_jf, CH_K_INT, <)
CH_FUSED_K_CMP_JF(L_x_ki_le_jf, CH_K_INT, <=)
CH_FUSED_K_CMP_JF(L_x_ki_gt_jf, CH_K_INT, >)
CH_FUSED_K_CMP_JF(L_x_ki_ge_jf, CH_K_INT, >=)
CH_FUSED_K_CMP_JF(L_x_ki_eq_jf, CH_K_INT, ==)
CH_FUSED_K_CMP_JF(L_x_ki_neq_jf, CH_K_INT, !=)
CH_FUSED_K_CMP_JF(L_x_ki_strict_eq_jf, CH_K_INT, ==)
CH_FUSED_K_CMP_JF(L_x_ki_strict_neq_jf, CH_K_INT, !=)
CH_FUSED_K_CMP_JF(L_x_kc_lt_jf, CH_K_CONST, <)
CH_FUSED_K_CMP_JF(L_x_kc_le_jf, CH_K_CONST, <=)
CH_FUSED_K_CMP_JF(L_x_kc_gt_jf, CH_K_CONST, >)
CH_FUSED_K_CMP_JF(L_x_kc_ge_jf, CH_K_CONST, >=)
CH_FUSED_K_CMP_JF(L_x_kc_eq_jf, CH_K_CONST, ==)
CH_FUSED_K_CMP_JF(L_x_kc_neq_jf, CH_K_CONST, !=)
CH_FUSED_K_CMP_JF(L_x_kc_strict_eq_jf, CH_K_CONST, ==)
CH_FUSED_K_CMP_JF(L_x_kc_strict_neq_jf, CH_K_CONST, !=)
#undef CH_FUSED_K_ARITH
#undef CH_FUSED_K_BITOP
#undef CH_FUSED_K_CMP_JF
#undef CH_K_INT
#undef CH_K_CONST

/* Store items (CH_XOP_KI/MV/IMM/STR_SET_PROP): a producer that writes register t (LOAD_INT, MOVE,
 * LOAD_IMM, or LOAD_STR), then SET_PROP obj, t. chamois_interp_fuse guarantees that the SET_PROP
 * follows, that its value register is t, and that its object register is not t.
 *
 * The handler runs its item, and then each store item that directly follows on the same object
 * register, with no dispatch in between (object literals and runs of `o.x = ...` stores). Every
 * item takes the same path as ch_interp_set_prop_fast: an own inline slot or an add-inline-slot
 * transition in PIC entry 0, a value that packs with no allocation, and no write barrier. The
 * object header is checked once: the items cannot change the object's kind, flags, or capacity,
 * and they do not call out, allocate, or throw, so nothing can see the object between items. The
 * shape stays in a register and is written back when the handler leaves.
 *
 * When an item cannot take this path, nothing of that item is done yet: `w` is its producer word and
 * `ip` points at its SET_PROP. The handler then jumps to the canonical producer handler, which
 * dispatches the canonical SET_PROP. */
/* Iterator step (CH_XOP_ITER_STEP*; chamois_interp_fuse checks the words, see the enum): when
 * ch_interp_array_iter_step takes `regs[c](regs[c+1], regs[c+2])`, it runs the CALL and the
 * instructions after it without the { value, done } object. s, which only the two GET_PROPs read,
 * gets a CH_FOR_OF_* value. Otherwise the canonical CALL runs. */
L_x_iter_moves: {
    /* The MOVEs (CH_XOP_ITER_MOVE3 / MOVE2), then the fused CALL after them without a dispatch. */
    regs[A_OF(w)] = regs[B_OF(w)];
    if (OP_OF(w) == CH_XOP_ITER_MOVE3) {
        const uint32_t w1 = *ip++;
        regs[A_OF(w1)] = regs[B_OF(w1)];
    }
    const uint32_t wm = *ip++;
    regs[A_OF(wm)] = regs[B_OF(wm)];
    w = *ip++;
    goto L_x_iter_step;
}

/* The start of a for-of loop, with its first step, for a plain array. */
L_x_for_of_start: {
    const uint32_t *const body = ch_interp_for_of_start(vm, fp, fm, ics, regs, w, ip);
    if (__builtin_expect(body == NULL, 0)) goto L_call;
    ip = body;
    DISPATCH();
}

/* The end of the body of a for-of loop: the next step, without the other instructions of the loop. */
L_x_for_of_next: {
    const uint32_t e = B_OF(w);
    const uint64_t how = regs[e - 1u];
    uint64_t v;
    int r = -1;
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) == 0u, 1)) {
        if (how == CH_FOR_OF_ARRAY) {
            r = ch_interp_for_of_array(vm, vm->cageBase, regs[A_OF(w)], &v);
        } else if (how == CH_FOR_OF_COLL_KEYS || how == CH_FOR_OF_COLL_VALUES) {
            r = ch_interp_for_of_coll(vm, vm->cageBase, regs[A_OF(w)], how, &v);
        } else if (how == CH_FOR_OF_ENTRIES) {
            r = ch_interp_for_of_map_entries(vm, vm->cageBase, regs[A_OF(w)], &v);
        } else if (how == CH_FOR_OF_GEN) {
            const uint32_t *const step = ip + CH_FOR_OF_STEP_END + SBX_OF(ip[0]);
            if (ch_interp_gen_frame(vm, fp, regs + fm->numRegs, step, ics, regs[A_OF(w)], 0u, CH_ETAG_UNDEFINED, A_OF(step[-1]), CH_GEN_FRAME_VALUE) != NULL) {
                fp->tryDepth--; /* the step is not in the `try` block; ENTER_TRY after it runs again */
                goto L_x_gen_frame;
            }
        }
    }
    if (__builtin_expect(r < 0, 0)) goto L_leave_try;
    ip += 1 + SBX_OF(ip[0]);
    if (r != 0) {
        fp->tryDepth--;
        ip += 7 + SBX_OF(ip[6]);
        DISPATCH();
    }
    const uint32_t x = C_OF(w);
    ip += 10u + (x != e);
    regs[e] = v;
    regs[x] = v;
    DISPATCH();
}

L_x_iter_step: {
    {
        const uint32_t c = B_OF(w);
        uint64_t v = CH_ETAG_UNDEFINED;
        uint64_t how = CH_FOR_OF_NONE;
        const uint32_t nextKind = ch_interp_iter_step_kind(vm, vm->cageBase, &regs[c]);
        int r = -1;
        if (nextKind == CH_NATIVE_FAST_GEN_NEXT &&
            ch_interp_gen_frame(vm, fp, regs + fm->numRegs, ip, ics, regs[c + 1u], 0u, CH_ETAG_UNDEFINED, A_OF(w), CH_GEN_FRAME_VALUE) != NULL) {
            goto L_x_gen_frame;
        }
        if (nextKind == CH_NATIVE_FAST_ARRAY_ITER_NEXT) {
            r = ch_interp_array_values_step(vm, vm->cageBase, regs[c + 1u], &v);
            if (r == 0) how = CH_FOR_OF_ARRAY;
        } else if (nextKind == CH_NATIVE_FAST_MAP_ITER_NEXT || nextKind == CH_NATIVE_FAST_SET_ITER_NEXT) {
            const uint32_t isSet = nextKind == CH_NATIVE_FAST_SET_ITER_NEXT;
            r = ch_interp_coll_values_step(vm, vm->cageBase, regs[c + 1u], isSet, &v);
            if (r == 0) {
                how = ch_interp_for_of_coll_kind(vm->cageBase, regs[c + 1u], isSet);
            } else if (!isSet) {
                r = ch_interp_for_of_map_entries(vm, vm->cageBase, regs[c + 1u], &v);
                if (r == 0) how = CH_FOR_OF_ENTRIES;
            }
        }
        if (r < 0) r = ch_interp_array_iter_step(vm, regs[c], regs[c + 1u], regs[c + 2u], &v);
        if (__builtin_expect(r < 0, 0)) goto L_call;
        stepDone = r;
        stepVal = v;
        stepHow = how;
    }
}

/* What a fused iterator step does after the step itself. `w` is its CALL, and `ip` is after it. */
L_x_iter_step_finish: {
    const uint32_t op = OP_OF(w);
    const uint32_t wd = ip[0];
    regs[A_OF(w)] = stepHow;
    regs[A_OF(wd)] = stepDone != 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (op == CH_XOP_ITER_STEP_NOT) {
        const uint32_t wn = ip[2], wj = ip[3];
        regs[A_OF(wn)] = stepDone != 0 ? CH_ETAG_FALSE : CH_ETAG_TRUE;
        if (stepDone != 0) {
            ip = ip + 4 + SBX_OF(wj);
            DISPATCH();
        }
        ip += 4;
    } else {
        const uint32_t wj = ip[2];
        if (stepDone != 0) {
            ip = ip + 3 + SBX_OF(wj);
            DISPATCH();
        }
        ip += 3;
    }
    if (op != CH_XOP_ITER_STEP) {
        const uint32_t wi = ip[0];
        const uint32_t k = B_OF(wi);
        regs[A_OF(wi)] = k == 1 ? CH_ETAG_NULL : k == 2 ? CH_ETAG_FALSE : k == 3 ? CH_ETAG_TRUE : k == 4 ? CH_ETAG_EMPTY : CH_ETAG_UNDEFINED;
        ip++;
    }
    regs[A_OF(ip[0])] = stepVal;
    ip += 2;
    DISPATCH();
}

/* The result of a generator step (CH_XOP_STEP_RESULT). */
L_x_step_result: {
    if (__builtin_expect(!ch_interp_step_value(fp, regs, w, ip), 0)) goto L_new_object;
    ip += 4;
    DISPATCH();
}

/* Runs the frame that ch_interp_gen_frame pushed. */
L_x_gen_frame: {
    fp = fp + 1;
    vm->fp = fp;
    fm = &vm->funcs[fp->fnId];
    ip = fm->code;
    regs = fp->regs;
    ics = fm->ics;
    DISPATCH();
}

/* Closure creation (CH_XOP_NEW_CLOSURE_UPVALS): allocates the closure as NEW_CLOSURE does, then runs
 * the SET_CL_UPVAL instructions on it that follow. The closure is new in the nursery and nothing here
 * can collect, so the upvalue stores need no write barrier. A value that needs a heap box stops the
 * run; its SET_CL_UPVAL and the rest take the canonical handler. */
L_x_new_closure_upvals: {
    const uint8_t a = A_OF(w);
    uint64_t out = CH_ETAG_UNDEFINED;
    if (__builtin_expect(!ch_new_closure_fast(vm, fm->closureBase + BX_OF(w), &out), 0)) goto L_new_closure;
    regs[a] = out;
    uint8_t *const upvals = vm->cageBase + ch_as_ptr(out) + sizeof(ChClosureCell);
    const uint32_t parentCl = fp->closure;
    for (;;) {
        const uint32_t wu = ip[0];
        const uint32_t opu = OP_OF(wu);
        if (opu == CH_OP_SET_CL_UPVAL && A_OF(wu) == a) {
            uint32_t sv;
            if (__builtin_expect(!ch_try_pack_sv_fast(vm, regs[C_OF(wu)], &sv), 0)) break;
            memcpy(upvals + (size_t)B_OF(wu) * 4u, &sv, 4);
            ip++;
        } else if (opu == CH_OP_GET_UPVAL && A_OF(wu) != a && parentCl != 0u &&
                   OP_OF(ip[1]) == CH_OP_SET_CL_UPVAL && A_OF(ip[1]) == a && C_OF(ip[1]) == A_OF(wu)) {
            uint32_t sv;
            memcpy(&sv, vm->cageBase + parentCl + sizeof(ChClosureCell) + (size_t)B_OF(wu) * 4u, 4);
            if (__builtin_expect((sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE, 0)) break;
            regs[A_OF(wu)] = ch_unpack_sv_hot(vm->cageBase, sv);
            memcpy(upvals + (size_t)B_OF(ip[1]) * 4u, &sv, 4);
            ip += 2;
        } else {
            break;
        }
    }
    DISPATCH();
}

/* Type tests (CH_XOP_TYPEOF_IS and _JMP): the TYPEOF, LOAD_STR, and compare in one handler, plus the
 * conditional jump for the _JMP form. All three registers get the values that the canonical
 * instructions would write. A string from the pool that is not one of the typeof results simply
 * compares unequal. */
L_x_typeof_is: {
    const uint64_t t = ch_typeof_fast(vm, vm->cageBase, regs[B_OF(w)]);
    regs[A_OF(w)] = t;
    const uint32_t w2 = ip[0];
    const uint32_t idx = BX_OF(w2);
    if (__builtin_expect(fm->strPool == NULL || idx >= fm->numStrings, 0)) DISPATCH();
    const uint64_t k = fm->strPool[idx];
    if (__builtin_expect(k == 0u, 0)) DISPATCH();
    regs[A_OF(w2)] = k;
    const uint32_t w3 = ip[1];
    const int eq = t == k || (ch_is_string(k) && ch_str_eq_fast(vm->cageBase, t, k));
    const int cond = (OP_OF(w3) == CH_OP_STRICT_EQ) ? eq : !eq;
    regs[A_OF(w3)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    if (OP_OF(w) == CH_XOP_TYPEOF_IS) {
        ip += 2;
        DISPATCH();
    }
    const uint32_t w4 = ip[2];
    if ((OP_OF(w4) == CH_OP_JMP_TRUE) == cond) {
        const int16_t off = SBX_OF(w4);
        if (__builtin_expect(off < 0 && (vm->hasFuelLimit | vm->debugFlags), 0)) {
            /* Let the canonical jump charge the fuel. */
            ip += 2;
            DISPATCH();
        }
        ip += off;
    }
    ip += 3;
    DISPATCH();
}

L_x_ki_set_prop:
L_x_mv_set_prop:
L_x_imm_set_prop:
L_x_str_set_prop: {
    {
        const uint32_t objReg = A_OF(ip[0]);
        const uint64_t objVal = regs[objReg];
        if (__builtin_expect(!ch_is_object(objVal), 0)) goto L_store_item_canonical;
        const uint32_t off = ch_as_ptr(objVal);
        if (__builtin_expect(off == 0, 0)) goto L_store_item_canonical;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (__builtin_expect(hdr.kind != CH_CELL_OBJECT || (hdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0, 0)) goto L_store_item_canonical;
        const uint32_t addKE = (vm->picEpoch << 8) | CH_PIC_ADD_INLINE;
        const uint32_t addProtoKE = (vm->picEpoch << 8) | CH_PIC_ADD_INLINE_PROTO;
        /* Add transitions need slot < capacity; a non-extensible or cached proto object takes none. */
        const uint32_t addCap = (hdr.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_OLD_GEN | CH_FLAG_PROTO_HOLDER)) != 0 ? 0u : (uint32_t)hdr.aux;
        const int ptrNeedsBarrier = (hdr.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN;
        uint8_t *const slots = cage + off + sizeof(ChObjectCell);
        uint32_t objProto;
        memcpy(&objProto, cage + off + offsetof(ChObjectCell, proto), 4);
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
                newShape = e0->aux;
                if (ke == addProtoKE) {
                    if (__builtin_expect(newShape != objProto, 0)) break;
                    newShape = CH_PIC_ADD_PROTO_SHAPE(slot);
                    slot = CH_PIC_ADD_PROTO_SLOT(slot);
                } else if (__builtin_expect(ke != addKE, 0)) {
                    break;
                }
                if (__builtin_expect(slot >= addCap, 0)) break;
            }
            uint64_t v;
            uint32_t sv;
            const uint32_t kind = OP_OF(w) - CH_XOP_KI_SET_PROP;
            if (kind == 0u) {
                /* LOAD_INT: an int16, always in the SMI range. */
                const int32_t k = SBX_OF(w);
                v = ch_f64_to_u64_nonan((double)k);
                sv = ((uint32_t)k << 3) | CH_STAG_SMI;
            } else if (kind == 1u) {
                v = regs[B_OF(w)];
                if (__builtin_expect(!ch_interp_pack_sv_noalloc(v, &sv), 0)) break;
            } else if (kind == 2u) {
                /* LOAD_IMM: undefined, null, false, true (the hole and unknown codes take L_load_imm). */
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
            regs[A_OF(w)] = v;
            memcpy(slots + (size_t)slot * 4u, &sv, 4);
            shape = newShape;
            ip += 2;
            /* The next instruction is a store item on the same object: run it here. */
            const uint32_t nw = ip[0];
            if (OP_OF(nw) - CH_XOP_KI_SET_PROP >= 4u || A_OF(ip[1]) != objReg) {
                if (shape != shape0) {
                    memcpy(cage + off + offsetof(ChCellHeader, extra), &shape, sizeof(shape));
                }
                DISPATCH();
            }
            w = nw;
            ip++;
        }
        if (shape != shape0) {
            memcpy(cage + off + offsetof(ChCellHeader, extra), &shape, sizeof(shape));
        }
    }
L_store_item_canonical:
    CH_SLOW_PATH_BARRIER();
    switch (OP_OF(w) - CH_XOP_KI_SET_PROP) {
        case 0u: goto L_load_int;
        case 1u: goto L_move;
        case 2u: goto L_load_imm;
        default: goto L_load_str;
    }
}

/* Loop back edge: INC_REG + JMP + the loop header at the jump target (see CH_XOP_INC_LOOP_*).
 * `w` is the INC_REG word (SBX_OF(w) is the JMP's offset), `ip` points at the JMP, and `hp` at the
 * header. The handler runs the instructions in their canonical order with the same register writes,
 * and reads each operand register only after the earlier writes. So each fallback resumes at the
 * first canonical instruction that is not done yet:
 *   - the loop register is not a number: INC_REG (nothing done yet);
 *   - a fuel limit is set: the JMP, which charges the fuel and then runs the header;
 *   - the header's fast path does not apply: the header instruction that is not done yet. */
#define CH_INC_LOOP_BEGIN(LABEL) \
LABEL: { \
    { \
        const uint8_t ia = A_OF(w); \
        const uint64_t iv = regs[ia]; \
        if (__builtin_expect(!ch_is_number(iv), 0)) goto L_inc_reg; \
        regs[ia] = ch_f64_to_u64_nonan(ch_u64_to_f64(iv) + 1.0); \
        if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) DISPATCH(); \
        const uint32_t *hp = ip + 1 + SBX_OF(w);

/* The compare is hp[CW] and its JMP_FALSE is hp[CW + 1]. RHS_KNOWN is 1 when the compare's right
 * operand is the header register that the handler just wrote with the double RHS (the fusion pass
 * checks this), so the handler uses RHS without loading it back. */
#define CH_INC_LOOP_END(CMP, CW, RHS_KNOWN, RHS) \
        { \
            const uint32_t wc = hp[CW]; \
            const uint64_t lb = regs[B_OF(wc)]; \
            const uint64_t rb = (RHS_KNOWN) ? 0 : regs[C_OF(wc)]; \
            if (__builtin_expect(ch_is_number(lb) && ((RHS_KNOWN) || ch_is_number(rb)), 1)) { \
                const double rd = (RHS_KNOWN) ? (RHS) : ch_u64_to_f64(rb); \
                const int cond = (ch_u64_to_f64(lb) CMP rd); \
                regs[A_OF(wc)] = cond ? CH_ETAG_TRUE : CH_ETAG_FALSE; \
                ip = hp + (CW) + 2; \
                if (__builtin_expect(!cond, 0)) ip += SBX_OF(hp[(CW) + 1]); \
                DISPATCH(); \
            } \
            ip = hp + (CW); \
            DISPATCH(); \
        } \
    } \
}

#define CH_INC_LOOP_KI(LABEL, CMP) \
CH_INC_LOOP_BEGIN(LABEL) \
        const uint32_t h0 = hp[0]; \
        const double kd = (double)SBX_OF(h0); \
        regs[A_OF(h0)] = ch_f64_to_u64_nonan(kd); \
CH_INC_LOOP_END(CMP, 1, 1, kd)

#define CH_INC_LOOP_KC(LABEL, CMP) \
CH_INC_LOOP_BEGIN(LABEL) \
        const uint32_t h0 = hp[0]; \
        const uint64_t kb = ch_f64_to_u64_nonan(fm->consts[BX_OF(h0)]); \
        regs[A_OF(h0)] = kb; \
CH_INC_LOOP_END(CMP, 1, 1, ch_u64_to_f64(kb))

#define CH_INC_LOOP_R(LABEL, CMP) \
CH_INC_LOOP_BEGIN(LABEL) \
CH_INC_LOOP_END(CMP, 0, 0, 0.0)

#define CH_INC_LOOP_LEN(LABEL, CMP) \
CH_INC_LOOP_BEGIN(LABEL) \
        const uint32_t h0 = hp[0]; \
        uint64_t lenBits; \
        if (__builtin_expect(!ch_interp_fast_length(cage, regs[B_OF(h0)], &lenBits), 0)) { \
            ip = hp; \
            DISPATCH(); \
        } \
        regs[A_OF(h0)] = lenBits; \
CH_INC_LOOP_END(CMP, 1, 1, ch_u64_to_f64(lenBits))

#define CH_INC_LOOP_UPVAL(LABEL, CMP) \
CH_INC_LOOP_BEGIN(LABEL) \
        const uint32_t h0 = hp[0]; \
        const uint32_t h1 = hp[1]; \
        const uint32_t clOff = fp->closure; \
        if (__builtin_expect(clOff == 0u, 0)) { ip = hp; DISPATCH(); } \
        uint32_t uvSv; \
        memcpy(&uvSv, cage + clOff + sizeof(ChClosureCell) + (size_t)B_OF(h0) * 4u, 4); \
        if (__builtin_expect((uvSv & CH_STAG_MASK) != CH_STAG_CELL, 0)) { ip = hp; DISPATCH(); } \
        const uint32_t cellOff = uvSv & ~7u; \
        regs[A_OF(h0)] = CH_PTAG_CELL | (uint64_t)cellOff; \
        uint32_t csv; \
        memcpy(&csv, cage + cellOff + offsetof(ChUpvalCell, slot), 4); \
        if (__builtin_expect(csv == CH_SV_EMPTY, 0)) { ip = hp + 1; DISPATCH(); } \
        const uint64_t upVal = ch_unpack_sv_hot(cage, csv); \
        regs[A_OF(h1)] = upVal; \
        if (__builtin_expect(!ch_is_number(upVal), 0)) { ip = hp + 2; DISPATCH(); } \
CH_INC_LOOP_END(CMP, 2, 1, ch_u64_to_f64(upVal))

CH_INC_LOOP_KI(L_x_inc_loop_ki_lt, <)
CH_INC_LOOP_KI(L_x_inc_loop_ki_le, <=)
CH_INC_LOOP_KC(L_x_inc_loop_kc_lt, <)
CH_INC_LOOP_KC(L_x_inc_loop_kc_le, <=)
CH_INC_LOOP_R(L_x_inc_loop_r_lt, <)
CH_INC_LOOP_R(L_x_inc_loop_r_le, <=)
CH_INC_LOOP_LEN(L_x_inc_loop_len_lt, <)
CH_INC_LOOP_LEN(L_x_inc_loop_len_le, <=)
CH_INC_LOOP_UPVAL(L_x_inc_loop_upval_lt, <)
CH_INC_LOOP_UPVAL(L_x_inc_loop_upval_le, <=)
#undef CH_INC_LOOP_UPVAL
#undef CH_INC_LOOP_KI
#undef CH_INC_LOOP_KC
#undef CH_INC_LOOP_R
#undef CH_INC_LOOP_LEN
#undef CH_INC_LOOP_BEGIN
#undef CH_INC_LOOP_END

/* LOAD_INT k, imm (>= 0); GET_ELEM dst, arr, k. Skips double-to-uint32 conversion. */
L_x_ki_get_elem: {
    const uint32_t idx = (uint32_t)SBX_OF(w);
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)idx);
    const uint32_t w2 = ip[0];
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_get_elem_array_idx(cage, regs[B_OF(w2)], idx, &hitVal), 1)) {
        regs[A_OF(w2)] = hitVal;
        ip++;
        DISPATCH();
    }
    DISPATCH();
}

/* INC_REG i; GET_ELEM dst, arr, i (`arr[++i]`). */
L_x_inc_get_elem: {
    const uint8_t ir = A_OF(w);
    const uint64_t iv = regs[ir];
    if (__builtin_expect(!ch_is_number(iv), 0)) goto L_inc_reg;
    const double nv = ch_u64_to_f64(iv) + 1.0;
    regs[ir] = ch_f64_to_u64_nonan(nv);
    uint32_t idx;
    uint64_t hitVal;
    const uint32_t w2 = ip[0];
    if (__builtin_expect(ch_interp_array_index(nv, &idx) && ch_interp_get_elem_array_idx(cage, regs[B_OF(w2)], idx, &hitVal), 1)) {
        regs[A_OF(w2)] = hitVal;
        ip++;
        DISPATCH();
    }
    DISPATCH();
}

/* MOVE tmp, i; INC_REG i; GET_ELEM dst, arr, tmp (`arr[i++]`). */
L_x_postinc_get_elem: {
    const uint8_t tmp = A_OF(w);
    const uint8_t ir = B_OF(w);
    const uint64_t iv = regs[ir];
    regs[tmp] = iv;
    if (__builtin_expect(!ch_is_number(iv), 0)) DISPATCH();
    const double ov = ch_u64_to_f64(iv);
    regs[ir] = ch_f64_to_u64_nonan(ov + 1.0);
    uint32_t idx;
    uint64_t hitVal;
    const uint32_t w3 = ip[1];
    if (__builtin_expect(ch_interp_array_index(ov, &idx) && ch_interp_get_elem_array_idx(cage, regs[B_OF(w3)], idx, &hitVal), 1)) {
        regs[A_OF(w3)] = hitVal;
        ip += 2;
        DISPATCH();
    }
    ip++;
    DISPATCH();
}

/* DEC_REG r; LOAD_INT k, imm; GE/GT c, r, k; JMP_FALSE c, exitOff (`while (--n >= 0)`). */
#define CH_DEC_KI_CMP_JF(LABEL, CMP) \
LABEL: { \
    const uint8_t r = A_OF(w); \
    const uint64_t rv = regs[r]; \
    if (__builtin_expect(!ch_is_number(rv), 0)) goto L_dec_reg; \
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
            DISPATCH(); \
        } \
        ip += 3 + off; \
        DISPATCH(); \
    } \
    ip += 3; \
    DISPATCH(); \
}

CH_DEC_KI_CMP_JF(L_x_dec_ki_ge_jf, >=)
CH_DEC_KI_CMP_JF(L_x_dec_ki_gt_jf, >)
#undef CH_DEC_KI_CMP_JF

/* Backward JMP targeting a CH_XOP_DEC_KI_GE_JF / _GT_JF loop header. */
#define CH_JMP_DEC_LOOP(LABEL, CMP) \
LABEL: { \
    if (__builtin_expect((vm->hasFuelLimit | vm->debugFlags) != 0u, 0)) goto L_jmp; \
    const uint32_t *hp = ip + SBX_OF(w); \
    const uint8_t r = A_OF(hp[0]); \
    const uint64_t rv = regs[r]; \
    if (__builtin_expect(!ch_is_number(rv), 0)) { \
        ip = hp; \
        DISPATCH(); \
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
    DISPATCH(); \
}

CH_JMP_DEC_LOOP(L_x_jmp_dec_loop_ge, >=)
CH_JMP_DEC_LOOP(L_x_jmp_dec_loop_gt, >)
#undef CH_JMP_DEC_LOOP

L_x_this_get_prop: {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) goto L_load_this;
    regs[A_OF(w)] = tv;
    if (__builtin_expect(ics != NULL, 1)) {
        const uint32_t w2 = ip[0];
        uint64_t hitVal;
        if (__builtin_expect(ch_pic_get_prop_own4(cage, tv, &ics[ip[1] >> 16], &hitVal), 1)) {
            regs[A_OF(w2)] = hitVal;
            ip += 2;
            DISPATCH();
        }
    }
    DISPATCH();
}

L_x_this_set_prop: {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) goto L_load_this;
    regs[A_OF(w)] = tv;
    if (__builtin_expect(ics != NULL && ch_interp_set_prop_fast(vm, cage, tv, regs[B_OF(ip[0])], &ics[ip[1] >> 16]), 1)) {
        ip += 2;
        DISPATCH();
    }
    DISPATCH();
}

L_x_this_call_method: {
    const uint64_t tv = fp->thisVal;
    if (__builtin_expect(!ch_is_object(tv), 0)) goto L_load_this;
    regs[A_OF(w)] = tv;
    w = *ip++;
    if (__builtin_expect(OP_OF(w) != CH_OP_CALL_METHOD, 0)) {
        goto *dispatchTable[OP_OF(w)];
    }
    goto L_call_method;
}

L_x_get_prop_mega: {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_mega_get_own_fast(vm, cage, fm, regs[B_OF(w)], ip[0] & 0xffffu, &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        ip++;
        DISPATCH();
    }
    goto L_get_prop;
}

L_x_call_method_mega: {
    uint32_t clOff;
    if (__builtin_expect(ch_interp_mega_method_closure_off(vm, cage, fm, regs[B_OF(w)], ip[0] & 0xffffu, &clOff), 1)) {
        callDst = A_OF(w);
        callReg = B_OF(w);
        callArgStart = (uint8_t)(callReg + 1u);
        callArgc = C_OF(w);
        callThis = regs[callReg];
        callCallee = CH_PTAG_CLOSURE | (uint64_t)clOff;
        ip++;
        goto L_do_call;
    }
    goto L_call_method;
}

L_x_call_method_jsi: {
    if (__builtin_expect(ics != NULL && vm->jsiHostCallFast != NULL && vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t thisVal = regs[reg];
        uint32_t fnOff;
        if (__builtin_expect(ch_interp_get_jsi_method_off(cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &fnOff) && fnOff != 0u, 1)) {
            ChCellHeader hhdr;
            memcpy(&hhdr, cage + fnOff, sizeof(hhdr));
            if (__builtin_expect(hhdr.kind == CH_CELL_NATIVE_FN &&
                    (hhdr.flags & CH_FLAG_JSI_HOST_FN) != 0u &&
                    hhdr.aux != CH_JSI_FN_AUX_CLASS &&
                    hhdr.extra < vm->jsiHostFnCount, 1)) {
                void *hctx = vm->jsiHostFnCtxs[hhdr.extra];
                if (__builtin_expect(hctx != NULL, 1)) {
                    const uint8_t dst = A_OF(w);
                    const uint8_t argc = C_OF(w);
                    ip++;
                    ch_sync_before_slow(vm, fp, ip);
                    uint64_t hout = CH_ETAG_UNDEFINED;
                    HANDLE_STATUS(vm->jsiHostCallFast(vm, hctx, thisVal, &regs[(uint8_t)(reg + 1u)], argc, &hout));
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    ics = fm->ics;
                    regs[dst] = hout;
                    DISPATCH();
                }
            }
        }
    }
    goto L_call_method;
}

L_x_call_method_builtin: {
    if (__builtin_expect(ics != NULL && vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t thisVal = regs[reg];
        uint32_t fnOff;
        if (__builtin_expect(ch_interp_get_builtin_method_off(vm, cage, vm->picEpoch, thisVal, &ics[ip[0] >> 16], &fnOff), 1)) {
            ChCellHeader nhdr;
            memcpy(&nhdr, cage + fnOff, sizeof(nhdr));
            if (__builtin_expect(nhdr.kind == CH_CELL_NATIVE_FN &&
                    (nhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                    nhdr.aux != CH_NATIVE_FAST_NONE, 1)) {
                const uint8_t dst = A_OF(w);
                const uint8_t argc = C_OF(w);
                const uint16_t bKind = nhdr.aux;
                uint64_t out = CH_ETAG_UNDEFINED;
                if (bKind == CH_NATIVE_FAST_ARRAY_PUSH && argc == 1u) {
                    if (__builtin_expect(ch_try_array_append_fast(vm, cage, thisVal, regs[reg + 1u], &out), 1)) {
                        ip++;
                        regs[dst] = out;
                        DISPATCH();
                    }
                } else if ((bKind >= CH_NATIVE_FAST_MAP_GET && bKind <= CH_NATIVE_FAST_SET_ADD) ||
                           bKind == CH_NATIVE_FAST_MAP_DELETE || bKind == CH_NATIVE_FAST_SET_DELETE ||
                           (bKind >= CH_NATIVE_FAST_WEAKMAP_GET && bKind <= CH_NATIVE_FAST_WEAKMAP_DELETE) ||
                           (bKind >= CH_NATIVE_FAST_WEAKSET_HAS && bKind <= CH_NATIVE_FAST_WEAKSET_DELETE)) {
                    if (__builtin_expect(ch_interp_coll_op(vm, bKind, thisVal, &regs[reg + 1u], argc, &out), 1)) {
                        ip++;
                        regs[dst] = out;
                        DISPATCH();
                    }
                } else if ((bKind >= CH_NATIVE_FAST_ARRAY_FOR_EACH && bKind <= CH_NATIVE_FAST_ARRAY_FIND_INDEX) ||
                           bKind == CH_NATIVE_FAST_ARRAY_REDUCE || bKind == CH_NATIVE_FAST_ARRAY_FLAT_MAP ||
                           (bKind >= CH_NATIVE_FAST_ARRAY_FIND_LAST && bKind <= CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT)) {
                    ip++;
                    const int32_t st = ch_interp_array_iter(vm, fp, ip, bKind, thisVal, &regs[reg + 1u], argc, &out);
                    if (st != CH_DISPATCH_FALLBACK) {
                        HANDLE_STATUS(st);
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ics = fm->ics;
                        regs[dst] = out;
                        DISPATCH();
                    }
                    ip--;
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    ics = fm->ics;
                } else if (bKind == CH_NATIVE_FAST_MAP_FOR_EACH || bKind == CH_NATIVE_FAST_SET_FOR_EACH) {
                    ip++;
                    const int32_t st = ch_interp_coll_for_each(vm, fp, ip, bKind, thisVal, &regs[reg + 1u], argc, &out);
                    if (st != CH_DISPATCH_FALLBACK) {
                        HANDLE_STATUS(st);
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ics = fm->ics;
                        regs[dst] = out;
                        DISPATCH();
                    }
                    ip--;
                    cage = vm->cageBase;
                    fm = &vm->funcs[fp->fnId];
                    ics = fm->ics;
                } else if (bKind == CH_NATIVE_FAST_FN_CALL && ch_is_closure(thisVal)) {
                    const uint32_t clOff = ch_as_ptr(thisVal);
                    if (clOff != 0u) {
                        callDst = dst;
                        callReg = reg;
                        callArgStart = argc >= 1u ? (uint8_t)(reg + 2u) : (uint8_t)(reg + 1u);
                        callArgc = argc >= 1u ? (uint8_t)(argc - 1u) : 0u;
                        callThis = argc >= 1u ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                        callCallee = thisVal;
                        ip++;
                        goto L_do_call;
                    }
                } else if (bKind == CH_NATIVE_FAST_FN_CALL && ch_is_object(thisVal)) {
                    const uint32_t toff = ch_as_ptr(thisVal);
                    if (toff != 0u) {
                        ChCellHeader thdr;
                        memcpy(&thdr, cage + toff, sizeof(thdr));
                        if (thdr.kind == CH_CELL_NATIVE_FN &&
                            (thdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                            ch_is_direct_interp_builtin_kind(thdr.aux)) {
                            const uint64_t callThis = argc >= 1u ? regs[(uint8_t)(reg + 1u)] : CH_ETAG_UNDEFINED;
                            const uint64_t *callArgs = argc >= 1u ? &regs[(uint8_t)(reg + 2u)] : &regs[(uint8_t)(reg + 1u)];
                            const uint8_t callArgc = argc >= 1u ? (uint8_t)(argc - 1u) : 0u;
                            if (ch_interp_call_builtin(vm, thdr.aux, callThis, callArgs, callArgc, &out)) {
                                ip++;
                                regs[dst] = out;
                                DISPATCH();
                            }
                        }
                    }
                } else if (bKind == CH_NATIVE_FAST_FN_APPLY || bKind == CH_NATIVE_FAST_REFLECT_APPLY) {
                    if (ch_interp_apply_frame(vm, fp, ip + 1, ics, bKind, thisVal, &regs[(uint8_t)(reg + 1u)], argc, dst) != NULL) {
                        fp = fp + 1;
                        vm->fp = fp;
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ip = fm->code;
                        regs = fp->regs;
                        ics = fm->ics;
                        DISPATCH();
                    }
                } else if (bKind == CH_NATIVE_FAST_REGEXP_EXEC) {
                    if (ch_interp_regexp_exec_tail(vm, fp, fm, ip + 1, dst, thisVal, &regs[reg + 1u], argc, &out)) {
                        ip++;
                        regs[dst] = out;
                        DISPATCH();
                    }
                } else if (bKind == CH_NATIVE_FAST_STR_REPLACE) {
                    if (ch_interp_str_replace_tail(vm, fp, fm, ip + 1, dst, thisVal, &regs[reg + 1u], argc, &out)) {
                        ip++;
                        regs[dst] = out;
                        DISPATCH();
                    }
                } else if (ch_interp_call_builtin(vm, bKind, thisVal, &regs[reg + 1u], argc, &out)) {
                    ip++;
                    regs[dst] = out;
                    DISPATCH();
                }
            }
        }
    }
    goto L_call_method;
}

L_x_call_method_map_get: {
    if (__builtin_expect(ics != NULL && vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t thisVal = regs[reg];
        if (ch_interp_map_method_table(vm, cage, thisVal, &ics[ip[0] >> 16], CH_NATIVE_FAST_MAP_GET) != NULL) {
            uint64_t out = CH_ETAG_UNDEFINED;
            if (__builtin_expect(ch_interp_coll_op(vm, CH_NATIVE_FAST_MAP_GET, thisVal, &regs[reg + 1u], C_OF(w), &out), 1)) {
                ip++;
                regs[A_OF(w)] = out;
                DISPATCH();
            }
        }
    }
    goto L_call_method;
}

L_x_call_method_map_set: {
    if (__builtin_expect(ics != NULL && vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t thisVal = regs[reg];
        if (ch_interp_map_method_table(vm, cage, thisVal, &ics[ip[0] >> 16], CH_NATIVE_FAST_MAP_SET) != NULL) {
            uint64_t out = CH_ETAG_UNDEFINED;
            if (__builtin_expect(ch_interp_coll_op(vm, CH_NATIVE_FAST_MAP_SET, thisVal, &regs[reg + 1u], C_OF(w), &out), 1)) {
                ip++;
                regs[A_OF(w)] = out;
                DISPATCH();
            }
        }
    }
    goto L_call_method;
}

L_x_call_method_static: {
    uint32_t clOff;
    if (__builtin_expect(ics != NULL && ch_interp_get_static_closure_off(cage, vm->picEpoch, regs[B_OF(w)], &ics[ip[0] >> 16], &clOff), 1)) {
        callDst = A_OF(w);
        callReg = B_OF(w);
        callArgStart = (uint8_t)(callReg + 1u);
        callArgc = C_OF(w);
        callThis = regs[callReg];
        callCallee = CH_PTAG_CLOSURE | (uint64_t)clOff;
        ip++;
        goto L_do_call;
    }
    goto L_call_method;
}

L_x_call_builtin: {
    if (__builtin_expect(vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t callee = regs[reg];
        if (__builtin_expect(ch_is_object(callee), 1)) {
            const uint32_t off = ch_as_ptr(callee);
            if (__builtin_expect(off != 0u, 1)) {
                ChCellHeader nhdr;
                memcpy(&nhdr, cage + off, sizeof(nhdr));
                if (__builtin_expect(nhdr.kind == CH_CELL_NATIVE_FN &&
                        (nhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                        nhdr.aux != CH_NATIVE_FAST_NONE, 1)) {
                    const uint8_t dst = A_OF(w);
                    const uint8_t argc = C_OF(w);
                    const uint16_t bKind = nhdr.aux;
                    if (bKind == CH_NATIVE_FAST_BOUND) {
                        if (ch_interp_bound_frame(vm, fp, ip, ics, off, &regs[reg + 1u], argc, dst) != NULL) {
                            fp = fp + 1;
                            vm->fp = fp;
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ip = fm->code;
                            regs = fp->regs;
                            ics = fm->ics;
                            DISPATCH();
                        }
                    } else if (bKind == CH_NATIVE_FAST_CONSTRUCT_ARGS ||
                        bKind == CH_NATIVE_FAST_CONSTRUCT_FORWARD ||
                        bKind == CH_NATIVE_FAST_REFLECT_CONSTRUCT) {
                        const int direct = bKind == CH_NATIVE_FAST_CONSTRUCT_FORWARD ? 2 : (bKind == CH_NATIVE_FAST_CONSTRUCT_ARGS ? 1 : 0);
                        if (ch_interp_reflect_construct_frame(vm, fp, ip, ics, &regs[reg + 1u], argc, dst, direct) != NULL) {
                            fp = fp + 1;
                            vm->fp = fp;
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ip = fm->code;
                            regs = fp->regs;
                            ics = fm->ics;
                            DISPATCH();
                        }
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ics = fm->ics;
                    } else if (bKind == CH_NATIVE_FAST_REFLECT_APPLY &&
                               ch_interp_apply_frame(vm, fp, ip, ics, bKind, CH_ETAG_UNDEFINED, &regs[reg + 1u], argc, dst) != NULL) {
                        fp = fp + 1;
                        vm->fp = fp;
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ip = fm->code;
                        regs = fp->regs;
                        ics = fm->ics;
                        DISPATCH();
                    } else {
                        uint64_t out = CH_ETAG_UNDEFINED;
                        if (__builtin_expect(ch_interp_call_builtin(vm, bKind, CH_ETAG_UNDEFINED, &regs[reg + 1u], argc, &out), 1)) {
                            regs[dst] = out;
                            DISPATCH();
                        }
                    }
                }
            }
        }
    }
    goto L_call;
}

L_x_get_elem_byval: {
    uint64_t hitVal;
    if (__builtin_expect(ch_interp_byval_get_fast(vm, cage, regs[B_OF(w)], regs[C_OF(w)], 0, &hitVal), 1)) {
        regs[A_OF(w)] = hitVal;
        DISPATCH();
    }
    goto L_get_elem;
}

L_x_set_elem_byval: {
    if (__builtin_expect(ch_interp_byval_set_fast(vm, cage, regs[A_OF(w)], regs[B_OF(w)], 0, regs[C_OF(w)]), 1)) {
        DISPATCH();
    }
    goto L_set_elem;
}

L_x_get_prop_prim: {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_interp_get_prim_method(vm, cage, vm->picEpoch, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            DISPATCH();
        }
    }
    goto L_get_prop;
}

L_x_call_this_builtin: {
    if (__builtin_expect(vm->hasFuelLimit == 0u, 1)) {
        const uint8_t reg = B_OF(w);
        const uint64_t callee = regs[reg];
        if (__builtin_expect(ch_is_object(callee), 1)) {
            const uint32_t off = ch_as_ptr(callee);
            if (__builtin_expect(off != 0u, 1)) {
                ChCellHeader nhdr;
                memcpy(&nhdr, cage + off, sizeof(nhdr));
                if (__builtin_expect(nhdr.kind == CH_CELL_NATIVE_FN &&
                        (nhdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                        nhdr.aux != CH_NATIVE_FAST_NONE, 1)) {
                    const uint8_t dst = A_OF(w);
                    const uint8_t argc = C_OF(w);
                    const uint64_t thisVal = regs[(uint8_t)(reg + 1u)];
                    const uint16_t bKind = nhdr.aux;
                    uint64_t out = CH_ETAG_UNDEFINED;
                    if (bKind == CH_NATIVE_FAST_FN_CALL && ch_is_closure(thisVal)) {
                        callDst = dst;
                        callReg = reg;
                        callArgStart = argc >= 1u ? (uint8_t)(reg + 3u) : (uint8_t)(reg + 2u);
                        callArgc = argc >= 1u ? (uint8_t)(argc - 1u) : 0u;
                        callThis = argc >= 1u ? regs[(uint8_t)(reg + 2u)] : CH_ETAG_UNDEFINED;
                        callCallee = thisVal;
                        goto L_do_call;
                    } else if (bKind == CH_NATIVE_FAST_FN_CALL && ch_is_object(thisVal)) {
                        const uint32_t toff = ch_as_ptr(thisVal);
                        if (toff != 0u) {
                            ChCellHeader thdr;
                            memcpy(&thdr, cage + toff, sizeof(thdr));
                            if (thdr.kind == CH_CELL_NATIVE_FN &&
                                (thdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                                ch_is_direct_interp_builtin_kind(thdr.aux)) {
                                const uint64_t callThisArg = argc >= 1u ? regs[(uint8_t)(reg + 2u)] : CH_ETAG_UNDEFINED;
                                const uint64_t *callArgs = argc >= 1u ? &regs[(uint8_t)(reg + 3u)] : &regs[(uint8_t)(reg + 2u)];
                                const uint8_t callArgc = argc >= 1u ? (uint8_t)(argc - 1u) : 0u;
                                if (ch_interp_call_builtin(vm, thdr.aux, callThisArg, callArgs, callArgc, &out)) {
                                    regs[dst] = out;
                                    DISPATCH();
                                }
                            }
                        }
                    } else if (bKind == CH_NATIVE_FAST_FN_APPLY || bKind == CH_NATIVE_FAST_REFLECT_APPLY) {
                        if (ch_interp_apply_frame(vm, fp, ip, ics, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, dst) != NULL) {
                            fp = fp + 1;
                            vm->fp = fp;
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ip = fm->code;
                            regs = fp->regs;
                            ics = fm->ics;
                            DISPATCH();
                        }
                    } else if (bKind == CH_NATIVE_FAST_BOUND) {
                        if (ch_interp_bound_frame(vm, fp, ip, ics, off, &regs[(uint8_t)(reg + 2u)], argc, dst) != NULL) {
                            fp = fp + 1;
                            vm->fp = fp;
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ip = fm->code;
                            regs = fp->regs;
                            ics = fm->ics;
                            DISPATCH();
                        }
                    } else if ((bKind >= CH_NATIVE_FAST_ARRAY_FOR_EACH && bKind <= CH_NATIVE_FAST_ARRAY_FIND_INDEX) ||
                               bKind == CH_NATIVE_FAST_ARRAY_REDUCE || bKind == CH_NATIVE_FAST_ARRAY_FLAT_MAP ||
                               (bKind >= CH_NATIVE_FAST_ARRAY_FIND_LAST && bKind <= CH_NATIVE_FAST_ARRAY_REDUCE_RIGHT)) {
                        const int32_t st = ch_interp_array_iter(vm, fp, ip, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out);
                        if (st != CH_DISPATCH_FALLBACK) {
                            HANDLE_STATUS(st);
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ics = fm->ics;
                            regs[dst] = out;
                            DISPATCH();
                        }
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ics = fm->ics;
                    } else if (bKind == CH_NATIVE_FAST_MAP_FOR_EACH || bKind == CH_NATIVE_FAST_SET_FOR_EACH) {
                        const int32_t st = ch_interp_coll_for_each(vm, fp, ip, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out);
                        if (st != CH_DISPATCH_FALLBACK) {
                            HANDLE_STATUS(st);
                            cage = vm->cageBase;
                            fm = &vm->funcs[fp->fnId];
                            ics = fm->ics;
                            regs[dst] = out;
                            DISPATCH();
                        }
                        cage = vm->cageBase;
                        fm = &vm->funcs[fp->fnId];
                        ics = fm->ics;
                    } else if (ch_interp_call_builtin(vm, bKind, thisVal, &regs[(uint8_t)(reg + 2u)], argc, &out)) {
                        regs[dst] = out;
                        DISPATCH();
                    }
                }
            }
        }
    }
    goto L_call_this;
}

L_x_get_prop_proto: {
    if (__builtin_expect(ics != NULL, 1)) {
        uint64_t hitVal;
        if (__builtin_expect(ch_interp_get_prop_proto_fast(vm, cage, vm->picEpoch, regs[B_OF(w)], &ics[ip[0] >> 16], &hitVal), 1)) {
            regs[A_OF(w)] = hitVal;
            ip++;
            DISPATCH();
        }
    }
    goto L_get_prop;
}

L_x_load_lazy_args: {
    if (__builtin_expect((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u ||
            fp->argPtr == NULL || fp->argPtr == regs, 0)) goto L_load_arguments;
    regs[A_OF(w)] = CH_ETAG_EMPTY;
    DISPATCH();
}

L_x_get_length_args: {
    if (__builtin_expect(regs[B_OF(w)] != CH_ETAG_EMPTY, 0)) goto L_get_length;
    regs[A_OF(w)] = ch_f64_to_u64_nonan((double)fp->argc);
    DISPATCH();
}

L_x_get_elem_args: {
    if (__builtin_expect(regs[B_OF(w)] != CH_ETAG_EMPTY, 0)) goto L_get_elem;
    const uint64_t kv = regs[C_OF(w)];
    uint32_t idx;
    if (__builtin_expect(ch_is_number(kv) && ch_interp_array_index(ch_u64_to_f64(kv), &idx) && idx < fp->argc, 1)) {
        regs[A_OF(w)] = fp->argPtr[idx];
        DISPATCH();
    }
    uint64_t argsObj = CH_ETAG_UNDEFINED;
    if (!ch_interp_new_arguments(vm, fp, &argsObj)) {
        ch_sync_before_slow(vm, fp, ip);
        HANDLE_STATUS(vm->ops.newArguments(vm, fp, 0xFFFFu, &argsObj));
        cage = vm->cageBase;
    }
    uint64_t out = CH_ETAG_UNDEFINED;
    ch_sync_before_slow(vm, fp, ip);
    HANDLE_STATUS(vm->ops.getElem(vm, argsObj, regs[C_OF(w)], &out));
    cage = vm->cageBase;
    regs[A_OF(w)] = out;
    DISPATCH();
}

L_x_call_apply_lazy_args: {
    const uint8_t reg = B_OF(w);
    if (regs[(uint8_t)(reg + 2u)] == CH_ETAG_EMPTY) {
        uint64_t argsObj = CH_ETAG_UNDEFINED;
        if (!ch_interp_new_arguments(vm, fp, &argsObj)) {
            ch_sync_before_slow(vm, fp, ip);
            HANDLE_STATUS(vm->ops.newArguments(vm, fp, 0xFFFFu, &argsObj));
            cage = vm->cageBase;
        }
        regs[(uint8_t)(reg + 2u)] = argsObj;
    }
    goto L_call_method;
}

#undef DISPATCH
#undef HANDLE_STATUS
}

int32_t chamois_dispatch_run(ChVmState *vm, ChCallFrame *entryFp, uint64_t *outRet) {
    const uint32_t *startIp = vm->funcs[entryFp->fnId].code;
    const int32_t st = chamois_dispatch_run_impl(vm, entryFp, entryFp, startIp, outRet);
    if (__builtin_expect(st != CH_DISPATCH_OK && st != CH_DISPATCH_THROW, 0)) ch_interp_gen_abandon(vm, entryFp);
    return st;
}

int32_t chamois_dispatch_resume(
    ChVmState *vm, ChCallFrame *stopFp, ChCallFrame *startFp,
    const uint32_t *startIp, uint64_t *outRet
) {
    const uint32_t depth = vm->aotDepth;
    vm->aotDepth = ch_interp_resume_depth(vm);
    int32_t st = chamois_dispatch_run_impl(vm, stopFp, startFp, startIp, outRet);
    if (__builtin_expect(st != CH_DISPATCH_OK && st != CH_DISPATCH_THROW, 0)) ch_interp_gen_abandon(vm, stopFp);
    vm->aotDepth = depth;
    vm->fp = stopFp;
    return st;
}
#endif /* CH_HAVE_TAIL_DISPATCH */

/* What a walk over canonical code needs to know about an opcode: the words after the first word, or
 * CH_WALK_VARLEN when they depend on the instruction (ch_insn_word_count). CH_WALK_JUMP marks the
 * jumps and ENTER_TRY. A table, since the load-time passes below read it for each instruction. */
#define CH_WALK_EXTRA_WORDS 0x03u
#define CH_WALK_VARLEN      0x40u
#define CH_WALK_JUMP        0x80u
static const uint8_t ch_walk_info[CH_OP_COUNT] = {
    [CH_OP_GET_PROP] = 1, [CH_OP_SET_PROP] = 1, [CH_OP_CALL_METHOD] = 1,
    [CH_OP_GET_GLOBAL] = 1, [CH_OP_SET_GLOBAL] = 1,
    [CH_OP_SWITCH_INT] = CH_WALK_VARLEN, [CH_OP_SWITCH_STR] = CH_WALK_VARLEN,
    [CH_OP_JMP] = CH_WALK_JUMP, [CH_OP_JMP_FALSE] = CH_WALK_JUMP, [CH_OP_JMP_TRUE] = CH_WALK_JUMP,
    [CH_OP_ENTER_TRY] = CH_WALK_JUMP,
};

/* The length in words of the instruction with the canonical opcode canonOp and the first word w. */
static inline uint32_t ch_interp_insn_words(uint32_t canonOp, uint32_t w) {
    if (canonOp >= CH_OP_COUNT) return 1u;
    const uint32_t info = ch_walk_info[canonOp];
    if (info & CH_WALK_VARLEN) return ch_insn_word_count((w & ~0xffu) | canonOp);
    return 1u + (info & CH_WALK_EXTRA_WORDS);
}

/* The fused opcode (CH_XOP_ITER_STEP*) for the iterator step whose CALL is at pc, or 0. *end gets the
 * first word after the step's last instruction. See the enum for the instruction forms. */
static uint32_t ch_fuse_iter_step(const uint32_t *code, uint32_t codeLen, uint32_t pc, uint32_t doneAtom, uint32_t valueAtom, uint32_t *end) {
    if (doneAtom == UINT32_MAX || valueAtom == UINT32_MAX || pc + 7u > codeLen) return 0;
    const uint32_t w1 = code[pc], w2 = code[pc + 1];
    if (OP_OF(w1) != CH_OP_CALL || C_OF(w1) != 2u || B_OF(w1) > 252u || OP_OF(w2) != CH_OP_GET_PROP) return 0;
    /* w2 reads `done` of the call result s into d. */
    const uint32_t sReg = A_OF(w1), d = A_OF(w2);
    if (B_OF(w2) != sReg || d == sReg || (code[pc + 2] & 0xffffu) != doneAtom) return 0;
    const uint32_t w3 = code[pc + 3];
    uint32_t q; /* index of the LOAD_IMM or value GET_PROP after the jump */
    uint32_t kind;
    if (OP_OF(w3) == CH_OP_JMP_TRUE && A_OF(w3) == d) {
        q = pc + 4u;
        kind = CH_XOP_ITER_STEP;
    } else if (OP_OF(w3) == CH_OP_NOT && B_OF(w3) == d && A_OF(w3) != sReg &&
               OP_OF(code[pc + 4]) == CH_OP_JMP_FALSE && A_OF(code[pc + 4]) == A_OF(w3)) {
        q = pc + 5u;
        kind = CH_XOP_ITER_STEP_NOT;
    } else {
        return 0;
    }
    const uint32_t wq = code[q];
    if (OP_OF(wq) == CH_OP_LOAD_IMM && A_OF(wq) != sReg && B_OF(wq) <= 4u) {
        if (kind == CH_XOP_ITER_STEP) kind = CH_XOP_ITER_STEP_IMM;
        q++;
    } else if (kind == CH_XOP_ITER_STEP_NOT) {
        return 0;
    }
    if (q + 2u > codeLen || OP_OF(code[q]) != CH_OP_GET_PROP || B_OF(code[q]) != sReg ||
        (code[q + 1] & 0xffffu) != valueAtom) {
        return 0;
    }
    *end = q + 2u;
    return kind;
}

/* The CH_XOP_FOR_OF_NEXT word for the LEAVE_TRY and the JMP at pc, or 0 when they are not the end of the
 * body of a for-of loop, or a `continue` in it, whose step this pass already fused. A `continue` jumps to a
 * second JMP: the first JMP gets the offset to the step. */
static uint32_t ch_fuse_for_of_next(uint32_t *code, uint32_t codeLen, uint32_t pc) {
    int64_t t = (int64_t)pc + 2 + SBX_OF(code[pc + 1]);
    for (int hops = 0; hops < 4 && t > (int64_t)pc && t < (int64_t)codeLen && OP_OF(code[t]) == CH_OP_JMP; hops++) {
        t += 1 + SBX_OF(code[t]);
    }
    if (t < 0 || t + 11 > (int64_t)pc || t - (int64_t)pc - 2 < INT16_MIN) return 0;
    const uint32_t *const l = &code[t];
    /* ITER_MOVE3 and ITER_STEP guarantee the forms of the first nine words. */
    if (OP_OF(l[0]) != CH_XOP_ITER_MOVE3 || OP_OF(l[3]) != CH_XOP_ITER_STEP || OP_OF(l[9]) != CH_OP_ENTER_TRY) return 0;
    const uint32_t s = A_OF(l[3]), e = A_OF(l[7]);
    if (e != s + 1u) return 0;
    const uint32_t x = OP_OF(l[10]) == CH_OP_MOVE && B_OF(l[10]) == e ? A_OF(l[10]) : e;
    code[pc + 1] = (code[pc + 1] & 0xffffu) | (uint32_t)(uint16_t)(int16_t)(t - (int64_t)pc - 2) << 16;
    return CH_XOP_FOR_OF_NEXT | (uint32_t)B_OF(l[1]) << 8 | e << 16 | x << 24;
}

/* The fused opcode (CH_XOP_ITER_MOVE2 or CH_XOP_ITER_MOVE3) for the argument MOVEs of an iterator step
 * that start at pc, or 0. *callPc gets the step's CALL, *stepOp the CALL's fused opcode
 * (ch_fuse_iter_step), and *end the first word after the step. Nothing is written to `code`. */
static uint32_t ch_fuse_iter_moves(const uint32_t *code, uint32_t codeLen, uint32_t pc, uint32_t doneAtom, uint32_t valueAtom, uint32_t *callPc, uint32_t *stepOp, uint32_t *end) {
    if (pc + 2u >= codeLen) return 0;
    const uint32_t w1 = code[pc], w2 = code[pc + 1];
    if (OP_OF(w1) != CH_OP_MOVE || OP_OF(w2) != CH_OP_MOVE || A_OF(w2) != A_OF(w1) + 1u) return 0;
    const uint32_t a = A_OF(w1);
    uint32_t cp = pc + 2u, c = a - 1u, k = CH_XOP_ITER_MOVE2;
    if (pc + 3u < codeLen && OP_OF(code[pc + 2]) == CH_OP_MOVE && A_OF(code[pc + 2]) == a + 2u) {
        cp = pc + 3u;
        c = a;
        k = CH_XOP_ITER_MOVE3;
    }
    if (cp < codeLen && a >= 1u && OP_OF(code[cp]) == CH_OP_CALL && B_OF(code[cp]) == c &&
        (k == CH_XOP_ITER_MOVE3 || A_OF(w2) == c + 2u)) {
        const uint32_t op = ch_fuse_iter_step(code, codeLen, cp, doneAtom, valueAtom, end);
        if (op != 0) {
            *callPc = cp;
            *stepOp = op;
            return k;
        }
    }
    return 0;
}

/* 1 when the CALL at pc and the instructions after it are the start of a for-of loop (see
 * CH_XOP_FOR_OF_START). The step is still canonical. */
static int ch_fuse_for_of_start(const uint32_t *code, uint32_t codeLen, uint32_t pc, uint32_t doneAtom, uint32_t valueAtom) {
    const uint32_t w = code[pc];
    if ((uint64_t)pc + 16u > codeLen || OP_OF(w) != CH_OP_CALL || C_OF(w) != 1u || B_OF(w) > 253u ||
        OP_OF(code[pc + 1]) != CH_OP_GET_PROP || B_OF(code[pc + 1]) != A_OF(w) || OP_OF(code[pc + 3]) != CH_OP_GET_GLOBAL) {
        return 0;
    }
    uint32_t l = pc + 5u, callPc = 0, stepOp = 0, end = 0;
    if (OP_OF(code[l]) == CH_OP_LOAD_IMM && B_OF(code[l]) == 0u) l++;
    return ch_fuse_iter_moves(code, codeLen, l, doneAtom, valueAtom, &callPc, &stepOp, &end) == CH_XOP_ITER_MOVE3 && stepOp == CH_XOP_ITER_STEP &&
        end + 1u < codeLen && OP_OF(code[end]) == CH_OP_ENTER_TRY && A_OF(code[l + 7u]) == A_OF(code[l + 3u]) + 1u &&
        B_OF(code[l]) == A_OF(code[pc + 3]) && B_OF(code[l + 1u]) == A_OF(w) && B_OF(code[l + 2u]) == A_OF(code[pc + 1]);
}

/* Whether the instructions from pc are only LOAD_INT, LOAD_IMM, and GET_UPVAL + STORE_CELL pairs up to a RET,
 * and none of them reads or writes the register `result` of the RET. *pairs gets the number of pairs. */
static int ch_fuse_is_step_save(const uint32_t *code, uint32_t codeLen, uint32_t pc, uint32_t *result, uint32_t *pairs) {
    uint64_t seen[4] = { 0 };
    uint32_t n = 0u;
    while (pc < codeLen) {
        const uint32_t w = code[pc], op = OP_OF(w), a = A_OF(w);
        if (op == CH_OP_RET) {
            *result = a;
            *pairs = n;
            return (seen[a >> 6] >> (a & 63u) & 1u) == 0u;
        }
        seen[a >> 6] |= UINT64_C(1) << (a & 63u);
        if (op == CH_OP_LOAD_INT || op == CH_OP_LOAD_IMM) {
            pc++;
        } else if (op == CH_OP_GET_UPVAL && pc + 1u < codeLen && OP_OF(code[pc + 1u]) == CH_OP_STORE_CELL && A_OF(code[pc + 1u]) == a) {
            const uint32_t v = B_OF(code[pc + 1u]);
            seen[v >> 6] |= UINT64_C(1) << (v & 63u);
            n++;
            pc += 2u;
        } else {
            return 0;
        }
    }
    return 0;
}

/* Whether the two SET_PROPs at pc make { value, done } in the register `obj`, and only a RET reads it (see
 * CH_XOP_STEP_RESULT). */
static int ch_fuse_is_step_result(const uint32_t *code, uint32_t codeLen, uint32_t pc, uint32_t obj, uint32_t doneAtom, uint32_t valueAtom) {
    if (doneAtom == UINT32_MAX || valueAtom == UINT32_MAX || pc + 4u >= codeLen ||
        (code[pc + 1u] & 0xffffu) != valueAtom || (code[pc + 3u] & 0xffffu) != doneAtom) {
        return 0;
    }
    const uint32_t w = code[pc + 4u];
    if (OP_OF(w) == CH_OP_RET) return A_OF(w) == obj;
    const int64_t t = (int64_t)pc + 5 + SBX_OF(w);
    uint32_t result, pairs;
    return OP_OF(w) == CH_OP_JMP && t > (int64_t)pc && t < (int64_t)codeLen &&
        ch_fuse_is_step_save(code, codeLen, (uint32_t)t, &result, &pairs) && result == obj;
}

/* Handles the jump or ENTER_TRY at pc for chamois_interp_fuse. Returns 1 when it leads to pc 0.
 *
 * Forward jump threading: a JMP_FALSE / JMP_TRUE whose forward target is another JMP_FALSE /
 * JMP_TRUE on the same register goes straight to where that one leads, since nothing runs in
 * between and the register still holds the value that made the first jump (`a && b` chains in a
 * condition). Only forward targets, so the fuel charges of backward jumps stay the same. The fused
 * handlers read jump offsets from the jump words, so they see the new offsets. */
static inline int ch_fuse_visit_jump(uint32_t *code, uint32_t codeLen, uint32_t pc) {
    const uint32_t w = code[pc];
    const uint32_t op = OP_OF(w);
    if (SBX_OF(w) < 0) return (int64_t)pc + 1 + (int64_t)SBX_OF(w) == 0;
    if (op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE) return 0;
    const int whenTrue = op == CH_OP_JMP_TRUE;
    uint32_t t = pc + 1u + (uint32_t)SBX_OF(w);
    for (int hops = 0; hops < 8 && t < codeLen; hops++) {
        const uint32_t tw = code[t];
        const uint32_t top = OP_OF(tw);
        if ((top != CH_OP_JMP_FALSE && top != CH_OP_JMP_TRUE) || A_OF(tw) != A_OF(w)) break;
        if ((top == CH_OP_JMP_TRUE) == whenTrue) {
            if (SBX_OF(tw) < 0) break;
            t = t + 1u + (uint32_t)SBX_OF(tw);
        } else {
            t = t + 1u;
        }
    }
    const uint32_t off = t - (pc + 1u);
    if (t < codeLen && off <= (uint32_t)INT16_MAX && off != (uint32_t)SBX_OF(w)) {
        code[pc] = (w & 0xffffu) | (off << 16);
    }
    return 0;
}

static const uint32_t ch_interp_prep_stub_word = (uint32_t)CH_XOP_FUSE_ENTRY;
static const uint32_t ch_interp_empty_code_word = (uint32_t)CH_OP_RET;

const uint32_t *chamois_interp_prep_stub_ptr(void) {
    return &ch_interp_prep_stub_word;
}

const uint32_t *chamois_interp_empty_code_ptr(void) {
    return &ch_interp_empty_code_word;
}

uint64_t chamois_chbc_checksum(const uint8_t *bytes, size_t len) {
    const uint64_t kMul1 = 0xFF51AFD7ED558CCDULL;
    const uint64_t kMul2 = 0xC4CEB9FE1A85EC53ULL;
    uint64_t h0 = 0x9E3779B97F4A7C15ULL ^ (uint64_t)len;
    uint64_t h1 = 0xBF58476D1CE4E5B9ULL ^ ((uint64_t)len * kMul1);
    uint64_t h2 = 0x94D049BB133111EBULL ^ ((uint64_t)len * kMul2);
    uint64_t h3 = 0xD6E8FEB86659FD93ULL ^ ((uint64_t)len >> 1);
    size_t i = 0;
    while (i + 32u <= len) {
        uint64_t w0, w1, w2, w3;
        memcpy(&w0, bytes + i, 8);
        memcpy(&w1, bytes + i + 8u, 8);
        memcpy(&w2, bytes + i + 16u, 8);
        memcpy(&w3, bytes + i + 24u, 8);
        h0 = (h0 ^ w0) * kMul1; h0 ^= h0 >> 32;
        h1 = (h1 ^ w1) * kMul1; h1 ^= h1 >> 32;
        h2 = (h2 ^ w2) * kMul1; h2 ^= h2 >> 32;
        h3 = (h3 ^ w3) * kMul1; h3 ^= h3 >> 32;
        i += 32u;
    }
    uint64_t h = h0 ^ (h1 * kMul2);
    h ^= h >> 31;
    h = (h ^ h2) * kMul1;
    h ^= h >> 32;
    h = (h ^ h3) * kMul2;
    h ^= h >> 29;
    while (i + 8u <= len) {
        uint64_t w;
        memcpy(&w, bytes + i, 8);
        h = (h ^ w) * kMul1;
        h ^= h >> 32;
        i += 8u;
    }
    while (i < len) {
        h = (h ^ (uint64_t)bytes[i]) * kMul2;
        i += 1u;
    }
    return h ^ (h >> 29);
}

int32_t chamois_verify_and_scan_atoms(
    const uint32_t *code,
    uint32_t codeLen,
    uint16_t numRegs,
    uint16_t numParams,
    uint32_t constCount,
    uint32_t stringCount,
    uint32_t atomCount,
    uint32_t functionCount,
    uint16_t numICs,
    uint32_t closureBase,
    uint32_t litObjCount,
    uint32_t litArrCount,
    const uint32_t *atomMap,
    uint32_t *missingAtoms,
    uint32_t missingCap,
    uint32_t *outMissingCount,
    uint8_t *outHasMoreMissing,
    uint8_t *outEndsWithTerm
) {
    if (numRegs < numParams) return 1;
    uint32_t missingCount = 0;
    uint8_t hasMore = 0;
    if (codeLen == 0u) {
        if (outMissingCount) *outMissingCount = 0u;
        if (outHasMoreMissing) *outHasMoreMissing = 0u;
        if (outEndsWithTerm) *outEndsWithTerm = 1u;
        return 0;
    }
    if (code == NULL) return 2;
    const uint32_t nr = (uint32_t)numRegs;
    const uint32_t nic = (uint32_t)numICs;
    uint32_t lastOp = CH_OP_NOP;
    uint32_t pc = 0;
    while (pc < codeLen) {
        const uint32_t w = code[pc];
        const uint32_t op = w & 0xffu;
        if (__builtin_expect(op >= CH_OP_COUNT, 0)) return 3;
        lastOp = op;
        const uint32_t a = (w >> 8) & 0xffu;
        const uint32_t b = (w >> 16) & 0xffu;
        const uint32_t c = (w >> 24) & 0xffu;
        const uint32_t bx = w >> 16;
        const int32_t sbx = (int32_t)(int16_t)(uint16_t)(w >> 16);

        switch (op) {
            case CH_OP_LOAD_CONST:
                if (__builtin_expect(a >= nr || bx >= constCount, 0)) return 4;
                break;
            case CH_OP_LOAD_INT:
            case CH_OP_LOAD_IMM:
            case CH_OP_LOAD_THIS:
            case CH_OP_RET:
            case CH_OP_THROW:
            case CH_OP_LOAD_ARGUMENTS:
                if (__builtin_expect(a >= nr, 0)) return 5;
                break;
            case CH_OP_INC_REG:
            case CH_OP_DEC_REG:
                if (__builtin_expect(a >= nr || b >= nr, 0)) return 5;
                break;
            case CH_OP_LOAD_STR:
                if (__builtin_expect(a >= nr || bx >= stringCount, 0)) return 6;
                break;
            case CH_OP_MOVE:
            case CH_OP_NEG:
            case CH_OP_NOT:
            case CH_OP_BIT_NOT:
            case CH_OP_GET_LENGTH:
            case CH_OP_ARRAY_PUSH:
            case CH_OP_NEW_CELL:
            case CH_OP_LOAD_CELL:
            case CH_OP_STORE_CELL:
            case CH_OP_TYPEOF:
            case CH_OP_SET_PROTO:
                if (__builtin_expect(a >= nr || b >= nr, 0)) return 7;
                break;
            case CH_OP_ADD:
            case CH_OP_SUB:
            case CH_OP_MUL:
            case CH_OP_DIV:
            case CH_OP_MOD:
            case CH_OP_BIT_AND:
            case CH_OP_BIT_OR:
            case CH_OP_BIT_XOR:
            case CH_OP_SHL:
            case CH_OP_SHR:
            case CH_OP_USHR:
            case CH_OP_LT:
            case CH_OP_LE:
            case CH_OP_GT:
            case CH_OP_GE:
            case CH_OP_EQ:
            case CH_OP_NEQ:
            case CH_OP_STRICT_EQ:
            case CH_OP_STRICT_NEQ:
            case CH_OP_GET_ELEM:
            case CH_OP_SET_ELEM:
            case CH_OP_INSTANCEOF:
            case CH_OP_SUPER_INIT:
                if (__builtin_expect(a >= nr || b >= nr || c >= nr, 0)) return 8;
                break;
            case CH_OP_JMP: {
                const int64_t target = (int64_t)pc + 1 + (int64_t)sbx;
                if (__builtin_expect(target < 0 || target >= (int64_t)codeLen, 0)) return 9;
                break;
            }
            case CH_OP_JMP_FALSE:
            case CH_OP_JMP_TRUE:
            case CH_OP_ENTER_TRY: {
                if (__builtin_expect(a >= nr, 0)) return 10;
                const int64_t target = (int64_t)pc + 1 + (int64_t)sbx;
                if (__builtin_expect(target < 0 || target >= (int64_t)codeLen, 0)) return 11;
                break;
            }
            case CH_OP_GET_PROP:
            case CH_OP_SET_PROP: {
                if (__builtin_expect(a >= nr || b >= nr, 0)) return 12;
                pc++;
                if (__builtin_expect(pc >= codeLen, 0)) return 13;
                const uint32_t ext = code[pc];
                const uint32_t atomIdx = ext & 0xffffu;
                const uint32_t icIdx = ext >> 16;
                if (__builtin_expect(atomIdx >= atomCount || icIdx >= nic, 0)) return 14;
                if (atomMap != NULL && atomMap[atomIdx] == 0u) {
                    if (missingCount < missingCap) {
                        missingAtoms[missingCount++] = atomIdx;
                    } else {
                        hasMore = 1u;
                    }
                }
                break;
            }
            case CH_OP_CALL_METHOD: {
                if (__builtin_expect(a >= nr || b >= nr || (c > 0u && b + c >= nr), 0)) return 15;
                pc++;
                if (__builtin_expect(pc >= codeLen, 0)) return 16;
                const uint32_t ext = code[pc];
                const uint32_t atomIdx = ext & 0xffffu;
                const uint32_t icIdx = ext >> 16;
                if (__builtin_expect(atomIdx >= atomCount || icIdx >= nic, 0)) return 17;
                if (atomMap != NULL && atomMap[atomIdx] == 0u) {
                    if (missingCount < missingCap) {
                        missingAtoms[missingCount++] = atomIdx;
                    } else {
                        hasMore = 1u;
                    }
                }
                break;
            }
            case CH_OP_CALL:
            case CH_OP_CONSTRUCT:
                if (__builtin_expect(a >= nr || b >= nr || (c > 0u && b + c >= nr), 0)) return 18;
                break;
            case CH_OP_CALL_THIS:
            case CH_OP_TAIL_CALL:
                if (__builtin_expect(a >= nr || b >= nr || b + 1u + c >= nr, 0)) return 19;
                break;
            case CH_OP_SWITCH_INT: {
                if (__builtin_expect(a >= nr || bx < 4u || bx > 1024u, 0)) return 29;
                const uint32_t total = 3u + bx;
                if (__builtin_expect(pc + total > codeLen, 0)) return 30;
                const int64_t basePc = (int64_t)(pc + total);
                int32_t defRel;
                memcpy(&defRel, &code[pc + 2u], 4);
                if (__builtin_expect(defRel < 0 || basePc + (int64_t)defRel >= (int64_t)codeLen, 0)) return 31;
                for (uint32_t i = 0; i < bx; i++) {
                    int32_t rel;
                    memcpy(&rel, &code[pc + 3u + i], 4);
                    if (__builtin_expect(rel < 0 || basePc + (int64_t)rel >= (int64_t)codeLen, 0)) return 32;
                }
                pc += total - 1u;
                break;
            }
            case CH_OP_SWITCH_STR: {
                if (__builtin_expect(a >= nr || bx < 3u || bx > 12u, 0)) return 33;
                const uint32_t sz = 1u << bx;
                const uint32_t total = 2u + (sz << 1);
                if (__builtin_expect(pc + total > codeLen, 0)) return 34;
                const int64_t basePc = (int64_t)(pc + total);
                int32_t defRel;
                memcpy(&defRel, &code[pc + 1u], 4);
                if (__builtin_expect(defRel < 0 || basePc + (int64_t)defRel >= (int64_t)codeLen, 0)) return 35;
                int hasEmpty = 0;
                for (uint32_t i = 0; i < sz; i++) {
                    const uint32_t sIdx = code[pc + 2u + (i << 1)];
                    if (sIdx == 0xFFFFFFFFu) {
                        hasEmpty = 1;
                    } else {
                        if (__builtin_expect(sIdx >= stringCount, 0)) return 36;
                        int32_t rel;
                        memcpy(&rel, &code[pc + 3u + (i << 1)], 4);
                        if (__builtin_expect(rel < 0 || basePc + (int64_t)rel >= (int64_t)codeLen, 0)) return 37;
                    }
                }
                if (__builtin_expect(!hasEmpty, 0)) return 38;
                pc += total - 1u;
                break;
            }
            case CH_OP_NEW_CLOSURE:
                if (__builtin_expect(a >= nr || (uint64_t)closureBase + (uint64_t)bx >= (uint64_t)functionCount, 0)) return 20;
                break;
            case CH_OP_NEW_OBJ_BUF:
                if (__builtin_expect(a >= nr || bx >= litObjCount, 0)) return 39;
                break;
            case CH_OP_NEW_ARR_BUF:
                if (__builtin_expect(a >= nr || bx >= litArrCount, 0)) return 40;
                break;
            case CH_OP_GET_GLOBAL:
            case CH_OP_SET_GLOBAL: {
                if (__builtin_expect(a >= nr, 0)) return 21;
                pc++;
                if (__builtin_expect(pc >= codeLen, 0)) return 22;
                const uint32_t ext = code[pc];
                const uint32_t atomIdx = ext & 0xffffu;
                const uint32_t icIdx = ext >> 16;
                if (__builtin_expect(atomIdx >= atomCount || icIdx >= nic, 0)) return 23;
                if (atomMap != NULL && atomMap[atomIdx] == 0u) {
                    if (missingCount < missingCap) {
                        missingAtoms[missingCount++] = atomIdx;
                    } else {
                        hasMore = 1u;
                    }
                }
                break;
            }
            default:
                break;
        }
        pc++;
    }
    if (outMissingCount) *outMissingCount = missingCount;
    if (outHasMoreMissing) *outHasMoreMissing = hasMore;
    if (outEndsWithTerm) {
        *outEndsWithTerm = (lastOp == CH_OP_RET || lastOp == CH_OP_THROW || lastOp == CH_OP_JMP) ? 1u : 0u;
    }
    return 0;
}

static void ch_interp_fuse_lazy_args(ChFuncMeta *fm);

void chamois_interp_fuse_on_entry(uint32_t *code, uint32_t codeLen) {
    if (codeLen == 0u) return;
    code[codeLen] = code[0];
    code[0] = (uint32_t)CH_XOP_FUSE_ENTRY;
}

/* Classifies straight-line tiny leaf functions and plain constructors on canonical bytecode
 * immediately before chamois_interp_fuse. Operands (A/B/C/SBX and ext words) of every matched
 * pattern are preserved verbatim by chamois_interp_fuse so ch_tc_call_leaf_* and
 * ch_tc_construct_leaf can execute them without pushing a ChCallFrame. */
static void ch_interp_classify_leaf_impl(ChFuncMeta *fm) {
    if (fm == NULL) return;
    fm->leafKind = CH_LEAF_NONE;
    fm->leafAux = 0u;
    const uint32_t *code = fm->code;
    const uint32_t len = fm->codeLen;
    if (code == NULL || len < 2u) return;
    if ((fm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u ||
        (fm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0u) {
        return;
    }
    const uint32_t w0 = code[0];
    const uint32_t op0 = OP_OF(w0);
    if (op0 == CH_OP_NOP) return; /* debuggable function with statement markers */
    const uint32_t numParams = fm->numParams;
    const int hasIcs = (fm->ics != NULL);
    const uint32_t numIcs = fm->numIcs;

    /* 1. RET arg (param returned directly without MOVE) */
    if (op0 == CH_OP_RET && A_OF(w0) < numParams) {
        fm->leafKind = CH_LEAF_RET_ARG;
        fm->leafAux = A_OF(w0);
        return;
    }
    /* 2. LOAD_IMM a, k; RET a */
    if (op0 == CH_OP_LOAD_IMM && B_OF(w0) <= 3u &&
        OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
        fm->leafKind = CH_LEAF_RET_IMM;
        fm->leafAux = B_OF(w0);
        return;
    }
    /* 3. LOAD_INT a, sbx; RET a */
    if (op0 == CH_OP_LOAD_INT &&
        OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
        fm->leafKind = CH_LEAF_RET_INT;
        return;
    }
    /* 4. MOVE a, p; RET a */
    if (op0 == CH_OP_MOVE && B_OF(w0) < numParams &&
        OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
        fm->leafKind = CH_LEAF_RET_ARG;
        fm->leafAux = B_OF(w0);
        return;
    }
    /* 5. LOAD_THIS a, k (<=1); RET a */
    if (op0 == CH_OP_LOAD_THIS && B_OF(w0) <= 1u &&
        OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
        fm->leafKind = CH_LEAF_RET_THIS;
        fm->leafAux = B_OF(w0);
        return;
    }
    /* 6. TYPEOF t, 0; ... */
    if (op0 == CH_OP_TYPEOF && B_OF(w0) == 0u && numParams >= 1u) {
        if (OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
            fm->leafKind = CH_LEAF_ARG0_TYPEOF;
            return;
        }
        if (len >= 4u &&
            OP_OF(code[1]) == CH_OP_LOAD_STR && A_OF(code[1]) != A_OF(w0) &&
            BX_OF(code[1]) < fm->numStrings &&
            (OP_OF(code[2]) == CH_OP_STRICT_EQ || OP_OF(code[2]) == CH_OP_STRICT_NEQ) &&
            ((B_OF(code[2]) == A_OF(w0) && C_OF(code[2]) == A_OF(code[1])) ||
             (B_OF(code[2]) == A_OF(code[1]) && C_OF(code[2]) == A_OF(w0))) &&
            OP_OF(code[3]) == CH_OP_RET && A_OF(code[3]) == A_OF(code[2])) {
            fm->leafKind = CH_LEAF_ARG0_TYPEOF_IS;
            fm->leafAux = (OP_OF(code[2]) == CH_OP_STRICT_NEQ) ? 1u : 0u;
            return;
        }
    }
    /* 6b. LOAD_IMM k, imm (<=3); STRICT_EQ/NEQ r, 0, k (or k, 0); RET r */
    if (op0 == CH_OP_LOAD_IMM && B_OF(w0) <= 3u && numParams >= 1u && len >= 3u && A_OF(w0) != 0u &&
        (OP_OF(code[1]) == CH_OP_STRICT_EQ || OP_OF(code[1]) == CH_OP_STRICT_NEQ) &&
        ((B_OF(code[1]) == 0u && C_OF(code[1]) == A_OF(w0)) ||
         (B_OF(code[1]) == A_OF(w0) && C_OF(code[1]) == 0u)) &&
        OP_OF(code[2]) == CH_OP_RET && A_OF(code[2]) == A_OF(code[1])) {
        fm->leafKind = CH_LEAF_ARG0_STRICT_EQ_IMM;
        fm->leafAux = (uint8_t)(B_OF(w0) | ((OP_OF(code[1]) == CH_OP_STRICT_NEQ) ? 4u : 0u));
        return;
    }
    /* 6c. STRICT_EQ/NEQ r, 0, 1 (or 1, 0); RET r */
    if ((op0 == CH_OP_STRICT_EQ || op0 == CH_OP_STRICT_NEQ) && numParams >= 2u && len >= 2u &&
        ((B_OF(w0) == 0u && C_OF(w0) == 1u) || (B_OF(w0) == 1u && C_OF(w0) == 0u)) &&
        OP_OF(code[1]) == CH_OP_RET && A_OF(code[1]) == A_OF(w0)) {
        fm->leafKind = CH_LEAF_ARGS_STRICT_EQ;
        fm->leafAux = (op0 == CH_OP_STRICT_NEQ) ? 1u : 0u;
        return;
    }

    if (!hasIcs) {
        /* No property, global, or method, for example `(a, b) => a - b`. */
        if (ch_interp_classify_pure(fm)) fm->leafKind = CH_LEAF_PURE;
        return;
    }

    /* 7. GET_GLOBAL g, ext; ... */
    if (op0 == CH_OP_GET_GLOBAL && (code[1] >> 16) < numIcs) {
        const uint8_t rG = A_OF(w0);
        if (numParams >= 1u && len >= 4u && rG != 0u &&
            OP_OF(code[2]) == CH_OP_INSTANCEOF && B_OF(code[2]) == 0u && C_OF(code[2]) == rG &&
            OP_OF(code[3]) == CH_OP_RET && A_OF(code[3]) == A_OF(code[2])) {
            fm->leafKind = CH_LEAF_ARG0_INSTANCEOF_GLOBAL;
            return;
        }
        /* 7b. GET_GLOBAL rG, ext; MOVE rG+1, 0; MOVE rG+2, 1; CONSTRUCT rDst, rG, 2; RET rDst */
        if (numParams >= 2u && len >= 6u && rG >= 2u &&
            OP_OF(code[2]) == CH_OP_MOVE && A_OF(code[2]) == (uint8_t)(rG + 1u) && B_OF(code[2]) == 0u &&
            OP_OF(code[3]) == CH_OP_MOVE && A_OF(code[3]) == (uint8_t)(rG + 2u) && B_OF(code[3]) == 1u &&
            OP_OF(code[4]) == CH_OP_CONSTRUCT && B_OF(code[4]) == rG && C_OF(code[4]) == 2u &&
            OP_OF(code[5]) == CH_OP_RET && A_OF(code[5]) == A_OF(code[4])) {
            fm->leafKind = CH_LEAF_NEW_GLOBAL_CTOR_2;
            return;
        }
    }
    /* 7c. SET_PROP 0, 1, c=0; LOAD_IMM undef; RET */
    if (op0 == CH_OP_SET_PROP && A_OF(w0) == 0u && B_OF(w0) == 1u && C_OF(w0) == 0u &&
        numParams >= 2u && len >= 4u && (code[1] >> 16) < numIcs &&
        OP_OF(code[2]) == CH_OP_LOAD_IMM && B_OF(code[2]) == 0u &&
        OP_OF(code[3]) == CH_OP_RET && A_OF(code[3]) == A_OF(code[2])) {
        fm->leafKind = CH_LEAF_ARG0_SET_PROP_ARG1;
        return;
    }
    /* 8. GET_PROP r, 0, ext; ... */
    if (op0 == CH_OP_GET_PROP && B_OF(w0) == 0u && numParams >= 1u && len >= 3u &&
        (code[1] >> 16) < numIcs) {
        if (OP_OF(code[2]) == CH_OP_RET && A_OF(code[2]) == A_OF(w0)) {
            fm->leafKind = CH_LEAF_ARG0_GET_PROP;
            return;
        }
        /* GET_PROP v0, 0, ext0; GET_PROP v1, 1, ext1; LT/LE/GT/GE r, v0, v1; RET r */
        if (numParams >= 2u && len >= 6u && A_OF(w0) != 1u &&
            OP_OF(code[2]) == CH_OP_GET_PROP && B_OF(code[2]) == 1u &&
            A_OF(code[2]) != A_OF(w0) && (code[3] >> 16) < numIcs &&
            OP_OF(code[4]) >= CH_OP_LT && OP_OF(code[4]) <= CH_OP_GE &&
            B_OF(code[4]) == A_OF(w0) && C_OF(code[4]) == A_OF(code[2]) &&
            OP_OF(code[5]) == CH_OP_RET && A_OF(code[5]) == A_OF(code[4])) {
            fm->leafKind = CH_LEAF_ARG_PROP_CMP;
            fm->leafAux = (uint8_t)(OP_OF(code[4]) - CH_OP_LT);
            return;
        }
    }

    /* 18b. Forwarding constructor wrapper: `function() { [return] this.<init>.apply(this, arguments); }`
     * Note: `LOAD_ARGUMENTS` is emitted before `LOAD_THIS`, so this runs before the `LOAD_THIS` check. */
    if (numParams == 0u && len >= 6u && len <= 20u && fm->numRegs <= 16u && fm->numUpvalues == 0u) {
        uint8_t rTag[16];
        memset(rTag, 0, sizeof(rTag));
        int sawArgs = 0, sawGetProp = 0, sawCall = 0;
        uint32_t initIc = 0u, applyIc = 0u;
        for (uint32_t p = 0u; p < len; ) {
            const uint32_t cw = code[p];
            const uint32_t cop = OP_OF(cw);
            const uint8_t ca = A_OF(cw), cb = B_OF(cw), cc = C_OF(cw);
            if (cop == CH_OP_LOAD_ARGUMENTS && (cw >> 16) == 0xFFFFu && !sawArgs && ca < 16u) {
                rTag[ca] = 1u; sawArgs = 1; p += 1u;
            } else if (cop == CH_OP_LOAD_THIS && cb <= 1u && ca < 16u) {
                rTag[ca] = 2u; p += 1u;
            } else if (cop == CH_OP_MOVE && ca < 16u && cb < 16u) {
                rTag[ca] = rTag[cb]; p += 1u;
            } else if (cop == CH_OP_GET_PROP && !sawGetProp && p + 1u < len && ca < 16u && cb < 16u && rTag[cb] == 2u) {
                initIc = code[p + 1u] >> 16;
                rTag[ca] = 3u; sawGetProp = 1; p += 2u;
            } else if (cop == CH_OP_CALL_METHOD && sawArgs && sawGetProp && !sawCall && p + 1u < len &&
                       cc == 2u && ca < 16u && (uint32_t)cb + 2u < 16u &&
                       rTag[cb] == 3u && rTag[cb + 1u] == 2u && rTag[cb + 2u] == 1u) {
                applyIc = code[p + 1u] >> 16;
                rTag[ca] = 4u; sawCall = 1; p += 2u;
            } else if (cop == CH_OP_LOAD_IMM && sawCall && cb == 0u && ca < 16u) {
                rTag[ca] = 5u; p += 1u;
            } else if (cop == CH_OP_RET && sawCall && p + 1u == len && ca < 16u && (rTag[ca] == 4u || rTag[ca] == 5u)) {
                if (initIc < numIcs && applyIc < numIcs && initIc < 16u && applyIc < 16u) {
                    fm->leafKind = CH_LEAF_CTOR_APPLY_INIT;
                    fm->leafAux = (uint8_t)((applyIc << 4) | initIc);
                    return;
                }
                break;
            } else {
                break;
            }
        }
    }

    if (op0 == CH_OP_LOAD_THIS && B_OF(w0) <= 1u) {
    const uint8_t rT = A_OF(w0);

    /* Patterns starting with LOAD_THIS rT; GET_PROP r1, rT, ext0 */
    if (len >= 4u && OP_OF(code[1]) == CH_OP_GET_PROP && B_OF(code[1]) == rT &&
        (code[2] >> 16) < numIcs) {
        const uint8_t r1 = A_OF(code[1]);
        /* 9. return this.p */
        if (OP_OF(code[3]) == CH_OP_RET && A_OF(code[3]) == r1) {
            fm->leafKind = CH_LEAF_THIS_GET_PROP;
            return;
        }
        /* 10. return this.p.length */
        if (len >= 5u && OP_OF(code[3]) == CH_OP_GET_LENGTH && B_OF(code[3]) == r1 &&
            OP_OF(code[4]) == CH_OP_RET && A_OF(code[4]) == A_OF(code[3])) {
            fm->leafKind = CH_LEAF_THIS_GET_PROP_LEN;
            return;
        }
        /* 10b. return this.p.m() (1-hop zero-arg delegate, e.g. Plan.prototype.size) */
        if (len >= 6u && OP_OF(code[3]) == CH_OP_CALL_METHOD && B_OF(code[3]) == r1 &&
            C_OF(code[3]) == 0u && (code[4] >> 16) < numIcs &&
            OP_OF(code[5]) == CH_OP_RET && A_OF(code[5]) == A_OF(code[3])) {
            fm->leafKind = CH_LEAF_THIS_DELEGATE_0;
            return;
        }
        /* 11. return this.p[arg0] */
        if (numParams >= 1u && len >= 5u && rT != 0u && r1 != 0u &&
            OP_OF(code[3]) == CH_OP_GET_ELEM && B_OF(code[3]) == r1 && C_OF(code[3]) == 0u &&
            OP_OF(code[4]) == CH_OP_RET && A_OF(code[4]) == A_OF(code[3])) {
            fm->leafKind = CH_LEAF_THIS_GET_PROP_ELEM;
            return;
        }
        /* 11b. return this.p.m(arg0) (1-hop 1-arg delegate, e.g. Plan.prototype.constraintAt) */
        if (numParams >= 1u && len >= 7u && rT != 0u && r1 != 0u &&
            OP_OF(code[3]) == CH_OP_MOVE && A_OF(code[3]) == (uint8_t)(r1 + 1u) && B_OF(code[3]) == 0u &&
            OP_OF(code[4]) == CH_OP_CALL_METHOD && B_OF(code[4]) == r1 && C_OF(code[4]) == 1u &&
            (code[5] >> 16) < numIcs &&
            OP_OF(code[6]) == CH_OP_RET && A_OF(code[6]) == A_OF(code[4])) {
            fm->leafKind = CH_LEAF_THIS_DELEGATE_1;
            return;
        }
        /* 12. return ++this.p */
        if (len >= 7u && r1 != rT &&
            OP_OF(code[3]) == CH_OP_INC_REG && A_OF(code[3]) == r1 &&
            OP_OF(code[4]) == CH_OP_SET_PROP && A_OF(code[4]) == rT && B_OF(code[4]) == r1 &&
            C_OF(code[4]) == 0u && (code[5] >> 16) < numIcs) {
            if ((OP_OF(code[6]) == CH_OP_RET && A_OF(code[6]) == r1) ||
                (len >= 8u && OP_OF(code[6]) == CH_OP_MOVE && B_OF(code[6]) == r1 &&
                 OP_OF(code[7]) == CH_OP_RET && A_OF(code[7]) == A_OF(code[6]))) {
                fm->leafKind = CH_LEAF_THIS_INC_PROP;
                return;
            }
        }
        /* Patterns with LOAD_THIS; GET_PROP; GET_GLOBAL */
        if (len >= 9u && OP_OF(code[3]) == CH_OP_GET_GLOBAL &&
            A_OF(code[3]) != r1 && (code[4] >> 16) < numIcs) {
            const uint8_t rG = A_OF(code[3]);
            /* 13. this.p = this.p (| or &) G */
            if (len >= 10u && r1 != rT && rG != rT &&
                (OP_OF(code[5]) == CH_OP_BIT_OR || OP_OF(code[5]) == CH_OP_BIT_AND) &&
                B_OF(code[5]) == r1 && C_OF(code[5]) == rG && A_OF(code[5]) != rT &&
                OP_OF(code[6]) == CH_OP_SET_PROP && A_OF(code[6]) == rT && B_OF(code[6]) == A_OF(code[5]) &&
                C_OF(code[6]) == 0u && (code[7] >> 16) < numIcs &&
                OP_OF(code[8]) == CH_OP_LOAD_IMM && B_OF(code[8]) == 0u &&
                OP_OF(code[9]) == CH_OP_RET && A_OF(code[9]) == A_OF(code[8])) {
                fm->leafKind = CH_LEAF_THIS_BITOP_GLOBAL_SET;
                fm->leafAux = (OP_OF(code[5]) == CH_OP_BIT_AND) ? 1u : 0u;
                return;
            }
            /* 15b. return (this.p & G1) != 0 || (this.p == G2) (e.g. isHeldOrSuspended) */
            if (len >= 15u && r1 != rT && rG != rT &&
                OP_OF(code[5]) == CH_OP_BIT_AND && B_OF(code[5]) == r1 && C_OF(code[5]) == rG && A_OF(code[5]) != rT &&
                OP_OF(code[6]) == CH_OP_LOAD_INT && SBX_OF(code[6]) == 0 && A_OF(code[6]) != rT && A_OF(code[6]) != A_OF(code[5]) &&
                OP_OF(code[7]) == CH_OP_NEQ && B_OF(code[7]) == A_OF(code[5]) && C_OF(code[7]) == A_OF(code[6]) &&
                OP_OF(code[8]) == CH_OP_JMP_TRUE && A_OF(code[8]) == A_OF(code[7]) && SBX_OF(code[8]) == 5 &&
                OP_OF(code[9]) == CH_OP_GET_PROP && B_OF(code[9]) == rT && (code[10] >> 16) < numIcs &&
                OP_OF(code[11]) == CH_OP_GET_GLOBAL && A_OF(code[11]) != A_OF(code[9]) && (code[12] >> 16) < numIcs &&
                OP_OF(code[13]) == CH_OP_EQ && A_OF(code[13]) == A_OF(code[7]) &&
                B_OF(code[13]) == A_OF(code[9]) && C_OF(code[13]) == A_OF(code[11]) &&
                OP_OF(code[14]) == CH_OP_RET && A_OF(code[14]) == A_OF(code[7])) {
                fm->leafKind = CH_LEAF_THIS_MASK_OR_EQ;
                fm->leafAux = ((code[2] & 0xffffu) == (code[10] & 0xffffu)) ? 1u : 0u;
                return;
            }
            /* LOAD_THIS; GET_PROP r1; GET_GLOBAL rG; GET_PROP r2, rG, ext2 */
            if (OP_OF(code[5]) == CH_OP_GET_PROP && B_OF(code[5]) == rG &&
                A_OF(code[5]) != r1 && (code[6] >> 16) < numIcs) {
                const uint8_t r2 = A_OF(code[5]);
                const uint32_t op7 = OP_OF(code[7]);
                /* 14. return this.p ==/!=/===/!== G.q */
                if (op7 >= CH_OP_EQ && op7 <= CH_OP_STRICT_NEQ &&
                    B_OF(code[7]) == r1 && C_OF(code[7]) == r2 &&
                    OP_OF(code[8]) == CH_OP_RET && A_OF(code[8]) == A_OF(code[7])) {
                    fm->leafKind = CH_LEAF_THIS_PROP_CMP_GLOB_PROP;
                    fm->leafAux = (uint8_t)(op7 - CH_OP_EQ);
                    return;
                }
                /* 15. return (this.p ==/!= G.q) ? this.a : this.b */
                if (len >= 15u && r1 != rT && rG != rT && r2 != rT &&
                    (op7 == CH_OP_EQ || op7 == CH_OP_NEQ) &&
                    B_OF(code[7]) == r1 && C_OF(code[7]) == r2 &&
                    OP_OF(code[8]) == CH_OP_JMP_FALSE && A_OF(code[8]) == A_OF(code[7]) && SBX_OF(code[8]) == 3 &&
                    OP_OF(code[9]) == CH_OP_GET_PROP && B_OF(code[9]) == rT && (code[10] >> 16) < numIcs &&
                    OP_OF(code[11]) == CH_OP_JMP && SBX_OF(code[11]) == 2 &&
                    OP_OF(code[12]) == CH_OP_GET_PROP && B_OF(code[12]) == rT &&
                    A_OF(code[12]) == A_OF(code[9]) && (code[13] >> 16) < numIcs &&
                    OP_OF(code[14]) == CH_OP_RET && A_OF(code[14]) == A_OF(code[9])) {
                    fm->leafKind = CH_LEAF_THIS_TERNARY_PROP;
                    fm->leafAux = (op7 == CH_OP_NEQ) ? 1u : 0u;
                    return;
                }
            }
        }
    }

    /* 16. this.p = imm (single-prop setter) */
    if (len >= 6u && OP_OF(code[1]) == CH_OP_LOAD_IMM && B_OF(code[1]) <= 3u && A_OF(code[1]) != rT &&
        OP_OF(code[2]) == CH_OP_SET_PROP && A_OF(code[2]) == rT && B_OF(code[2]) == A_OF(code[1]) &&
        C_OF(code[2]) == 0u && (code[3] >> 16) < numIcs &&
        OP_OF(code[4]) == CH_OP_LOAD_IMM && B_OF(code[4]) == 0u &&
        OP_OF(code[5]) == CH_OP_RET && A_OF(code[5]) == A_OF(code[4])) {
        fm->leafKind = CH_LEAF_THIS_SET_PROP_IMM;
        fm->leafAux = B_OF(code[1]);
        return;
    }
    /* 17. this.p = arg0 (single-prop setter) */
    if (numParams >= 1u && len >= 5u && rT != 0u &&
        OP_OF(code[1]) == CH_OP_SET_PROP && A_OF(code[1]) == rT && B_OF(code[1]) == 0u &&
        C_OF(code[1]) == 0u && (code[2] >> 16) < numIcs &&
        OP_OF(code[3]) == CH_OP_LOAD_IMM && B_OF(code[3]) == 0u &&
        OP_OF(code[4]) == CH_OP_RET && A_OF(code[4]) == A_OF(code[3])) {
        fm->leafKind = CH_LEAF_THIS_SET_PROP_ARG0;
        return;
    }
    /* 18. this.p = G */
    if (len >= 7u && OP_OF(code[1]) == CH_OP_GET_GLOBAL && A_OF(code[1]) != rT && (code[2] >> 16) < numIcs &&
        OP_OF(code[3]) == CH_OP_SET_PROP && A_OF(code[3]) == rT && B_OF(code[3]) == A_OF(code[1]) &&
        C_OF(code[3]) == 0u && (code[4] >> 16) < numIcs &&
        OP_OF(code[5]) == CH_OP_LOAD_IMM && B_OF(code[5]) == 0u &&
        OP_OF(code[6]) == CH_OP_RET && A_OF(code[6]) == A_OF(code[5])) {
        fm->leafKind = CH_LEAF_THIS_SET_PROP_GLOBAL;
        return;
    }
    /* 19. Plain constructor: LOAD_THIS rT + optional `if (!p) p = 0` guards + 1..6 `this.p = arg / (arg?arg:0) / int / imm` + LOAD_IMM undef; RET */
    {
        uint32_t pc = 1u;
        uint32_t count = 0u;
        while (pc + 2u <= len &&
               OP_OF(code[pc]) == CH_OP_JMP_TRUE && A_OF(code[pc]) < numParams && A_OF(code[pc]) < 8u &&
               A_OF(code[pc]) != rT && SBX_OF(code[pc]) == 1 &&
               OP_OF(code[pc + 1u]) == CH_OP_LOAD_INT && A_OF(code[pc + 1u]) == A_OF(code[pc]) &&
               SBX_OF(code[pc + 1u]) == 0) {
            pc += 2u;
        }
        while (pc < len && count < CH_CTOR_PLAN_MAX_PROPS) {
            const uint32_t wi = code[pc];
            const uint32_t opi = OP_OF(wi);
            if (opi == CH_OP_SET_PROP && pc + 2u <= len &&
                A_OF(wi) == rT && C_OF(wi) == 0u && B_OF(wi) < numParams && B_OF(wi) != rT &&
                (code[pc + 1u] >> 16) < numIcs) {
                pc += 2u;
                count++;
                continue;
            }
            if ((opi == CH_OP_LOAD_INT || (opi == CH_OP_LOAD_IMM && B_OF(wi) <= 3u)) &&
                pc + 3u <= len && A_OF(wi) != rT && A_OF(wi) >= numParams &&
                OP_OF(code[pc + 1u]) == CH_OP_SET_PROP &&
                A_OF(code[pc + 1u]) == rT && B_OF(code[pc + 1u]) == A_OF(wi) && C_OF(code[pc + 1u]) == 0u &&
                (code[pc + 2u] >> 16) < numIcs) {
                pc += 3u;
                count++;
                continue;
            }
            /* Ternary falsy-default-zero: `this.p = (arg ? arg : 0)` */
            if (opi == CH_OP_JMP_FALSE && pc + 6u <= len &&
                A_OF(wi) < numParams && A_OF(wi) != rT && SBX_OF(wi) == 2 &&
                OP_OF(code[pc + 1u]) == CH_OP_MOVE && B_OF(code[pc + 1u]) == A_OF(wi) &&
                A_OF(code[pc + 1u]) != rT && A_OF(code[pc + 1u]) >= numParams &&
                OP_OF(code[pc + 2u]) == CH_OP_JMP && SBX_OF(code[pc + 2u]) == 1 &&
                OP_OF(code[pc + 3u]) == CH_OP_LOAD_INT && A_OF(code[pc + 3u]) == A_OF(code[pc + 1u]) &&
                SBX_OF(code[pc + 3u]) == 0 &&
                OP_OF(code[pc + 4u]) == CH_OP_SET_PROP && A_OF(code[pc + 4u]) == rT &&
                B_OF(code[pc + 4u]) == A_OF(code[pc + 1u]) && C_OF(code[pc + 4u]) == 0u &&
                (code[pc + 5u] >> 16) < numIcs) {
                pc += 6u;
                count++;
                continue;
            }
            break;
        }
        if (count >= 1u && pc + 2u <= len &&
            OP_OF(code[pc]) == CH_OP_LOAD_IMM && B_OF(code[pc]) == 0u &&
            OP_OF(code[pc + 1u]) == CH_OP_RET && A_OF(code[pc + 1u]) == A_OF(code[pc])) {
            fm->leafKind = CH_LEAF_CTOR_SET_PROPS;
            fm->leafAux = (uint8_t)count;
            return;
        }
    }
    } /* end if (op0 == CH_OP_LOAD_THIS && B_OF(w0) <= 1u) */

    /* 20. Pure functions. */
    if (ch_interp_classify_pure(fm)) {
        fm->leafKind = CH_LEAF_PURE;
        return;
    }

    /* 21. Void initializer safe for direct 1-frame dispatch from CH_LEAF_CTOR_APPLY_INIT
     * (no new.target, no try/throw, no direct eval/call, single trailing `LOAD_IMM undef; RET`). */
    if (len >= 4u && len <= 64u && fm->numUpvalues == 0u &&
        OP_OF(code[len - 2u]) == CH_OP_LOAD_IMM && B_OF(code[len - 2u]) == 0u &&
        OP_OF(code[len - 1u]) == CH_OP_RET && A_OF(code[len - 1u]) == A_OF(code[len - 2u])) {
        int ok = 1;
        uint32_t pc = 0u;
        while (pc < len - 2u) {
            const uint32_t cw = code[pc];
            const uint32_t cop = OP_OF(cw);
            switch (cop) {
                case CH_OP_LOAD_THIS:
                case CH_OP_LOAD_INT:
                case CH_OP_LOAD_CONST:
                case CH_OP_LOAD_IMM:
                case CH_OP_LOAD_STR:
                case CH_OP_MOVE:
                case CH_OP_NEW_OBJECT:
                case CH_OP_NEW_ARRAY:
                case CH_OP_NEW_OBJ_BUF:
                case CH_OP_NEW_ARR_BUF:
                case CH_OP_ADD:
                case CH_OP_SUB:
                case CH_OP_MUL:
                case CH_OP_DIV:
                case CH_OP_NEG:
                case CH_OP_CONSTRUCT:
                    pc += 1u;
                    break;
                case CH_OP_GET_GLOBAL:
                case CH_OP_GET_PROP:
                case CH_OP_SET_PROP:
                    pc += 2u;
                    break;
                default:
                    ok = 0;
                    break;
            }
            if (!ok) break;
        }
        if (ok && pc == len - 2u) {
            fm->leafKind = CH_LEAF_CTOR_INIT_VOID;
            fm->leafAux = 0u;
            return;
        }
    }
}

void chamois_interp_classify_leaf(ChFuncMeta *fm) {
    ch_interp_classify_leaf_impl(fm);
    if (fm != NULL && (fm->leafKind == CH_LEAF_NONE || fm->leafKind == CH_LEAF_CTOR_APPLY_INIT)) {
        ch_interp_fuse_lazy_args(fm);
    }
}

/* Static non-escaping `arguments` pass on canonical bytecode (called from chamois_interp_classify_leaf
 * before chamois_interp_fuse). Rewrites `LOAD_ARGUMENTS r, 0xFFFF` in functions
 * without try/catch when `arguments` and its aliases are only read by GET_LENGTH,
 * GET_ELEM (as object), or as the 2nd argument of a CALL_METHOD (e.g. `fn.apply(this, arguments)`).
 * A function that links `arguments` to its parameters gives the object to `__ch_bind_mapped_arg`, so
 * it never matches. @ref LLP 0007#links-of-arguments -- the compiler decides which functions need links */
static void ch_interp_fuse_lazy_args(ChFuncMeta *fm) {
    uint32_t *code = (uint32_t *)(uintptr_t)fm->code;
    const uint32_t len = fm->codeLen;
    if (code == NULL || len < 2u || len > 4096u) return;
    /* Most functions have no such word. This loop has no branches, so the compiler can use vector instructions. */
    uint32_t matches = 0u;
    for (uint32_t i = 0u; i < len; i++) matches |= (code[i] & 0xffff00ffu) == (0xffff0000u | CH_OP_LOAD_ARGUMENTS);
    if (matches == 0u) return;

    uint32_t loadPc = UINT32_MAX;
    uint8_t rootReg = 0u;
    /* Pass 1: find single LOAD_ARGUMENTS (0xFFFF), reject ENTER_TRY / debug markers / non-canonical ops. */
    for (uint32_t pc = 0u; pc < len; ) {
        const uint32_t w = code[pc];
        const uint32_t op = OP_OF(w);
        if (op >= CH_OP_COUNT) return;
        const uint32_t n = ch_interp_insn_words(op, w);
        if (pc + n > len) return;
        if (op == CH_OP_ENTER_TRY || (op == CH_OP_NOP && A_OF(w) != 0u)) return;
        if (op == CH_OP_LOAD_ARGUMENTS && BX_OF(w) == 0xFFFFu) {
            if (loadPc != UINT32_MAX) return;
            loadPc = pc;
            rootReg = A_OF(w);
        }
        pc += n;
    }
    if (loadPc == UINT32_MAX) return;

    /* Pass 2: collect jump targets & register write/read counts. */
    uint32_t writeCount[256];
    uint32_t undefWriteCount[256];
    uint32_t readCount[256];
    memset(writeCount, 0, sizeof(writeCount));
    memset(undefWriteCount, 0, sizeof(undefWriteCount));
    memset(readCount, 0, sizeof(readCount));
    uint8_t isJumpTarget[512];
    memset(isJumpTarget, 0, sizeof(isJumpTarget));
    int hasBackEdge = 0;

    for (uint32_t pc = 0u; pc < len; ) {
        const uint32_t w = code[pc];
        const uint32_t op = OP_OF(w);
        const uint32_t n = ch_interp_insn_words(op, w);
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            const int64_t t = (int64_t)pc + (int64_t)n + (int64_t)SBX_OF(w);
            if (t <= (int64_t)loadPc || t >= (int64_t)len) return;
            if (t <= (int64_t)pc) hasBackEdge = 1;
            if ((uint32_t)t < 4096u) isJumpTarget[t >> 3] |= (uint8_t)(1u << (t & 7));
        } else if (op == CH_OP_SWITCH_INT || op == CH_OP_SWITCH_STR) {
            return;
        }
        /* Record register writes (all standard opcodes write A_OF(w) except pure sinks/branches). */
        switch (op) {
            case CH_OP_NOP: case CH_OP_JMP: case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE:
            case CH_OP_SET_PROP: case CH_OP_SET_ELEM: case CH_OP_ARRAY_PUSH:
            case CH_OP_SET_CL_UPVAL: case CH_OP_STORE_CELL: case CH_OP_SET_GLOBAL:
            case CH_OP_RET: case CH_OP_THROW: case CH_OP_ENTER_TRY: case CH_OP_LEAVE_TRY:
            case CH_OP_SET_PROTO: case CH_OP_TAIL_CALL:
                break;
            case CH_OP_LOAD_IMM:
                writeCount[A_OF(w)]++;
                if (B_OF(w) == 0u) undefWriteCount[A_OF(w)]++;
                break;
            default:
                writeCount[A_OF(w)]++;
                break;
        }
        /* Record conservative register reads for ephemeral MOVE validation. */
        switch (op) {
            case CH_OP_MOVE: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
            case CH_OP_GET_PROP: case CH_OP_GET_LENGTH: case CH_OP_LOAD_CELL: case CH_OP_TYPEOF:
                readCount[B_OF(w)]++;
                break;
            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: case CH_OP_MOD:
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
            case CH_OP_GET_ELEM: case CH_OP_INSTANCEOF: case CH_OP_SUPER_INIT:
                readCount[B_OF(w)]++;
                readCount[C_OF(w)]++;
                break;
            case CH_OP_SET_PROP: case CH_OP_ARRAY_PUSH:
            case CH_OP_STORE_CELL: case CH_OP_SET_PROTO:
                readCount[A_OF(w)]++;
                readCount[B_OF(w)]++;
                break;
            case CH_OP_SET_CL_UPVAL: /* B is the index of the captured variable */
                readCount[A_OF(w)]++;
                readCount[C_OF(w)]++;
                break;
            case CH_OP_SET_ELEM:
                readCount[A_OF(w)]++;
                readCount[B_OF(w)]++;
                readCount[C_OF(w)]++;
                break;
            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: case CH_OP_SET_GLOBAL:
            case CH_OP_RET: case CH_OP_THROW: case CH_OP_INC_REG: case CH_OP_DEC_REG:
                readCount[A_OF(w)]++;
                break;
            case CH_OP_CALL: case CH_OP_CALL_METHOD: case CH_OP_CONSTRUCT: {
                const uint32_t b = B_OF(w), c = C_OF(w);
                for (uint32_t k = 0u; k <= c; k++) readCount[(b + k) & 0xffu]++;
                break;
            }
            case CH_OP_CALL_THIS: case CH_OP_TAIL_CALL: {
                const uint32_t b = B_OF(w), c = C_OF(w);
                for (uint32_t k = 0u; k <= c + 1u; k++) readCount[(b + k) & 0xffu]++;
                break;
            }
            default:
                break;
        }
        pc += n;
    }
    if (writeCount[rootReg] != 1u) return;

    /* Pass 3: compute pure persistent alias set (registers whose only non-undef-hoist write is MOVE d, alias). */
    uint64_t aliasMask[4] = { 0, 0, 0, 0 };
    aliasMask[rootReg >> 6] |= 1ULL << (rootReg & 63u);
    for (int iter = 0; iter < 4; iter++) {
        int changed = 0;
        for (uint32_t pc = 0u; pc < len; ) {
            const uint32_t w = code[pc];
            const uint32_t op = OP_OF(w);
            const uint32_t n = ch_interp_insn_words(op, w);
            if (op == CH_OP_MOVE) {
                const uint8_t d = A_OF(w), s = B_OF(w);
                if (((aliasMask[s >> 6] >> (s & 63u)) & 1ULL) != 0ULL &&
                    ((aliasMask[d >> 6] >> (d & 63u)) & 1ULL) == 0ULL &&
                    (writeCount[d] == 1u || (writeCount[d] == 2u && undefWriteCount[d] == 1u))) {
                    aliasMask[d >> 6] |= 1ULL << (d & 63u);
                    changed = 1;
                }
            }
            pc += n;
        }
        if (!changed) break;
    }

    /* Pass 4: verify every single read of any register in aliasMask is safe, and record rewrite sites. */
    uint32_t rewritePcs[32];
    uint8_t rewriteOps[32];
    uint32_t rewriteCount = 0u;
    int hasApplyCall = 0;
    for (uint32_t pc = 0u; pc < len; ) {
        const uint32_t w = code[pc];
        const uint32_t op = OP_OF(w);
        const uint32_t n = ch_interp_insn_words(op, w);
        const uint8_t a = A_OF(w), b = B_OF(w), c = C_OF(w);
        const int aIn = (int)((aliasMask[a >> 6] >> (a & 63u)) & 1ULL);
        const int bIn = (int)((aliasMask[b >> 6] >> (b & 63u)) & 1ULL);
        const int cIn = (int)((aliasMask[c >> 6] >> (c & 63u)) & 1ULL);

        if (op == CH_OP_LOAD_ARGUMENTS && pc == loadPc) {
            pc += n;
            continue;
        }
        if (op == CH_OP_MOVE && bIn) {
            if (aIn) {
                pc += n;
                continue;
            }
            /* Ephemeral apply arg2 MOVE: MOVE d, alias immediately followed by CALL_METHOD dst, callee, 2
             * where d == callee + 2, d is not a jump target at pc+1, and d has only that single read. */
            if (pc + 1u < len && OP_OF(code[pc + 1u]) == CH_OP_CALL_METHOD &&
                ((isJumpTarget[(pc + 1u) >> 3] >> ((pc + 1u) & 7u)) & 1u) == 0u &&
                C_OF(code[pc + 1u]) == 2u && a == (uint8_t)(B_OF(code[pc + 1u]) + 2u) &&
                readCount[a] == 1u && writeCount[a] == 1u && rewriteCount < 32u) {
                const uint32_t cw = code[pc + 1u];
                const uint8_t cb = B_OF(cw);
                if (((aliasMask[cb >> 6] >> (cb & 63u)) & 1ULL) == 0ULL &&
                    ((aliasMask[((uint8_t)(cb + 1u)) >> 6] >> (((uint8_t)(cb + 1u)) & 63u)) & 1ULL) == 0ULL &&
                    ((aliasMask[A_OF(cw) >> 6] >> (A_OF(cw) & 63u)) & 1ULL) == 0ULL) {
                    rewritePcs[rewriteCount] = pc + 1u;
                    rewriteOps[rewriteCount] = CH_XOP_CALL_APPLY_LAZY_ARGS;
                    rewriteCount++;
                    hasApplyCall = 1;
                    pc += n + ch_interp_insn_words(CH_OP_CALL_METHOD, cw);
                    continue;
                }
            }
            return;
        }
        if (op == CH_OP_GET_LENGTH && bIn) {
            if (aIn || rewriteCount >= 32u) return;
            rewritePcs[rewriteCount] = pc;
            rewriteOps[rewriteCount] = CH_XOP_GET_LENGTH_ARGS;
            rewriteCount++;
            pc += n;
            continue;
        }
        if (op == CH_OP_GET_ELEM && bIn) {
            if (aIn || cIn || rewriteCount >= 32u) return;
            rewritePcs[rewriteCount] = pc;
            rewriteOps[rewriteCount] = CH_XOP_GET_ELEM_ARGS;
            rewriteCount++;
            pc += n;
            continue;
        }
        if (op == CH_OP_CALL_METHOD) {
            if (aIn) return;
            int hitAlias = 0;
            for (uint32_t k = 0u; k <= (uint32_t)c; k++) {
                const uint8_t r = (uint8_t)(b + k);
                if (((aliasMask[r >> 6] >> (r & 63u)) & 1ULL) != 0ULL) {
                    if (c == 2u && k == 2u) {
                        hitAlias = 1;
                    } else {
                        return;
                    }
                }
            }
            if (hitAlias) {
                if (rewriteCount >= 32u) return;
                rewritePcs[rewriteCount] = pc;
                rewriteOps[rewriteCount] = CH_XOP_CALL_APPLY_LAZY_ARGS;
                rewriteCount++;
                hasApplyCall = 1;
            }
            pc += n;
            continue;
        }
        /* Every other opcode must not read or write any alias register. */
        switch (op) {
            case CH_OP_NOP: case CH_OP_JMP: case CH_OP_LEAVE_TRY:
                break;
            case CH_OP_LOAD_IMM:
                if (aIn && B_OF(w) != 0u) return;
                break;
            case CH_OP_LOAD_CONST: case CH_OP_LOAD_INT: case CH_OP_LOAD_STR:
            case CH_OP_NEW_OBJECT: case CH_OP_NEW_ARRAY: case CH_OP_NEW_CLOSURE:
            case CH_OP_GET_UPVAL: case CH_OP_GET_GLOBAL: case CH_OP_LOAD_THIS:
            case CH_OP_LOAD_ARGUMENTS: case CH_OP_NEW_OBJ_BUF: case CH_OP_NEW_ARR_BUF:
                if (aIn) return;
                break;
            case CH_OP_MOVE: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
            case CH_OP_GET_PROP: case CH_OP_GET_LENGTH: case CH_OP_LOAD_CELL: case CH_OP_TYPEOF:
            case CH_OP_SET_PROP: case CH_OP_ARRAY_PUSH:
            case CH_OP_STORE_CELL: case CH_OP_SET_PROTO:
                if (aIn || bIn) return;
                break;
            case CH_OP_SET_CL_UPVAL: /* B is the index of the captured variable */
                if (aIn || cIn) return;
                break;
            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: case CH_OP_SET_GLOBAL:
            case CH_OP_RET: case CH_OP_THROW: case CH_OP_INC_REG: case CH_OP_DEC_REG:
                if (aIn) return;
                break;
            case CH_OP_CALL: case CH_OP_CONSTRUCT: {
                if (aIn) return;
                for (uint32_t k = 0u; k <= (uint32_t)c; k++) {
                    const uint8_t r = (uint8_t)(b + k);
                    if (((aliasMask[r >> 6] >> (r & 63u)) & 1ULL) != 0ULL) return;
                }
                break;
            }
            case CH_OP_CALL_THIS: case CH_OP_TAIL_CALL: {
                if (op == CH_OP_CALL_THIS && aIn) return;
                for (uint32_t k = 0u; k <= (uint32_t)c + 1u; k++) {
                    const uint8_t r = (uint8_t)(b + k);
                    if (((aliasMask[r >> 6] >> (r & 63u)) & 1ULL) != 0ULL) return;
                }
                break;
            }
            default:
                if (aIn || bIn || cIn) return;
                break;
        }
        pc += n;
    }

    /* If `arguments` is passed to a CALL_METHOD (potential escape when callee is not
     * Function.prototype.apply), only allow lazy deferral when it is the sole, non-looped use
     * so fallback materialization in ch_tc_x_call_apply_lazy_args_slow produces the unique
     * `arguments` object. */
    if (hasApplyCall && (rewriteCount != 1u || hasBackEdge)) return;

    /* All uses verified non-escaping: rewrite in place. */
    code[loadPc] = (code[loadPc] & ~0xffu) | CH_XOP_LOAD_LAZY_ARGS;
    for (uint32_t i = 0u; i < rewriteCount; i++) {
        code[rewritePcs[i]] = (code[rewritePcs[i]] & ~0xffu) | rewriteOps[i];
    }
}

/* The pair pass: `code` holds canonical instructions, except for words that an earlier pass already
 * rewrote. It selects on the first opcode, since most instructions start no fusion: a function runs
 * this pass once, when it becomes warm, and app startup makes hundreds of functions warm.
 * Within one opcode, the first test that matches wins. */
void chamois_interp_fuse(uint32_t *code, uint32_t codeLen, uint32_t doneAtom, uint32_t valueAtom) {
    /* CH_XOP_UNDEF_PROLOGUE goes over the first word of the run of LOAD_IMM undefined at pc 0, when
     * the run has 2 to 255 instructions, no jump or catch target is pc 0, and no earlier pass rewrote
     * an instruction. The loop below finds the jumps; it fuses nothing at pc 0 of such a run. */
    uint32_t run = 0;
    uint32_t minReg = 255u;
    while (run < codeLen && run < 255u && OP_OF(code[run]) == CH_OP_LOAD_IMM && B_OF(code[run]) == 0u) {
        if (A_OF(code[run]) < minReg) minReg = A_OF(code[run]);
        run++;
    }
    int prologue = run >= 2u;
    uint32_t pc = 0;
    while (pc < codeLen) {
        const uint32_t w1 = code[pc];
        const uint32_t op1 = OP_OF(w1);
        if (op1 >= CH_OP_COUNT) {
            /* Already rewritten (e.g. lazy arguments pass) or unverified input: skip its words. */
            prologue = 0;
            pc += (op1 == CH_XOP_CALL_APPLY_LAZY_ARGS || op1 == CH_XOP_GET_PROP_PROTO) ? 2u : 1u;
            continue;
        }
        if ((ch_walk_info[op1] & CH_WALK_JUMP) && ch_fuse_visit_jump(code, codeLen, pc)) prologue = 0;
        const uint32_t pc2 = pc + ch_interp_insn_words(op1, w1);
        if (pc2 >= codeLen) {
            break;
        }
        const uint32_t w2 = code[pc2];
        const uint32_t op2 = OP_OF(w2);
        if (op2 >= CH_OP_COUNT) {
            pc = pc2;
            continue;
        }
        const uint32_t len2 = ch_interp_insn_words(op2, w2);
        if (pc2 + len2 > codeLen) {
            break;
        }

        uint32_t fused = 0;
        uint32_t fusedEnd = pc2 + len2; /* first word after the fused instructions */
        if (op1 == CH_OP_MOVE && pc >= 10u && OP_OF(code[pc - 1]) == CH_OP_ENTER_TRY && OP_OF(code[pc - 10u]) == CH_XOP_ITER_MOVE3 &&
            OP_OF(code[pc - 7u]) == CH_XOP_ITER_STEP && B_OF(w1) == A_OF(code[pc - 3u])) {
            /* The MOVE to the loop variable: CH_XOP_FOR_OF_NEXT goes to the instruction after it, which then
             * can be the start of its own fusion. */
            pc = pc2;
            continue;
        }
        switch (op1) {
        case CH_OP_LOAD_INT:
        case CH_OP_LOAD_CONST: {
            const int isInt = op1 == CH_OP_LOAD_INT;
            const uint32_t k = A_OF(w1);
            if (C_OF(w2) == k && B_OF(w2) != k) {
                switch (op2) {
                    case CH_OP_ADD: fused = isInt ? CH_XOP_KI_ADD : CH_XOP_KC_ADD; break;
                    case CH_OP_SUB: fused = isInt ? CH_XOP_KI_SUB : CH_XOP_KC_SUB; break;
                    case CH_OP_MUL: fused = isInt ? CH_XOP_KI_MUL : CH_XOP_KC_MUL; break;
                    case CH_OP_BIT_AND: {
                        const uint32_t pc3 = pc2 + len2;
                        if (isInt && pc3 + 1u < codeLen &&
                            OP_OF(code[pc3]) == CH_OP_LOAD_INT && A_OF(code[pc3]) != A_OF(w2) &&
                            OP_OF(code[pc3 + 1u]) == CH_OP_SHL &&
                            B_OF(code[pc3 + 1u]) == A_OF(w2) && C_OF(code[pc3 + 1u]) == A_OF(code[pc3])) {
                            fused = CH_XOP_KI_AND_SHL;
                            fusedEnd = pc3 + 2u;
                        } else if (!isInt && pc3 < codeLen &&
                            OP_OF(code[pc3]) == CH_OP_SET_ELEM && C_OF(code[pc3]) == A_OF(w2)) {
                            fused = CH_XOP_KC_AND_SET_ELEM;
                            fusedEnd = pc3 + 1u;
                        } else {
                            fused = isInt ? CH_XOP_KI_BIT_AND : CH_XOP_KC_BIT_AND;
                        }
                        break;
                    }
                    case CH_OP_BIT_OR: fused = isInt ? CH_XOP_KI_BIT_OR : CH_XOP_KC_BIT_OR; break;
                    case CH_OP_BIT_XOR: fused = isInt ? CH_XOP_KI_BIT_XOR : CH_XOP_KC_BIT_XOR; break;
                    case CH_OP_SHL: fused = isInt ? CH_XOP_KI_SHL : 0; break;
                    case CH_OP_SHR: {
                        if (isInt) {
                            const uint32_t pc3 = pc2 + len2;
                            if (pc3 < codeLen && OP_OF(code[pc3]) == CH_OP_ADD &&
                                (B_OF(code[pc3]) == A_OF(w2) || C_OF(code[pc3]) == A_OF(w2))) {
                                fused = CH_XOP_KI_SHR_ADD;
                                fusedEnd = pc3 + 1u;
                            } else {
                                fused = CH_XOP_KI_SHR;
                            }
                        }
                        break;
                    }
                    case CH_OP_USHR: fused = isInt ? CH_XOP_KI_USHR : 0; break;
                    case CH_OP_LT:
                    case CH_OP_LE:
                    case CH_OP_GT:
                    case CH_OP_GE:
                    case CH_OP_EQ:
                    case CH_OP_NEQ:
                    case CH_OP_STRICT_EQ:
                    case CH_OP_STRICT_NEQ: {
                        const uint32_t pc3 = pc2 + len2;
                        if (pc3 < codeLen && OP_OF(code[pc3]) == CH_OP_JMP_FALSE && A_OF(code[pc3]) == A_OF(w2)) {
                            static const uint8_t kiCmp[] = { CH_XOP_KI_LT_JF, CH_XOP_KI_LE_JF, CH_XOP_KI_GT_JF, CH_XOP_KI_GE_JF, CH_XOP_KI_EQ_JF, CH_XOP_KI_NEQ_JF, CH_XOP_KI_STRICT_EQ_JF, CH_XOP_KI_STRICT_NEQ_JF };
                            static const uint8_t kcCmp[] = { CH_XOP_KC_LT_JF, CH_XOP_KC_LE_JF, CH_XOP_KC_GT_JF, CH_XOP_KC_GE_JF, CH_XOP_KC_EQ_JF, CH_XOP_KC_NEQ_JF, CH_XOP_KC_STRICT_EQ_JF, CH_XOP_KC_STRICT_NEQ_JF };
                            fused = isInt ? kiCmp[op2 - CH_OP_LT] : kcCmp[op2 - CH_OP_LT];
                            fusedEnd = pc3 + 1;
                        } else if (isInt && op2 == CH_OP_STRICT_EQ && pc3 < codeLen &&
                                   OP_OF(code[pc3]) == CH_OP_JMP_TRUE && A_OF(code[pc3]) == A_OF(w2)) {
                            fused = CH_XOP_KI_STRICT_EQ_JT;
                            fusedEnd = pc3 + 1;
                        }
                        break;
                    }
                    default:
                        break;
                }
            } else if (isInt && op2 == CH_OP_SET_PROP && B_OF(w2) == k && A_OF(w2) != k) {
                fused = CH_XOP_KI_SET_PROP;
            } else if (isInt && SBX_OF(w1) >= 0 && op2 == CH_OP_GET_ELEM && C_OF(w2) == k && B_OF(w2) != k) {
                fused = CH_XOP_KI_GET_ELEM;
            }
            if (fused == 0 && op2 == CH_OP_ARRAY_PUSH && B_OF(w2) == k && A_OF(w2) != k) {
                /* Array items (see L_array_push): the ARRAY_PUSH appends the register that the
                 * first instruction writes, to an array held in another register. */
                fused = isInt ? CH_XOP_KI_ARRAY_PUSH : CH_XOP_KC_ARRAY_PUSH;
            }
            break;
        }
        case CH_OP_INC_REG:
            if (C_OF(w1) != 0u) break; /* CH_UPDATE_KEEP_OLD */
            if (op2 == CH_OP_GET_ELEM && C_OF(w2) == A_OF(w1) && B_OF(w2) != A_OF(w1)) {
                const uint32_t pc3 = pc2 + len2;
                if (pc3 < codeLen && OP_OF(code[pc3]) == CH_OP_ADD &&
                    (B_OF(code[pc3]) == A_OF(w2) || C_OF(code[pc3]) == A_OF(w2))) {
                    fused = CH_XOP_INC_GET_ELEM_ADD;
                    fusedEnd = pc3 + 1u;
                } else {
                    fused = CH_XOP_INC_GET_ELEM;
                }
            } else if (op2 == CH_OP_JMP) {
                fused = CH_XOP_INC_JMP;
                /* A backward jump to a loop header that this pass already fused (see CH_XOP_INC_LOOP_*).
                 * Its fused opcode guarantees the header's shape: the compare (whose right operand is the
                 * constant register for KI and KC) and its JMP_FALSE follow. For LEN, the compare's right
                 * operand must be the GET_LENGTH result. */
                const int64_t t = (int64_t)pc2 + 1 + SBX_OF(w2);
                if (t >= 0 && t < (int64_t)pc && (uint64_t)t + 3u <= codeLen) {
                    const uint32_t h0 = code[t];
                    switch (OP_OF(h0)) {
                        case CH_XOP_KI_LT_JF: fused = CH_XOP_INC_LOOP_KI_LT; break;
                        case CH_XOP_KI_LE_JF: fused = CH_XOP_INC_LOOP_KI_LE; break;
                        case CH_XOP_KC_LT_JF: fused = CH_XOP_INC_LOOP_KC_LT; break;
                        case CH_XOP_KC_LE_JF: fused = CH_XOP_INC_LOOP_KC_LE; break;
                        case CH_XOP_LT_JF: fused = CH_XOP_INC_LOOP_R_LT; break;
                        case CH_XOP_LE_JF: fused = CH_XOP_INC_LOOP_R_LE; break;
                        case CH_OP_GET_LENGTH: {
                            const uint32_t h1 = code[t + 1];
                            if (C_OF(h1) == A_OF(h0)) {
                                if (OP_OF(h1) == CH_XOP_LT_JF) {
                                    fused = CH_XOP_INC_LOOP_LEN_LT;
                                } else if (OP_OF(h1) == CH_XOP_LE_JF) {
                                    fused = CH_XOP_INC_LOOP_LEN_LE;
                                }
                            }
                            break;
                        }
                        case CH_XOP_UPVAL_LOAD_CELL: {
                            if ((uint64_t)t + 4u <= codeLen) {
                                const uint32_t h1 = code[t + 1];
                                const uint32_t h2 = code[t + 2];
                                if (OP_OF(h1) == CH_OP_LOAD_CELL && C_OF(h2) == A_OF(h1)) {
                                    if (OP_OF(h2) == CH_XOP_LT_JF) {
                                        fused = CH_XOP_INC_LOOP_UPVAL_LT;
                                    } else if (OP_OF(h2) == CH_XOP_LE_JF) {
                                        fused = CH_XOP_INC_LOOP_UPVAL_LE;
                                    }
                                }
                            }
                            break;
                        }
                        default:
                            break;
                    }
                }
            }
            break;
        case CH_OP_DEC_REG:
            if (C_OF(w1) != 0u) break; /* CH_UPDATE_KEEP_OLD */
            if (op2 == CH_OP_LOAD_INT && A_OF(w2) != A_OF(w1) && pc2 + 2u < codeLen) {
                const uint32_t w3 = code[pc2 + 1u];
                const uint32_t op3 = OP_OF(w3);
                const uint32_t w4 = code[pc2 + 2u];
                if ((op3 == CH_OP_GE || op3 == CH_OP_GT) && B_OF(w3) == A_OF(w1) && C_OF(w3) == A_OF(w2) &&
                    OP_OF(w4) == CH_OP_JMP_FALSE && A_OF(w4) == A_OF(w3)) {
                    fused = (op3 == CH_OP_GE) ? CH_XOP_DEC_KI_GE_JF : CH_XOP_DEC_KI_GT_JF;
                    fusedEnd = pc2 + 3u;
                }
            }
            break;
        case CH_OP_MOVE:
            switch (op2) {
            case CH_OP_INC_REG:
                if (A_OF(w1) != B_OF(w1) && A_OF(w2) == B_OF(w1)) {
                    const uint32_t pc3 = pc2 + len2;
                    if (pc3 < codeLen && OP_OF(code[pc3]) == CH_OP_GET_ELEM &&
                        C_OF(code[pc3]) == A_OF(w1) && B_OF(code[pc3]) != A_OF(w1) && B_OF(code[pc3]) != B_OF(w1)) {
                        const uint32_t w3 = code[pc3];
                        if (pc3 + 2u < codeLen && OP_OF(code[pc3 + 1u]) == CH_OP_LOAD_INT &&
                            A_OF(code[pc3 + 1u]) != A_OF(w3) && OP_OF(code[pc3 + 2u]) == CH_OP_SHR &&
                            B_OF(code[pc3 + 2u]) == A_OF(w3) && C_OF(code[pc3 + 2u]) == A_OF(code[pc3 + 1u])) {
                            fused = CH_XOP_POSTINC_GET_ELEM_KI_SHR;
                            fusedEnd = pc3 + 3u;
                        } else {
                            fused = CH_XOP_POSTINC_GET_ELEM;
                            fusedEnd = pc3 + 1u;
                        }
                    } else {
                        fused = CH_XOP_POSTINC;
                    }
                }
                break;
            case CH_OP_GET_ELEM:
                if (!(pc2 + 1u < codeLen &&
                      ((OP_OF(code[pc2 + 1u]) == CH_OP_ADD &&
                        (B_OF(code[pc2 + 1u]) == A_OF(w2) || C_OF(code[pc2 + 1u]) == A_OF(w2))) ||
                       (OP_OF(code[pc2 + 1u]) == CH_OP_LOAD_INT && pc2 + 2u < codeLen &&
                        OP_OF(code[pc2 + 2u]) == CH_OP_BIT_AND &&
                        B_OF(code[pc2 + 2u]) == A_OF(w2) && C_OF(code[pc2 + 2u]) == A_OF(code[pc2 + 1u]))))) {
                    fused = CH_XOP_MOVE_GET_ELEM;
                }
                break;
            case CH_OP_SET_PROP:
                if (B_OF(w2) == A_OF(w1) && A_OF(w2) != A_OF(w1)) fused = CH_XOP_MV_SET_PROP; /* store item */
                break;
            case CH_OP_ARRAY_PUSH:
                if (B_OF(w2) == A_OF(w1) && A_OF(w2) != A_OF(w1)) fused = CH_XOP_MV_ARRAY_PUSH; /* array item */
                break;
            case CH_OP_RET:
                fused = CH_XOP_MOVE_RET;
                break;
            case CH_OP_MOVE: {
                if (A_OF(w2) == A_OF(w1) + 1u) {
                    /* The argument MOVEs of a fused iterator step (see CH_XOP_ITER_MOVE3): the CALL gets its
                     * own fused opcode here as well, since the MOVE handler jumps straight to it. */
                    uint32_t callPc = 0, stepOp = 0, end = 0;
                    const uint32_t k = ch_fuse_iter_moves(code, codeLen, pc, doneAtom, valueAtom, &callPc, &stepOp, &end);
                    if (k != 0) {
                        code[callPc] = (code[callPc] & ~0xffu) | stepOp;
                        fused = k;
                        fusedEnd = end;
                    }
                }
                if (fused != 0) break;
                /* Leave the second MOVE to its own fusion when it starts a store item, an array
                 * item, a MOVE + RET, or the MOVEs of an iterator step. The second MOVE is not
                 * fused, so a jump to it runs it as usual. */
                const uint32_t pc3 = pc2 + 1u;
                const uint32_t op3 = pc3 < codeLen ? OP_OF(code[pc3]) : CH_OP_NOP;
                uint32_t callPc = 0, stepOp = 0, end = 0;
                if (op3 != CH_OP_RET &&
                    !((op3 == CH_OP_SET_PROP || op3 == CH_OP_ARRAY_PUSH) && B_OF(code[pc3]) == A_OF(w2) && A_OF(code[pc3]) != A_OF(w2)) &&
                    ch_fuse_iter_moves(code, codeLen, pc2, doneAtom, valueAtom, &callPc, &stepOp, &end) == 0) {
                    fused = CH_XOP_MOVE2;
                    fusedEnd = pc3;
                }
                break;
            }
            case CH_OP_CALL: {
                /* A CALL that starts a fused iterator step or a for-of loop keeps that fusion instead. */
                uint32_t end = 0;
                if (ch_fuse_iter_step(code, codeLen, pc2, doneAtom, valueAtom, &end) == 0 &&
                    !ch_fuse_for_of_start(code, codeLen, pc2, doneAtom, valueAtom)) {
                    fused = CH_XOP_MOVE_CALL;
                }
                break;
            }
            case CH_OP_CALL_METHOD:
                fused = CH_XOP_MOVE_CALL_METHOD;
                break;
            default:
                break;
            }
            break;
        case CH_OP_LEAVE_TRY:
            if (op2 == CH_OP_JMP) {
                fused = CH_XOP_LEAVE_TRY_JMP;
                const uint32_t next = w1 == CH_OP_LEAVE_TRY ? ch_fuse_for_of_next(code, codeLen, pc) : 0u;
                if (next != 0) {
                    code[pc] = next;
                    pc = fusedEnd;
                    continue;
                }
            }
            break;
        case CH_OP_LOAD_IMM:
            if (op2 == CH_OP_SET_PROP || op2 == CH_OP_ARRAY_PUSH) {
                /* Store items (see L_x_ki_set_prop): the SET_PROP stores the register that the first
                 * instruction writes, into an object held in another register. The same for the
                 * array items of ARRAY_PUSH. */
                if (B_OF(w2) == A_OF(w1) && A_OF(w2) != A_OF(w1)) {
                    fused = op2 == CH_OP_SET_PROP ? CH_XOP_IMM_SET_PROP : CH_XOP_IMM_ARRAY_PUSH;
                }
            } else if (op2 == CH_OP_RET) {
                fused = CH_XOP_IMM_RET;
            } else if ((op2 == CH_OP_STRICT_EQ || op2 == CH_OP_STRICT_NEQ ||
                        (B_OF(w1) <= 1u && (op2 == CH_OP_EQ || op2 == CH_OP_NEQ))) &&
                       (C_OF(w2) == A_OF(w1)) != (B_OF(w2) == A_OF(w1)) && pc2 + len2 < codeLen &&
                       (OP_OF(code[pc2 + len2]) == CH_OP_JMP_FALSE || OP_OF(code[pc2 + len2]) == CH_OP_JMP_TRUE) &&
                       A_OF(code[pc2 + len2]) == A_OF(w2)) {
                fused = (op2 == CH_OP_EQ || op2 == CH_OP_NEQ) ? CH_XOP_IMM_NULLISH_JMP : CH_XOP_IMM_STRICT_JMP;
                fusedEnd = pc2 + len2 + 1;
            }
            break;
        case CH_OP_LOAD_STR:
            if ((op2 == CH_OP_SET_PROP || op2 == CH_OP_ARRAY_PUSH) && B_OF(w2) == A_OF(w1) && A_OF(w2) != A_OF(w1)) {
                fused = op2 == CH_OP_SET_PROP ? CH_XOP_STR_SET_PROP : CH_XOP_STR_ARRAY_PUSH;
            }
            break;
        case CH_OP_GET_ELEM:
            if (op2 == CH_OP_ADD && (B_OF(w2) == A_OF(w1) || C_OF(w2) == A_OF(w1))) {
                fused = CH_XOP_GET_ELEM_ADD;
            } else if (op2 == CH_OP_LOAD_INT && A_OF(w2) != A_OF(w1) && pc2 + 1u < codeLen &&
                       OP_OF(code[pc2 + 1u]) == CH_OP_BIT_AND &&
                       B_OF(code[pc2 + 1u]) == A_OF(w1) && C_OF(code[pc2 + 1u]) == A_OF(w2)) {
                fused = CH_XOP_GET_ELEM_KI_AND;
                fusedEnd = pc2 + 2u;
            }
            break;
        case CH_OP_ADD:
            if (op2 == CH_OP_LOAD_STR && A_OF(w2) != A_OF(w1) && pc2 + 1u < codeLen) {
                const uint32_t w3 = code[pc2 + 1u];
                if (OP_OF(w3) == CH_OP_ADD && B_OF(w3) == A_OF(w1) && C_OF(w3) == A_OF(w2) &&
                    (A_OF(w3) == A_OF(w1) ||
                     ch_interp_reg_dead_soon_static(code, code + pc2 + 2u, code + codeLen, A_OF(w1)))) {
                    fused = CH_XOP_ADD_STR3;
                    fusedEnd = pc2 + 2u;
                }
            } else if (op2 == CH_OP_MOVE && B_OF(w2) == A_OF(w1)) {
                fused = CH_XOP_ADD_MOVE;
            }
            break;
        case CH_OP_SUB:
            if (op2 == CH_OP_MOVE && B_OF(w2) == A_OF(w1)) fused = CH_XOP_SUB_MOVE;
            break;
        case CH_OP_MUL:
            if (op2 == CH_OP_ADD && (B_OF(w2) == A_OF(w1) || C_OF(w2) == A_OF(w1))) {
                const uint32_t pc3 = pc2 + len2;
                if (pc3 < codeLen && OP_OF(code[pc3]) == CH_OP_MUL &&
                    (B_OF(code[pc3]) == A_OF(w2) || C_OF(code[pc3]) == A_OF(w2))) {
                    fused = CH_XOP_MUL_ADD_MUL;
                    fusedEnd = pc3 + 1u;
                } else {
                    fused = CH_XOP_MUL_ADD;
                }
            } else if (op2 == CH_OP_MUL && A_OF(w2) != A_OF(w1) &&
                       pc2 + len2 < codeLen && OP_OF(code[pc2 + len2]) == CH_OP_ADD &&
                       ((B_OF(code[pc2 + len2]) == A_OF(w1) && C_OF(code[pc2 + len2]) == A_OF(w2)) ||
                        (B_OF(code[pc2 + len2]) == A_OF(w2) && C_OF(code[pc2 + len2]) == A_OF(w1)))) {
                fused = CH_XOP_MUL2_ADD;
                fusedEnd = pc2 + len2 + 1u;
            } else if (op2 == CH_OP_MOVE && B_OF(w2) == A_OF(w1)) {
                fused = CH_XOP_MUL_MOVE;
            }
            break;
        case CH_OP_SET_ELEM:
            if (op2 == CH_OP_MOVE && B_OF(w2) == C_OF(w1)) fused = CH_XOP_SET_ELEM_MOVE;
            break;
        case CH_OP_NEW_OBJECT:
            if (op2 == CH_OP_SET_PROP && A_OF(w2) == A_OF(w1) && B_OF(w2) != A_OF(w1)) {
                const uint32_t objReg = A_OF(w1);
                const uint32_t inlineCap = B_OF(w1);
                const uint32_t cap = inlineCap == 0u ? 4u : (inlineCap < 2u ? 2u : inlineCap);
                const uint32_t maxProps = cap < 6u ? cap : 6u;
                uint32_t count = 0u;
                uint32_t scan = pc2;
                while (count < maxProps && scan + 1u < codeLen &&
                       OP_OF(code[scan]) == CH_OP_SET_PROP &&
                       A_OF(code[scan]) == objReg && B_OF(code[scan]) != objReg) {
                    count++;
                    scan += 2u;
                }
                if (count >= 1u) {
                    const int isResult = count == 2u && ch_fuse_is_step_result(code, codeLen, pc2, objReg, doneAtom, valueAtom);
                    code[pc] = (count << 24) | (w1 & 0x00ffff00u) | (isResult ? CH_XOP_STEP_RESULT : CH_XOP_NEW_OBJECT_PROPS);
                    pc = scan;
                    continue;
                }
            }
            break;
        case CH_OP_JMP: {
            const int64_t t = (int64_t)pc + 1 + SBX_OF(w1);
            if (t >= 0 && t < (int64_t)pc && (uint64_t)t + 4u <= codeLen) {
                const uint32_t hop = OP_OF(code[t]);
                if (hop == CH_XOP_DEC_KI_GE_JF) {
                    fused = CH_XOP_JMP_DEC_LOOP_GE;
                    fusedEnd = pc2;
                } else if (hop == CH_XOP_DEC_KI_GT_JF) {
                    fused = CH_XOP_JMP_DEC_LOOP_GT;
                    fusedEnd = pc2;
                }
            }
            break;
        }
        case CH_OP_LT:
        case CH_OP_LE:
        case CH_OP_GT:
        case CH_OP_GE:
        case CH_OP_EQ:
        case CH_OP_NEQ:
        case CH_OP_STRICT_EQ:
        case CH_OP_STRICT_NEQ:
            if ((op2 == CH_OP_JMP_FALSE || op2 == CH_OP_JMP_TRUE) && A_OF(w2) == A_OF(w1)) {
                fused = (op2 == CH_OP_JMP_FALSE ? CH_XOP_LT_JF : CH_XOP_LT_JT) + (op1 - CH_OP_LT);
            }
            break;
        case CH_OP_CALL:
            if (op2 == CH_OP_GET_PROP) {
                fused = ch_fuse_iter_step(code, codeLen, pc, doneAtom, valueAtom, &fusedEnd);
                if (fused == 0 && ch_fuse_for_of_start(code, codeLen, pc, doneAtom, valueAtom)) {
                    fused = CH_XOP_FOR_OF_START;
                    fusedEnd = pc + 5u; /* the instructions after it start their own fusions */
                }
            }
            break;
        case CH_OP_GET_PROP:
            if (op2 == CH_OP_GET_PROP) {
                const uint32_t pc3 = pc2 + len2;
                const uint8_t r1 = A_OF(w1), r2 = A_OF(w2);
                if (pc3 < codeLen && r1 != r2 && r1 != B_OF(w2)) {
                    const uint32_t w3 = code[pc3];
                    const uint32_t op3 = OP_OF(w3);
                    if (op3 == CH_OP_ADD && ((B_OF(w3) == r1 && C_OF(w3) == r2) || (B_OF(w3) == r2 && C_OF(w3) == r1))) {
                        fused = CH_XOP_GET_PROP2_ADD;
                        fusedEnd = pc3 + 1u;
                    } else if (op3 == CH_OP_SUB && B_OF(w3) == r1 && C_OF(w3) == r2) {
                        fused = CH_XOP_GET_PROP2_SUB;
                        fusedEnd = pc3 + 1u;
                    } else if (op3 == CH_OP_MUL && ((B_OF(w3) == r1 && C_OF(w3) == r2) || (B_OF(w3) == r2 && C_OF(w3) == r1))) {
                        fused = CH_XOP_GET_PROP2_MUL;
                        fusedEnd = pc3 + 1u;
                    } else {
                        fused = CH_XOP_GET_PROP2;
                    }
                } else {
                    fused = CH_XOP_GET_PROP2;
                }
            } else if (op2 == CH_OP_LOAD_IMM && B_OF(w2) <= 1u &&
                       A_OF(w2) != A_OF(w1) && pc2 + 2u < codeLen &&
                       (OP_OF(code[pc2 + 1u]) == CH_OP_EQ || OP_OF(code[pc2 + 1u]) == CH_OP_NEQ) &&
                       ((B_OF(code[pc2 + 1u]) == A_OF(w1) && C_OF(code[pc2 + 1u]) == A_OF(w2)) ||
                        (B_OF(code[pc2 + 1u]) == A_OF(w2) && C_OF(code[pc2 + 1u]) == A_OF(w1))) &&
                       (OP_OF(code[pc2 + 2u]) == CH_OP_JMP_FALSE || OP_OF(code[pc2 + 2u]) == CH_OP_JMP_TRUE) &&
                       A_OF(code[pc2 + 2u]) == A_OF(code[pc2 + 1u])) {
                fused = CH_XOP_GET_PROP_NULLISH_JMP;
                fusedEnd = pc2 + 3u;
            } else if (op2 == CH_OP_MUL && (B_OF(w2) == A_OF(w1) || C_OF(w2) == A_OF(w1))) {
                fused = CH_XOP_GET_PROP_MUL;
            }
            break;
        case CH_OP_NEW_CLOSURE:
            if ((op2 == CH_OP_SET_CL_UPVAL && A_OF(w2) == A_OF(w1)) ||
                (op2 == CH_OP_GET_UPVAL && A_OF(w2) != A_OF(w1) && pc2 + 1u < codeLen &&
                 OP_OF(code[pc2 + 1u]) == CH_OP_SET_CL_UPVAL &&
                 A_OF(code[pc2 + 1u]) == A_OF(w1) && C_OF(code[pc2 + 1u]) == A_OF(w2))) {
                const uint8_t clReg = A_OF(w1);
                uint32_t scan = pc2;
                while (scan < codeLen) {
                    const uint32_t ws = code[scan];
                    const uint32_t ops = OP_OF(ws);
                    if (ops == CH_OP_SET_CL_UPVAL && A_OF(ws) == clReg) {
                        scan += 1u;
                    } else if (ops == CH_OP_GET_UPVAL && A_OF(ws) != clReg && scan + 1u < codeLen &&
                               OP_OF(code[scan + 1u]) == CH_OP_SET_CL_UPVAL &&
                               A_OF(code[scan + 1u]) == clReg && C_OF(code[scan + 1u]) == A_OF(ws)) {
                        scan += 2u;
                    } else {
                        break;
                    }
                }
                fused = CH_XOP_NEW_CLOSURE_UPVALS;
                fusedEnd = scan;
            }
            break;
        case CH_OP_TYPEOF:
            if (op2 == CH_OP_LOAD_STR && A_OF(w2) != A_OF(w1)) {
                const uint32_t pc3 = pc2 + len2;
                if (pc3 < codeLen) {
                    const uint32_t w3 = code[pc3];
                    const uint32_t op3 = OP_OF(w3);
                    if ((op3 == CH_OP_STRICT_EQ || op3 == CH_OP_STRICT_NEQ) &&
                        ((B_OF(w3) == A_OF(w1) && C_OF(w3) == A_OF(w2)) || (B_OF(w3) == A_OF(w2) && C_OF(w3) == A_OF(w1)))) {
                        fused = CH_XOP_TYPEOF_IS;
                        fusedEnd = pc3 + 1;
                        if (pc3 + 1 < codeLen) {
                            const uint32_t w4 = code[pc3 + 1];
                            if ((OP_OF(w4) == CH_OP_JMP_FALSE || OP_OF(w4) == CH_OP_JMP_TRUE) && A_OF(w4) == A_OF(w3)) {
                                fused = CH_XOP_TYPEOF_IS_JMP;
                                fusedEnd = pc3 + 2;
                            }
                        }
                    }
                }
            }
            break;
        case CH_OP_LOAD_THIS:
            if (B_OF(w1) <= 1u) {
                if (op2 == CH_OP_GET_PROP && B_OF(w2) == A_OF(w1)) {
                    fused = CH_XOP_THIS_GET_PROP;
                } else if (op2 == CH_OP_SET_PROP && A_OF(w2) == A_OF(w1) && B_OF(w2) != A_OF(w1)) {
                    fused = CH_XOP_THIS_SET_PROP;
                } else if (op2 == CH_OP_CALL_METHOD && B_OF(w2) == A_OF(w1)) {
                    fused = CH_XOP_THIS_CALL_METHOD;
                }
            }
            break;
        case CH_OP_GET_UPVAL:
            if (op2 == CH_OP_LOAD_CELL && B_OF(w2) == A_OF(w1)) {
                const int isResume = pc <= 1u && A_OF(w2) == A_OF(w1) && fusedEnd < codeLen &&
                    OP_OF(code[fusedEnd]) == CH_OP_SWITCH_INT && A_OF(code[fusedEnd]) == A_OF(w1);
                if (isResume) {
                    fused = CH_XOP_STEP_RESUME;
                } else if (fusedEnd + 1u < codeLen) {
                    const uint32_t w3 = code[fusedEnd];
                    const uint32_t op3 = OP_OF(w3);
                    const uint32_t w4 = code[fusedEnd + 1u];
                    const uint32_t op4 = OP_OF(w4);
                    const uint8_t dstLc = A_OF(w2);
                    if ((op3 == CH_OP_STRICT_EQ || op3 == CH_OP_STRICT_NEQ) &&
                        (C_OF(w3) == dstLc) != (B_OF(w3) == dstLc) &&
                        (op4 == CH_OP_JMP_FALSE || op4 == CH_OP_JMP_TRUE) &&
                        A_OF(w4) == A_OF(w3)) {
                        const uint8_t xr = (B_OF(w3) == dstLc) ? C_OF(w3) : B_OF(w3);
                        if (xr != A_OF(w1) && xr != dstLc) {
                            fused = CH_XOP_UPVAL_CELL_STRICT_JMP;
                            fusedEnd += 2u;
                        }
                    }
                }
                if (fused == 0) fused = CH_XOP_UPVAL_LOAD_CELL;
            } else if ((op2 == CH_OP_STRICT_EQ || op2 == CH_OP_STRICT_NEQ) &&
                       (C_OF(w2) == A_OF(w1)) != (B_OF(w2) == A_OF(w1)) &&
                       pc2 + 1u < codeLen &&
                       (OP_OF(code[pc2 + 1u]) == CH_OP_JMP_FALSE || OP_OF(code[pc2 + 1u]) == CH_OP_JMP_TRUE) &&
                       A_OF(code[pc2 + 1u]) == A_OF(w2)) {
                fused = CH_XOP_UPVAL_STRICT_JMP;
                fusedEnd = pc2 + 2u;
            } else if (op2 == CH_OP_STORE_CELL && A_OF(w2) == A_OF(w1)) {
                uint32_t result, pairs;
                fused = CH_XOP_UPVAL_STORE_CELL;
                if (ch_fuse_is_step_save(code, codeLen, pc, &result, &pairs) && pairs >= 2u) {
                    fused = CH_XOP_STEP_SAVE;
                    while (OP_OF(code[fusedEnd]) != CH_OP_RET) fusedEnd++;
                }
            } else if (op2 == CH_OP_GET_ELEM && C_OF(w2) == A_OF(w1) && B_OF(w2) != A_OF(w1)) {
                fused = CH_XOP_UPVAL_GET_ELEM;
            } else if (op2 == CH_OP_SET_ELEM && B_OF(w2) == A_OF(w1) && A_OF(w2) != A_OF(w1) && C_OF(w2) != A_OF(w1)) {
                fused = CH_XOP_UPVAL_SET_ELEM;
            }
            break;
        default:
            break;
        }

        if (fused != 0) {
            if (op1 == CH_OP_INC_REG && op2 == CH_OP_JMP) {
                /* INC_REG + JMP: B and C (unused by this INC_REG) carry the JMP's offset. */
                code[pc] = ((uint32_t)(uint16_t)SBX_OF(w2) << 16) | (w1 & 0xff00u) | fused;
            } else {
                code[pc] = (w1 & ~0xffu) | fused;
            }
            for (uint32_t q = pc2; q < fusedEnd; ) {
                const uint32_t opq = OP_OF(code[q]);
                if (opq < CH_OP_COUNT && (ch_walk_info[opq] & CH_WALK_JUMP) && ch_fuse_visit_jump(code, codeLen, q)) {
                    prologue = 0;
                }
                q += ch_interp_insn_words(opq, code[q]);
            }
            pc = fusedEnd;
        } else {
            pc = pc2;
        }
    }
    if (prologue) {
        code[0] = (uint32_t)CH_XOP_UNDEF_PROLOGUE | ((uint32_t)A_OF(code[0]) << 8) | (run << 16) | (minReg << 24);
    }
}

/* The first word of the instruction at `pc` as the compiler wrote it, for code that chamois_interp_fuse and the handlers
 * changed. *outOp gets its opcode. */
static uint32_t ch_interp_canon_word(const uint32_t *src, uint32_t pc, uint32_t codeLen, uint32_t *outOp) {
    uint32_t w = src[pc];
    uint32_t op = OP_OF(w);
    if (pc == 0 && op == CH_XOP_FUSE_ENTRY) {
        w = src[codeLen];
        op = OP_OF(w);
    }
    uint32_t canonOp = op;
    uint32_t outW = w;
    if (op >= CH_OP_COUNT) {
        if (op >= CH_XOP_LT_JF && op <= CH_XOP_STRICT_NEQ_JF) {
            canonOp = CH_OP_LT + (op - CH_XOP_LT_JF);
            outW = (w & ~0xffu) | canonOp;
        } else if (op >= CH_XOP_LT_JT && op <= CH_XOP_STRICT_NEQ_JT) {
            canonOp = CH_OP_LT + (op - CH_XOP_LT_JT);
            outW = (w & ~0xffu) | canonOp;
        } else if (op == CH_XOP_INC_JMP || (op >= CH_XOP_INC_LOOP_KI_LT && op <= CH_XOP_INC_LOOP_UPVAL_LE)) {
            canonOp = CH_OP_INC_REG;
            outW = (w & 0xff00u) | canonOp;
        } else if (op == CH_XOP_NEW_OBJECT_PROPS || op == CH_XOP_STEP_RESULT) {
            canonOp = CH_OP_NEW_OBJECT;
            outW = (w & 0xffff00u) | canonOp;
        } else if (op == CH_XOP_UNDEF_PROLOGUE) {
            canonOp = CH_OP_LOAD_IMM;
            outW = (w & 0xff00u) | canonOp;
        } else if ((op >= CH_XOP_KI_ADD && op <= CH_XOP_KI_USHR) ||
                   (op >= CH_XOP_KI_LT_JF && op <= CH_XOP_KI_STRICT_NEQ_JF) ||
                   op == CH_XOP_KI_SET_PROP || op == CH_XOP_KI_STRICT_EQ_JT ||
                   op == CH_XOP_KI_ARRAY_PUSH || op == CH_XOP_KI_GET_ELEM ||
                   op == CH_XOP_KI_AND_SHL || op == CH_XOP_KI_SHR_ADD) {
            canonOp = CH_OP_LOAD_INT;
            outW = (w & ~0xffu) | canonOp;
        } else if ((op >= CH_XOP_KC_ADD && op <= CH_XOP_KC_BIT_XOR) ||
                   (op >= CH_XOP_KC_LT_JF && op <= CH_XOP_KC_STRICT_NEQ_JF) ||
                   op == CH_XOP_KC_ARRAY_PUSH || op == CH_XOP_KC_AND_SET_ELEM) {
            canonOp = CH_OP_LOAD_CONST;
            outW = (w & ~0xffu) | canonOp;
        } else {
            switch (op) {
                case CH_XOP_GET_PROP2:
                case CH_XOP_GET_PROP2_ADD:
                case CH_XOP_GET_PROP2_SUB:
                case CH_XOP_GET_PROP2_MUL:
                case CH_XOP_GET_PROP_MUL:
                case CH_XOP_GET_PROP_MEGA:
                case CH_XOP_GET_PROP_PRIM:
                case CH_XOP_GET_PROP_PROTO:
                case CH_XOP_GET_PROP_NULLISH_JMP:
                    canonOp = CH_OP_GET_PROP; break;
                case CH_XOP_CALL_METHOD_MEGA:
                case CH_XOP_CALL_METHOD_JSI:
                case CH_XOP_CALL_METHOD_BUILTIN:
                case CH_XOP_CALL_METHOD_BUILTIN_DEAD:
                case CH_XOP_CALL_METHOD_PROMISE_RESOLVE:
                case CH_XOP_CALL_METHOD_MAP_GET:
                case CH_XOP_CALL_METHOD_MAP_SET:
                case CH_XOP_CALL_METHOD_WEAKMAP_GET:
                case CH_XOP_CALL_METHOD_WEAKMAP_HAS:
                case CH_XOP_CALL_METHOD_WEAKMAP_SET:
                case CH_XOP_CALL_METHOD_STATIC:
                case CH_XOP_CALL_METHOD_LEAF:
                case CH_XOP_CALL_METHOD_LEAF_PROP:
                case CH_XOP_CALL_METHOD_POLY:
                case CH_XOP_CALL_APPLY_LAZY_ARGS:
                    canonOp = CH_OP_CALL_METHOD; break;
                case CH_XOP_CALL_BUILTIN:
                case CH_XOP_CALL_ASYNC:
                case CH_XOP_FOR_OF_START:
                    canonOp = CH_OP_CALL; break;
                case CH_XOP_CALL_THIS_BUILTIN:
                    canonOp = CH_OP_CALL_THIS; break;
                case CH_XOP_GET_ELEM_BYVAL:
                case CH_XOP_GET_ELEM_TYPED:
                case CH_XOP_GET_ELEM_STR:
                case CH_XOP_GET_ELEM_SYMBOL:
                case CH_XOP_GET_ELEM_ARGS:
                case CH_XOP_GET_ELEM_ADD:
                case CH_XOP_GET_ELEM_KI_AND:
                    canonOp = CH_OP_GET_ELEM; break;
                case CH_XOP_GET_LENGTH_ARGS:
                    canonOp = CH_OP_GET_LENGTH; break;
                case CH_XOP_LOAD_LAZY_ARGS:
                    canonOp = CH_OP_LOAD_ARGUMENTS; break;
                case CH_XOP_SET_ELEM_BYVAL:
                case CH_XOP_SET_ELEM_SYMBOL:
                case CH_XOP_SET_ELEM_MOVE:
                    canonOp = CH_OP_SET_ELEM; break;
                case CH_XOP_ADD_MOVE:
                case CH_XOP_ADD_STR3:
                    canonOp = CH_OP_ADD; break;
                case CH_XOP_SUB_MOVE: canonOp = CH_OP_SUB; break;
                case CH_XOP_MUL_MOVE:
                case CH_XOP_MUL_ADD:
                case CH_XOP_MUL_ADD_MUL:
                case CH_XOP_MUL2_ADD:
                    canonOp = CH_OP_MUL; break;
                case CH_XOP_MV_SET_PROP:
                case CH_XOP_ITER_MOVE3:
                case CH_XOP_ITER_MOVE2:
                case CH_XOP_MOVE_RET:
                case CH_XOP_MOVE2:
                case CH_XOP_MOVE_CALL:
                case CH_XOP_MOVE_CALL_METHOD:
                case CH_XOP_MV_ARRAY_PUSH:
                case CH_XOP_POSTINC_GET_ELEM:
                case CH_XOP_POSTINC_GET_ELEM_KI_SHR:
                case CH_XOP_MOVE_GET_ELEM:
                case CH_XOP_POSTINC:
                    canonOp = CH_OP_MOVE; break;
                case CH_XOP_IMM_SET_PROP:
                case CH_XOP_IMM_STRICT_JMP:
                case CH_XOP_IMM_NULLISH_JMP:
                case CH_XOP_IMM_RET:
                case CH_XOP_IMM_ARRAY_PUSH:
                    canonOp = CH_OP_LOAD_IMM; break;
                case CH_XOP_STR_SET_PROP:
                case CH_XOP_STR_ARRAY_PUSH:
                    canonOp = CH_OP_LOAD_STR; break;
                case CH_XOP_TYPEOF_IS:
                case CH_XOP_TYPEOF_IS_JMP:
                    canonOp = CH_OP_TYPEOF; break;
                case CH_XOP_NEW_CLOSURE_UPVALS:
                    canonOp = CH_OP_NEW_CLOSURE; break;
                case CH_XOP_ITER_STEP:
                case CH_XOP_ITER_STEP_IMM:
                case CH_XOP_ITER_STEP_NOT:
                    canonOp = CH_OP_CALL; break;
                case CH_XOP_LEAVE_TRY_JMP:
                    canonOp = CH_OP_LEAVE_TRY; break;
                case CH_XOP_FOR_OF_NEXT:
                    *outOp = CH_OP_LEAVE_TRY;
                    return CH_OP_LEAVE_TRY;
                case CH_XOP_UPVAL_LOAD_CELL:
                case CH_XOP_UPVAL_STORE_CELL:
                case CH_XOP_UPVAL_STRICT_JMP:
                case CH_XOP_UPVAL_CELL_STRICT_JMP:
                case CH_XOP_UPVAL_GET_ELEM:
                case CH_XOP_UPVAL_SET_ELEM:
                case CH_XOP_STEP_RESUME:
                case CH_XOP_STEP_SAVE:
                    canonOp = CH_OP_GET_UPVAL; break;
                case CH_XOP_INC_GET_ELEM:
                case CH_XOP_INC_GET_ELEM_ADD:
                    canonOp = CH_OP_INC_REG; break;
                case CH_XOP_DEC_KI_GE_JF:
                case CH_XOP_DEC_KI_GT_JF:
                    canonOp = CH_OP_DEC_REG; break;
                case CH_XOP_JMP_DEC_LOOP_GE:
                case CH_XOP_JMP_DEC_LOOP_GT:
                    canonOp = CH_OP_JMP; break;
                case CH_XOP_THIS_GET_PROP:
                case CH_XOP_THIS_SET_PROP:
                case CH_XOP_THIS_CALL_METHOD:
                    canonOp = CH_OP_LOAD_THIS; break;
                default:
                    canonOp = CH_OP_NOP; break;
            }
            outW = (w & ~0xffu) | canonOp;
        }
    }
    *outOp = canonOp;
    return outW;
}

void chamois_interp_unfuse_copy(const uint32_t *src, uint32_t *dst, uint32_t codeLen) {
    uint32_t pc = 0;
    while (pc < codeLen) {
        uint32_t canonOp;
        const uint32_t outW = ch_interp_canon_word(src, pc, codeLen, &canonOp);
        dst[pc] = outW;
        const uint32_t nwords = ch_interp_insn_words(canonOp, outW);
        for (uint32_t k = 1u; k < nwords && pc + k < codeLen; k++) {
            dst[pc + k] = src[pc + k];
        }
        pc += nwords;
    }
}

/* It follows `this` through registers and one cell, in the order of the code and without its jumps: the count is a hint.
 * `this` is in a cell when an arrow function uses it, and in each derived constructor, where the call
 * `__ch_bind_this(cell, value)` after super() writes the cell and returns `this`. The code can be of a function that no
 * verifier read yet. */
uint32_t ch_ctor_scan_names(const uint32_t *code, uint32_t codeLen, const uint32_t *atomMap, ChCtorName *names, uint32_t count) {
    uint64_t isThis[4] = { 0, 0, 0, 0 };
    uint32_t thisCell = UINT32_MAX;
    int binds = 0; /* the call of __ch_bind_this is next */
    uint8_t copyOf[256];
    for (uint32_t i = 0; i < 256u; i++) copyOf[i] = (uint8_t)i;
    for (uint32_t pc = 0; pc < codeLen && count < CH_CTOR_INLINE_MAX;) {
        uint32_t op;
        const uint32_t w = ch_interp_canon_word(code, pc, codeLen, &op);
        const uint32_t a = A_OF(w), b = B_OF(w);
        const uint64_t bit = UINT64_C(1) << (a & 63u);
        const int bIsThis = (isThis[b >> 6] >> (b & 63u)) & 1u;
        int writesThis = 0;
        switch (op) {
            case CH_OP_LOAD_THIS:
                writesThis = 1;
                break;
            case CH_OP_SUPER_INIT:
                writesThis = 1;
                binds = 1;
                break;
            case CH_OP_MOVE:
                writesThis = bIsThis;
                copyOf[a] = copyOf[b];
                break;
            case CH_OP_NEW_CELL:
                if (bIsThis) thisCell = a;
                break;
            case CH_OP_LOAD_CELL:
                writesThis = b == thisCell;
                break;
            case CH_OP_STORE_CELL:
                if (bIsThis) thisCell = a;
                goto next;
            case CH_OP_CALL: {
                const uint32_t value = (b + 2u) & 255u;
                if (!binds || C_OF(w) != 2u || ((isThis[value >> 6] >> (value & 63u)) & 1u) == 0u) break;
                binds = 0;
                thisCell = copyOf[(b + 1u) & 255u];
                writesThis = 1;
                break;
            }
            case CH_OP_SET_PROP: {
                if ((isThis[a >> 6] & bit) == 0u || pc + 1u >= codeLen) goto next;
                const uint32_t atomId = code[pc + 1u] & 0xffffu;
                uint32_t i = 0;
                while (i < count && (names[i].atomId != atomId || names[i].atomMap != atomMap)) i++;
                if (i == count) names[count++] = (ChCtorName){ atomMap, atomId };
                goto next;
            }
            case CH_OP_NOP: case CH_OP_JMP: case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE:
            case CH_OP_SET_ELEM: case CH_OP_ARRAY_PUSH: case CH_OP_SET_CL_UPVAL: case CH_OP_SET_GLOBAL:
            case CH_OP_RET: case CH_OP_THROW: case CH_OP_ENTER_TRY: case CH_OP_LEAVE_TRY: case CH_OP_SET_PROTO:
            case CH_OP_SWITCH_INT: case CH_OP_SWITCH_STR:
                goto next;
            default:
                break;
        }
        if (op != CH_OP_MOVE) copyOf[a] = (uint8_t)a;
        if (writesThis) isThis[a >> 6] |= bit;
        else isThis[a >> 6] &= ~bit;
    next:
        pc += ch_interp_insn_words(op, w);
    }
    return count;
}

// @ref LLP 0003#inline-slots-of-constructors -- the first object of a class often lives as long as the program
uint32_t ch_ctor_first_inline_cap(ChVmState *vm, uint32_t newTargetOff) {
    const uint8_t *const cage = vm->cageBase;
    ChCtorName names[CH_CTOR_INLINE_MAX];
    uint32_t count = 0;
    ChFuncMeta *target = NULL;
    /* The parent classes run too, and they made their functions ready before the base class makes the object. */
    for (uint32_t off = newTargetOff, depth = 0; off != 0u && depth < 32u; depth++) {
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (cl.header.kind != CH_CELL_CLOSURE) break;
        const uint32_t fnId = ch_resolve_dense_fn_id(vm, cl.header.extra);
        if (fnId == UINT32_MAX) break;
        ChFuncMeta *const fm = &vm->funcs[fnId];
        if (target == NULL) target = fm;
        const int derived = (fm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0u;
        /* Each write has an inline cache of its own. */
        if (derived || depth > 0u || fm->numIcs > CH_CTOR_INLINE_DEFAULT) {
            /* A function that never ran in the interpreter has no code here, also when it has native code. */
            count = fm->code == NULL || fm->code == chamois_interp_prep_stub_ptr()
                ? vm->ops.ctorNames(vm, fnId, names, count)
                : ch_ctor_scan_names(fm->code, fm->codeLen, fm->atomMap, names, count);
        }
        if (!derived || cl.pad == 0u) break;
        memcpy(&off, cage + cl.pad + offsetof(ChObjectCell, proto), 4);
    }
    const uint32_t cap = count <= CH_CTOR_INLINE_DEFAULT ? CH_CTOR_INLINE_DEFAULT : (count + 3u) & ~3u;
    if (target != NULL && target->pad1 != 0u) target->ctorInlineCap = (uint16_t)cap;
    return cap;
}

/*
 * Direct host -> JS call (see DispatchABI.h). Mirrors JSVM.callLocked for the common case: a plain
 * closure in the active realm, called with no more arguments than it has registers. Every other
 * case returns CH_DISPATCH_FALLBACK before any state changes, so the Swift path handles it.
 *
 * The VM state is current here: every Swift boundary exit runs syncToC(), and the next Swift entry
 * runs syncFromC(), so this function reads and bumps vm->nurseryPtr through the dispatch loop only.
 * The arguments are copied into the new frame's registers before anything can allocate, so the
 * frame (walked by JSVM.visitRoots from vm->fp) roots them across GC.
 */
int32_t chamois_jsi_call_fast(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    if (__builtin_expect(vm->hostCallFastEnabled == 0 || vm->hasFuelLimit != 0, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    if (ch_is_object(callee)) {
        uint32_t off = ch_as_ptr(callee);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_NATIVE_FN &&
                (hdr.flags & CH_FLAG_JSI_HOST_FN) == 0 &&
                hdr.aux != CH_NATIVE_FAST_NONE) {
                if (ch_interp_call_builtin(vm, hdr.aux, thisVal, args, argc, outRet)) {
                    return CH_DISPATCH_OK;
                }
            }
        }
        return CH_DISPATCH_FALLBACK;
    }
    if (__builtin_expect(!ch_is_closure(callee), 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    if (__builtin_expect(vm->hostCallDepth >= vm->hostCallDepthMax, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    uint32_t clOff = ch_as_ptr(callee);
    if (__builtin_expect(clOff == 0, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, NULL, NULL, clOff, CH_FLAG_CLASS_CTOR, 1);
    if (__builtin_expect(fnId == UINT32_MAX, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    const ChFuncMeta *fm = &vm->funcs[fnId];
    const uint32_t numRegs = fm->numRegs;
    const uint32_t extra = argc > numRegs ? argc : 0u;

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
    if (__builtin_expect(frame >= vm->frameEnd || base + extra + numRegs > vm->regEnd, 0)) {
        return CH_DISPATCH_FALLBACK;
    }

    uint64_t *regs = base + extra;
    for (uint32_t i = 0; i < extra; i++) {
        base[i] = args[i];
    }
    const uint32_t copy = argc < numRegs ? argc : numRegs;
    for (uint32_t i = 0; i < copy; i++) {
        regs[i] = args[i];
    }
    ch_fill_undefined_regs(regs + copy, numRegs - copy);
    frame->savedIp = NULL;
    frame->savedIcs = NULL;
    frame->regs = regs;
    frame->argPtr = extra != 0 ? base : regs;
    frame->fnId = fnId;
    frame->closure = clOff;
    frame->thisVal = thisVal;
    frame->newTarget = CH_ETAG_UNDEFINED;
    frame->argc = (uint16_t)argc;
    frame->dstReg = 0;
    frame->tryDepth = 0;
    frame->pad = 0u;

    vm->fp = frame;
    vm->hostCallDepth++;
    uint64_t ret = CH_ETAG_UNDEFINED;
    int32_t st;
    ChAotFn aotFn = fm->aotFn;
    if (aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
        vm->aotDepth++;
        st = aotFn(vm, frame, &ret);
        vm->aotDepth--;
    } else {
        st = chamois_dispatch_run(vm, frame, &ret);
    }
    vm->hostCallDepth--;
    vm->fp = prevFp;
    *outRet = ret;
    return st;
}

int32_t chamois_drain_c_microtasks(ChVmState *vm, int32_t maxTasks, int32_t *outExecuted, ChMicrotaskEntry *outFallback) {
    int32_t executed = 0;
    while (vm->microtasks != NULL && vm->microtaskHead < vm->microtaskTail) {
        if (maxTasks >= 0 && executed >= maxTasks) {
            break;
        }
        if (vm->hasFuelLimit != 0u || vm->hostCallFastEnabled == 0u || vm->debugFlags != 0u) {
            break;
        }
#if CH_HAVE_TAIL_DISPATCH
        {
            const int32_t rem = maxTasks >= 0 ? (maxTasks - executed) : -1;
            int32_t ran = 0;
            ChMicrotaskEntry rest = { CH_ETAG_EMPTY, CH_ETAG_EMPTY, 0u, 0u };
            const int32_t tst = chamois_drain_c_microtasks_tail(vm, rem, &ran, &rest);
            executed += ran;
            if (rest.callback != CH_ETAG_EMPTY) {
                if (outFallback != NULL) *outFallback = rest;
                if (outExecuted != NULL) *outExecuted = executed;
                return tst;
            }
            if (tst == CH_DISPATCH_OK) {
                continue;
            }
            if (tst != CH_DISPATCH_FALLBACK) {
                if (outExecuted != NULL) *outExecuted = executed;
                return tst;
            }
        }
#endif
        const ChMicrotaskEntry entry = vm->microtasks[vm->microtaskHead];
        if ((entry.pad & CH_MICROTASK_PROMISE_JOB) != 0u) {
            ch_interp_microtask_pop(vm);
            ChMicrotaskEntry rest;
            const int32_t jst = ch_interp_run_promise_job(vm, &entry, &rest);
            if (jst == CH_DISPATCH_OK) {
                executed++;
                continue;
            }
            if (outFallback != NULL) *outFallback = rest;
            if (outExecuted != NULL) *outExecuted = executed;
            return jst;
        }
        if (!ch_is_closure(entry.callback)) {
            break;
        }
        ch_interp_microtask_pop(vm);

        uint64_t roots[3] = { entry.callback, entry.arg0, CH_ETAG_TRUE };
        ChRootBlock rb = { vm->cRootChain, roots, 2u, 0u };
        vm->cRootChain = &rb;
        uint64_t outRet = CH_ETAG_UNDEFINED;
        const uint32_t argc = (roots[1] == CH_ETAG_EMPTY)
            ? 0u
            : (((entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0u) ? 2u : 1u);
        const int32_t st = chamois_jsi_call_fast(vm, roots[0], CH_ETAG_UNDEFINED, &roots[1], argc, &outRet);
        vm->cRootChain = rb.prev;

        if (st == CH_DISPATCH_OK) {
            executed++;
            continue;
        }
        if (st == CH_DISPATCH_THROW) {
            executed++;
            if (entry.swallowJSException != 0u) {
                vm->exception = CH_ETAG_UNDEFINED;
                continue;
            }
            if (outExecuted != NULL) *outExecuted = executed;
            return CH_DISPATCH_THROW;
        }
        if (st == CH_DISPATCH_FALLBACK) {
            if (outFallback != NULL) {
                outFallback->callback = roots[0];
                outFallback->arg0 = roots[1];
                outFallback->swallowJSException = entry.swallowJSException;
                outFallback->pad = entry.pad;
            }
            if (outExecuted != NULL) *outExecuted = executed;
            return CH_DISPATCH_FALLBACK;
        }
        if (outExecuted != NULL) *outExecuted = executed;
        return st;
    }
    if (outExecuted != NULL) *outExecuted = executed;
    return CH_DISPATCH_OK;
}

/*
 * Callback call for a Swift builtin that runs below an interpreter frame (see DispatchABI.h). The
 * checks are those of ch_interp_array_iter, done again for each call because the callback can
 * change the function table. ch_interp_prepare_closure_target does not allocate in the cage, so
 * `callee` and `args` are still current when ch_interp_call_closure_nested copies them.
 */
// @ref LLP 0002#sort-buffers -- the Swift caller keeps the VM state in C current between calls
int32_t chamois_builtin_call_nested(ChVmState *vm, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    ChCallFrame *fp = vm->fp;
    if (__builtin_expect(fp == NULL || vm->hostCallDepth >= vm->hostCallDepthMax || !ch_is_closure(callee), 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t clOff = ch_as_ptr(callee);
    if (__builtin_expect(clOff == 0 || argc > UINT16_MAX, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, NULL, NULL, clOff, CH_FLAG_CLASS_CTOR, 1);
    if (__builtin_expect(fnId == UINT32_MAX, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t numRegs = vm->funcs[fnId].numRegs;
    const uint32_t extra = argc > numRegs ? argc : 0u;
    const uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    if (__builtin_expect(fp + 1 >= vm->frameEnd || base + extra + numRegs > vm->regEnd, 0)) {
        return CH_DISPATCH_FALLBACK;
    }
    return ch_interp_call_closure_nested(vm, clOff, fnId, thisVal, args, argc, outRet);
}

/* ============================================================================
 * Shared C Fast-Path Helpers for AOT Dylibs (via vm->aot*)
 * ============================================================================ */

static inline uint32_t ch_aot_ready_closure_fn(const ChVmState *vm, uint64_t target, uint8_t forbidFlag) {
    if (!ch_is_closure(target)) return UINT32_MAX;
    const uint32_t clOff = ch_as_ptr(target);
    if (clOff == 0) return UINT32_MAX;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + clOff, sizeof(hdr));
    if (hdr.kind != CH_CELL_CLOSURE || (hdr.flags & forbidFlag) != 0) return UINT32_MAX;
    const uint32_t fnId = hdr.extra;
    if ((fnId & CH_UNMAT_FN_BIT) != 0u || fnId >= vm->numFuncs) return UINT32_MAX;
    if (vm->funcs[fnId].pad1 != (uint16_t)vm->padFast) return UINT32_MAX;
    return fnId;
}

// @ref LLP 0004#linked-aot -- most callees of native code are cold while an app starts
CH_NOINLINE uint32_t chamois_aot_prepare_callee(ChVmState *vm, uint32_t *clOff, uint64_t *thisVal) {
    uint64_t roots[2] = { CH_PTAG_CLOSURE | (uint64_t)*clOff, *thisVal };
    ChRootBlock rb = { vm->cRootChain, roots, 2u, 0u };
    vm->cRootChain = &rb;
    const uint32_t fnId = ch_interp_prepare_closure_target(vm, NULL, NULL, *clOff, CH_FLAG_CLASS_CTOR, 1);
    vm->cRootChain = rb.prev;
    *clOff = ch_as_ptr(roots[0]);
    *thisVal = roots[1];
    return fnId;
}

#include "AotCalls.h"

static int32_t ch_aot_construct_closure(ChVmState *vm, ChCallFrame *fp, uint64_t target, uint64_t newTarget, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    if (fp == NULL || !ch_is_closure(target) || !ch_is_closure(newTarget) ||
        vm->hasFuelLimit != 0 || vm->gcStress != 0 || vm->hostCallDepth >= vm->hostCallDepthMax) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t clOff = ch_as_ptr(target);
    const uint32_t ntOff = ch_as_ptr(newTarget);
    if (clOff == 0 || ntOff == 0) return CH_DISPATCH_FALLBACK;
    uint8_t *cage = vm->cageBase;
    ChClosureCell cl, nt;
    memcpy(&cl, cage + clOff, sizeof(cl));
    memcpy(&nt, cage + ntOff, sizeof(nt));
    if ((cl.header.flags & CH_FLAG_NON_CTOR) != 0 || (nt.header.flags & CH_FLAG_NON_CTOR) != 0) {
        return CH_DISPATCH_FALLBACK;
    }
    if ((cl.header.extra & CH_UNMAT_FN_BIT) != 0 || cl.header.extra >= vm->numFuncs) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t calleeFnId = cl.header.extra;
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    if (cfm->pad1 != (uint16_t)vm->padFast) return CH_DISPATCH_FALLBACK;
    const int derived = (cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0;
    if (!derived && nt.env == 0) return CH_DISPATCH_FALLBACK;

    const uint32_t calleeRegs = cfm->numRegs;
    const uint32_t extra = (argc > calleeRegs || (derived && argc > 0u)) ? argc : 0u;
    ChCallFrame *nxt = fp + 1;
    uint64_t *base = fp->regs + vm->funcs[fp->fnId].numRegs;
    uint64_t *newRegs = base + extra;
    if (nxt >= vm->frameEnd || newRegs + calleeRegs > vm->regEnd) return CH_DISPATCH_FALLBACK;

    uint64_t thisObj = CH_ETAG_UNDEFINED;
    if (!derived) {
        const uint32_t ntDenseId = ch_resolve_dense_fn_id(vm, nt.header.extra);
        const uint32_t cap = ntDenseId != UINT32_MAX ? ch_ctor_inline_cap(vm, &vm->funcs[ntDenseId], ntOff) : CH_CTOR_INLINE_DEFAULT;
        const uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
        const uint32_t objOff = vm->nurseryPtr;
        if (objOff + objSize > vm->nurseryEnd || objOff + objSize < objOff) return CH_DISPATCH_FALLBACK;
        vm->nurseryPtr = objOff + objSize;
        ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, 0 }, 0, nt.env };
        memcpy(cage + objOff, &oc, sizeof(oc));
        ch_fill_undefined_slots(cage + objOff + sizeof(ChObjectCell), cap);
        thisObj = CH_PTAG_OBJECT | (uint64_t)objOff;
    }

    if (extra > 0 && args != base) {
        for (uint32_t i = 0; i < extra; i++) base[i] = args[i];
    }
    const uint32_t copyCount = argc < calleeRegs ? argc : calleeRegs;
    if (copyCount > 0 && args != newRegs) {
        for (uint32_t i = 0; i < copyCount; i++) newRegs[i] = args[i];
    }
    ch_fill_undefined_regs(newRegs + copyCount, calleeRegs - copyCount);
    nxt->savedIp = NULL;
    nxt->savedIcs = NULL;
    nxt->regs = newRegs;
    nxt->argPtr = extra != 0 ? base : newRegs;
    nxt->fnId = calleeFnId;
    nxt->closure = clOff;
    nxt->thisVal = thisObj;
    nxt->newTarget = newTarget;
    nxt->argc = (uint16_t)argc;
    nxt->dstReg = 0;
    nxt->tryDepth = 0;
    nxt->pad = 0u;
    vm->fp = nxt;
    vm->hostCallDepth++;
    uint64_t ret = CH_ETAG_UNDEFINED;
    int32_t st;
    const ChAotFn aotFn = cfm->aotFn;
    if (aotFn != NULL && vm->aotDepth < CH_AOT_MAX_DEPTH) {
        vm->aotDepth++;
        st = aotFn(vm, nxt, &ret);
        vm->aotDepth--;
    } else {
        st = chamois_dispatch_run(vm, nxt, &ret);
    }
    vm->hostCallDepth--;
    const uint64_t instVal = nxt->thisVal;
    vm->fp = fp;
    if (st != CH_DISPATCH_OK) return st;
    if (!ch_is_object(ret) && !ch_is_closure(ret)) {
        if (__builtin_expect(!ch_is_object(instVal), 0)) {
            return vm->ops.derivedCtorReturn(vm, ret);
        }
        ret = instVal;
    }
    *outRet = ret;
    return CH_DISPATCH_OK;
}

static int32_t chamois_aot_construct_c(ChVmState *vm, ChCallFrame *fp, uint64_t callee, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    const int32_t st = ch_aot_construct_closure(vm, fp, callee, callee, args, argc, outRet);
    if (st != CH_DISPATCH_FALLBACK) return st;
    return vm->ops.construct(vm, callee, args, argc, outRet);
}

static int32_t chamois_aot_get_prop_slow_c(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    const uint8_t *cage = vm->cageBase;
    const uint32_t globalAtom = (fp != NULL && fp->fnId < vm->numFuncs && atomId < vm->funcs[fp->fnId].atomMapCount)
        ? vm->funcs[fp->fnId].atomMap[atomId] : atomId;
    if (globalAtom != 0u && ch_is_object(obj) && vm->jsiHostObjGetFast != NULL) {
        const uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    uint64_t roots[1] = { obj };
                    ChRootBlock block = { vm->cRootChain, roots, 1u, 0 };
                    vm->cRootChain = &block;
                    int32_t st = vm->jsiHostObjGetFast(vm, ctx, globalAtom, outVal);
                    if (st == CH_DISPATCH_OK && *outVal == CH_ETAG_UNDEFINED && ch_is_object(roots[0])) {
                        ChJsiHostObjectCell hoc;
                        memcpy(&hoc, vm->cageBase + ch_as_ptr(roots[0]), sizeof(hoc));
                        if (hoc.proto != 0) {
                            st = vm->ops.getProtoProp(vm, roots[0], hoc.proto, atomId, outVal);
                        }
                    }
                    vm->cRootChain = block.prev;
                    return st;
                }
            }
        }
    }
    if (ic != NULL && ch_interp_get_prim_method(vm, cage, vm->picEpoch, obj, ic, outVal)) {
        return CH_DISPATCH_OK;
    }
    const int mhit = ch_mega_get_fast(vm, cage, obj, globalAtom, outVal, ic);
    if (mhit == 1) {
        return CH_DISPATCH_OK;
    }
    if (mhit == 3) return chamois_aot_call_getter(vm, fp, *outVal, obj, outVal);
    if (ch_interp_absent_cache_hit(vm, cage, obj, globalAtom)) {
        *outVal = CH_ETAG_UNDEFINED;
        return CH_DISPATCH_OK;
    }
    int found = ch_plain_get_prop_cached(vm, cage, obj, globalAtom, ic, ic != NULL, outVal);
    if (found == 0) {
        found = ch_get_prop_uncached(vm, cage, obj, globalAtom, ic != NULL, outVal);
    }
    if (found == 1) return CH_DISPATCH_OK;
    if (found == 3) return chamois_aot_call_getter(vm, fp, *outVal, obj, outVal);
    return vm->ops.getProp(vm, obj, atomId, ic, outVal);
}

static int32_t chamois_aot_set_prop_slow_c(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t rawAtom, uint64_t val, ChPic4 *ic) {
    const uint32_t localAtom = rawAtom & 0x7fffffffu;
    const int isDefine = (rawAtom & 0x80000000u) != 0;
    const uint32_t globalAtom = (fp != NULL && fp->fnId < vm->numFuncs && localAtom < vm->funcs[fp->fnId].atomMapCount)
        ? vm->funcs[fp->fnId].atomMap[localAtom] : localAtom;
    if (globalAtom != 0u && ch_is_object(obj) && vm->jsiHostObjSetFast != NULL) {
        const uint32_t off = ch_as_ptr(obj);
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_JSI_HOST_OBJ && hdr.extra < vm->jsiHostObjCount) {
                void *ctx = vm->jsiHostObjCtxs[hdr.extra];
                if (ctx != NULL) {
                    return vm->jsiHostObjSetFast(vm, ctx, globalAtom, val);
                }
            }
        }
    }
    if (ch_mega_set_fast(vm, obj, globalAtom, val, isDefine, ic) ||
        ch_plain_set_prop_cached(vm, obj, globalAtom, val, isDefine, ic, ic != NULL)) {
        return CH_DISPATCH_OK;
    }
    return vm->ops.setProp(vm, obj, rawAtom, val, ic);
}

/* The reads after ch_aot_get_elem: non-ASCII string indices, getters, and properties that no cache keeps. */
static int32_t chamois_aot_get_elem_slow_c(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t *outVal) {
    if (ch_string_char_at_c(vm, obj, key, 1, outVal)) return CH_DISPATCH_OK;
    const int hit = ch_get_elem_by_atom(vm, vm->cageBase, obj, key, 1, outVal);
    if (hit == 1 || hit == CH_ELEM_CACHED) return CH_DISPATCH_OK;
    if (hit == 3) return chamois_aot_call_getter(vm, fp, *outVal, obj, outVal);
    return vm->ops.getElem(vm, obj, key, outVal);
}

static int32_t chamois_aot_set_elem_slow_c(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t val) {
    (void)fp;
    const uint32_t _savedNP = vm->nurseryPtr;
    if (ch_interp_set_elem_append(vm, obj, key, val)) {
        if (vm->nurseryPtr != _savedNP) CH_MARK_DIRECT_UNSTAMPED(vm);
        return CH_DISPATCH_OK;
    }
    const uint32_t atom = ch_elem_key_atom(vm, vm->cageBase, obj, key);
    if (atom != 0u && ch_interp_set_elem_atom(vm, obj, key, atom, val, 0)) return CH_DISPATCH_OK;
    return vm->ops.setElem(vm, obj, key, val);
}

static int32_t chamois_aot_new_arguments_c(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (fp != NULL) {
        if (restStart == 0xffffu) {
            if (ch_interp_new_arguments(vm, fp, outVal)) return CH_DISPATCH_OK;
        } else if (ch_interp_new_rest_array(vm, fp, restStart, outVal)) {
            return CH_DISPATCH_OK;
        }
    }
    return vm->ops.newArguments(vm, fp, restStart, outVal);
}

void chamois_init_aot_helpers(ChVmState *vm) {
    vm->aotCallNative = chamois_aot_call_native_c;
    vm->aotConstruct = chamois_aot_construct_c;
    vm->aotGetPropSlow = chamois_aot_get_prop_slow_c;
    vm->aotSetPropSlow = chamois_aot_set_prop_slow_c;
    vm->aotSetElemSlow = chamois_aot_set_elem_slow_c;
    vm->aotGetElemSlow = chamois_aot_get_elem_slow_c;
    vm->aotNewArguments = chamois_aot_new_arguments_c;
    vm->aotHelpers = chamois_aot_helpers_table();
}
